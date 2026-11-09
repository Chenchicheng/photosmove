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
    static func authorizationAllowsSync() -> Bool {
        PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
    }

    static func requestAccess() async -> PHAuthorizationStatus {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                continuation.resume(returning: status)
            }
        }
    }

    static func syncAssets() -> [PHAsset] {
        fetch(includeHidden: true)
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

    static func userAlbumTitles(for asset: PHAsset) -> [String] {
        let collections = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        var titles: [String] = []
        collections.enumerateObjects { collection, _, _ in
            guard collection.assetCollectionType == .album, collection.assetCollectionSubtype == .albumRegular,
                  let title = collection.localizedTitle, !title.isEmpty else { return }
            titles.append(title)
        }
        return titles
    }

    static func exportCurrentResources(for asset: PHAsset) async throws -> [ExportedResource] {
        let resources = PHAssetResource.assetResources(for: asset)
        if asset.mediaSubtypes.contains(.photoLive) {
            let image = pick(resources, edited: [.fullSizePhoto], original: [.photo])
            let video = pick(resources, edited: [.fullSizePairedVideo], original: [.pairedVideo])
            guard let image else { throw PhotoExportError.missingResource }
            guard let video else { throw PhotoExportError.missingPairedVideo }
            return try await [export(image, role: "image"), export(video, role: "pairedVideo")]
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

    static func importFiles(_ files: [(url: URL, filename: String)], albums: [String], favorite: Bool, creationDate: Date?) async throws -> String {
        var localId = ""
        try await perform {
            let request = PHAssetCreationRequest.forAsset()
            let video = files.first { isVideoName($0.filename) }
            let image = files.first { !isVideoName($0.filename) }
            if let image, let video {
                request.addResource(with: .photo, fileURL: image.url, options: nil)
                request.addResource(with: .pairedVideo, fileURL: video.url, options: nil)
            } else if let only = files.first {
                request.addResource(with: isVideoName(only.filename) ? .video : .photo, fileURL: only.url, options: nil)
            }
            request.isFavorite = favorite
            request.creationDate = creationDate
            localId = request.placeholderForCreatedAsset?.localIdentifier ?? ""
        }
        if !albums.isEmpty, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil).firstObject {
            try await add(asset, to: albums)
        }
        return localId
    }

    static func delete(localIdentifiers: [String]) async throws {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
        try await perform {
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }

    static func loadChangeToken() -> PHPersistentChangeToken? {
        guard let data = UserDefaults.standard.data(forKey: "photosmove.changeToken") else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data)
    }

    static func saveChangeToken(_ token: PHPersistentChangeToken) {
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) {
            UserDefaults.standard.set(data, forKey: "photosmove.changeToken")
        }
    }

    static func changedIdentifiers() -> Set<String>? {
        guard let token = loadChangeToken() else { return nil }
        do {
            let changes = try PHPhotoLibrary.shared().fetchPersistentChanges(since: token)
            var ids = Set<String>()
            for change in changes {
                let details = try change.changeDetails(for: .asset)
                ids.formUnion(details.insertedLocalIdentifiers)
                ids.formUnion(details.updatedLocalIdentifiers)
                ids.formUnion(details.deletedLocalIdentifiers)
            }
            saveChangeToken(PHPhotoLibrary.shared().currentChangeToken)
            return ids
        } catch {
            UserDefaults.standard.removeObject(forKey: "photosmove.changeToken")
            return nil
        }
    }

    private static func isVideoName(_ filename: String) -> Bool {
        ["mp4", "mov", "avi", "mkv", "3gp", "wmv", "flv", "m4v", "mpeg", "mpg"].contains((filename as NSString).pathExtension.lowercased())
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
        var hasher = SHA256()
        var size: Int64 = 0
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().requestData(for: resource, options: nil) { data in
                hasher.update(data: data)
                size += Int64(data.count)
                if FileManager.default.fileExists(atPath: url.path) {
                    if let handle = try? FileHandle(forWritingTo: url) {
                        handle.seekToEndOfFile()
                        handle.write(data)
                        try? handle.close()
                    }
                } else {
                    try? data.write(to: url)
                }
            } completionHandler: { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        if size == 0 { throw PhotoExportError.readFailed }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return ExportedResource(role: role, url: url, sha256: digest, filename: resource.originalFilename, size: size)
    }

    private static func add(_ asset: PHAsset, to titles: [String]) async throws {
        for title in titles {
            let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            var match: PHAssetCollection?
            existing.enumerateObjects { collection, _, stop in
                if collection.localizedTitle == title {
                    match = collection
                    stop.pointee = true
                }
            }
            try await perform {
                let request: PHAssetCollectionChangeRequest
                if let match {
                    request = PHAssetCollectionChangeRequest(for: match)!
                } else {
                    request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                }
                request.addAssets([asset] as NSArray)
            }
        }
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
