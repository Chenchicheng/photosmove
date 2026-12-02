import CryptoKit
import Foundation
import Photos

struct ExportedResource {
    var role: String
    var url: URL
    var sha256: String
    var filename: String
    var size: Int64
}

enum PhotoExportError: Error {
    case missingPairedVideo
    case missingResource
    case readFailed
}

enum PhotoLibrary {
    static func requestAccess() async -> PHAuthorizationStatus {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                continuation.resume(returning: status)
            }
        }
    }

    static func selfieIdentifiers() -> Set<String> {
        guard let album = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumSelfPortraits, options: nil).firstObject else {
            return []
        }
        let result = PHAsset.fetchAssets(in: album, options: nil)
        var ids = Set<String>()
        result.enumerateObjects { asset, _, _ in
            ids.insert(asset.localIdentifier)
        }
        return ids
    }

    static func reviewAssets() -> [PHAsset] {
        fetch(includeHidden: false)
    }

    private static func fetch(includeHidden: Bool) -> [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [
            NSSortDescriptor(key: "creationDate", ascending: false)
        ]
        if !includeHidden {
            options.predicate = NSPredicate(format: "hidden == NO")
        }
        let result = PHAsset.fetchAssets(with: options)
        var assets: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in
            if asset.mediaType == .image || asset.mediaType == .video {
                assets.append(asset)
            }
        }
        assets.sort { lhs, rhs in
            let left = lhs.creationDate ?? .distantPast
            let right = rhs.creationDate ?? .distantPast
            if left != right { return left > right }
            return lhs.localIdentifier < rhs.localIdentifier
        }
        return assets
    }

    static func exportCurrentResources(for asset: PHAsset) async throws -> [ExportedResource] {
        try Task.checkCancellation()
        let resources = PHAssetResource.assetResources(for: asset)
        if asset.mediaSubtypes.contains(.photoLive) {
            let image = pick(resources, edited: [.fullSizePhoto], original: [.photo])
            let video = pick(resources, edited: [.fullSizePairedVideo], original: [.pairedVideo])
            guard let image else { throw PhotoExportError.missingResource }
            guard let video else { throw PhotoExportError.missingPairedVideo }
            let still = try await export(image, role: "image")
            do {
                try Task.checkCancellation()
                return [still, try await export(video, role: "pairedVideo")]
            }
            catch { try? FileManager.default.removeItem(at: still.url); throw error }
        }
        if asset.mediaType == .video {
            guard let video = pick(resources, edited: [.fullSizeVideo], original: [.video]) else {
                throw PhotoExportError.missingResource
            }
            return try await [export(video, role: "file")]
        }
        guard let image = pick(resources, edited: [.fullSizePhoto], original: [.photo]) else {
            throw PhotoExportError.missingResource
        }
        return try await [export(image, role: "file")]
    }

    static func setFavorite(localIdentifier: String, favorite: Bool) async throws {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = assets.firstObject else { return }
        try await perform {
            PHAssetChangeRequest(for: asset).isFavorite = favorite
        }
    }

    static func delete(localIdentifiers: [String]) async throws -> Set<String> {
        let ids = localIdentifiers
        traceDeletion("library requested=\(ids.count), authorization=\(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue)")
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        guard assets.count > 0 else { return [] }
        try await perform {
            PHAssetChangeRequest.deleteAssets(assets)
        }
        let remaining = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var deleted = Set<String>()
        assets.enumerateObjects { asset, _, _ in deleted.insert(asset.localIdentifier) }
        remaining.enumerateObjects { asset, _, _ in deleted.remove(asset.localIdentifier) }
        traceDeletion("library completed, deleted=\(deleted.count)")
        return deleted
    }

    static func isUserCancelled(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == PHPhotosError.errorDomain
            && error.code == PHPhotosError.Code.userCancelled.rawValue
    }

    static func resourceByteCount(for asset: PHAsset) async throws -> Int64 {
        let resources = PHAssetResource.assetResources(for: asset)
        guard !resources.isEmpty else { throw PhotoExportError.missingResource }
        var total: Int64 = 0
        for resource in resources {
            let bytes: Int64 = try await withCheckedThrowingContinuation { continuation in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                var received: Int64 = 0
                PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                    received += Int64(data.count)
                } completionHandler: { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: received) }
                }
            }
            total += bytes
        }
        return total
    }

    static func traceDeletion(_ message: String) {
        let entry = "\(Date().timeIntervalSince1970) \(message)"
        NSLog("PhotosMove deletion: %@", entry)
        let key = "photosmove.deletionTrace"
        var entries = UserDefaults.standard.stringArray(forKey: key) ?? []
        entries.append(entry)
        UserDefaults.standard.set(Array(entries.suffix(40)), forKey: key)
    }

    private static func pick(_ resources: [PHAssetResource], edited: [PHAssetResourceType], original: [PHAssetResourceType]) -> PHAssetResource? {
        let hasEdit = resources.contains { $0.type == .adjustmentData || edited.contains($0.type) }
        let wanted = hasEdit ? edited + original : original
        for type in wanted {
            if let found = resources.first(where: { $0.type == type }) {
                return found
            }
        }
        return nil
    }

    private static func export(_ resource: PHAssetResource, role: String) async throws -> ExportedResource {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + resource.originalFilename)
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: url) } }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
        } catch {
            throw NSError(domain: "Cleannnn.PhotoResourceRead", code: (error as NSError).code,
                userInfo: [NSLocalizedDescriptionKey: String(format: AppLocalization.text("photo_original_read_failed", comment: ""), resource.originalFilename), NSUnderlyingErrorKey: error])
        }
        var hasher = SHA256()
        var size: Int64 = 0
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: data)
            size += Int64(data.count)
        }
        if size == 0 { throw PhotoExportError.readFailed }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        complete = true
        return ExportedResource(role: role, url: url, sha256: digest, filename: resource.originalFilename, size: size)
    }

    private static func perform(_ changes: @escaping () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges(changes) { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if !success {
                    continuation.resume(throwing: PhotoExportError.readFailed)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
