import Photos
import SwiftUI

@main
struct PhotosMoveApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var host = ""
    @Published var pin = ""
    @Published var message = ""
    @Published var assets: [PHAsset] = []
    @Published var failures: [String] = []
    @Published var conflicts: [String] = []
    @Published var transferring = false
    @Published var paired = (try? Keychain.load()) != nil
    private var offlineDeletes: [OfflineDelete] = OfflineDelete.load()
    let client = SyncClient()
    let review = ReviewStore()
    let stats = StatsStore()
    private var pairs: [String: PhonePair] = [:]

    var statusText: String {
        if !paired { return NSLocalizedString("status_unpaired", comment: "") }
        if transferring { return NSLocalizedString("status_transfer", comment: "") }
        if !failures.isEmpty { return String(format: NSLocalizedString("status_fail", comment: ""), failures.count) }
        if !conflicts.isEmpty { return String(format: NSLocalizedString("status_conflict", comment: ""), conflicts.count) }
        return NSLocalizedString("status_aligned", comment: "")
    }

    func refreshAccess() async {
        status = await PhotoLibrary.requestAccess()
        guard status == .authorized else { return }
        assets = PhotoLibrary.reviewAssets()
        _ = PhotoLibrary.changedIdentifiers()
        PhotoLibrary.saveChangeToken(PHPhotoLibrary.shared().currentChangeToken)
    }

    func pair() async {
        do {
            _ = try await client.pair(host: host, pin: pin)
            paired = true
            message = ""
            await sync()
        } catch SyncError.code(let code) {
            message = code == "E_PROTOCOL" ? NSLocalizedString("protocol_mismatch", comment: "") : code
        } catch {
            message = error.localizedDescription
        }
    }

    func confirmDelete(_ ids: [String]) async {
        var deleted: [String] = []
        for id in ids {
            if let pair = pairs[id], !host.isEmpty {
                do {
                    try await client.deleteDesktop(host: host, pairId: pair.pairId)
                } catch SyncError.code("E_DELETE") {
                    failures.append(id)
                    continue
                } catch {
                    offlineDeletes.append(OfflineDelete(pairId: pair.pairId, hashes: pair.hashes))
                    OfflineDelete.save(offlineDeletes)
                }
            }
            deleted.append(id)
        }
        if deleted.isEmpty { return }
        let doomed = PHAsset.fetchAssets(withLocalIdentifiers: deleted, options: nil)
        var photos = 0
        var videos = 0
        doomed.enumerateObjects { asset, _, _ in
            if asset.mediaType == .video { videos += 1 }
            else if asset.mediaType == .image { photos += 1 }
        }
        do {
            try await PhotoLibrary.delete(localIdentifiers: deleted)
            stats.recordDelete(photos: photos, videos: videos)
            for id in deleted {
                review.remove(id)
                pairs[id] = nil
            }
            assets = PhotoLibrary.reviewAssets()
        } catch {
            failures.append(contentsOf: deleted)
        }
    }

    func sync() async {
        guard paired, status == .authorized, !host.isEmpty else { return }
        transferring = true
        defer { transferring = false }
        var records: [SyncRecord] = []
        for asset in PhotoLibrary.syncAssets() {
            let albums = PhotoLibrary.userAlbumTitles(for: asset)
            records.append(SyncRecord(
                pairId: pairs[asset.localIdentifier]?.pairId ?? "",
                present: true,
                localGeneration: 1,
                remoteAckedLocalGeneration: 1,
                appliedRemoteGeneration: 1,
                resources: [],
                albumTitles: albums,
                favorite: asset.isFavorite,
                creationDate: Int64(asset.creationDate?.timeIntervalSince1970 ?? 0),
                localKey: asset.localIdentifier,
                unackedContent: pairs[asset.localIdentifier] == nil,
                unackedDelete: false,
                deletedHashes: []
            ))
        }
        for item in offlineDeletes {
            records.append(SyncRecord(pairId: item.pairId, present: false, localGeneration: 2, remoteAckedLocalGeneration: 1, appliedRemoteGeneration: 1, resources: [], albumTitles: [], favorite: false, creationDate: 0, localKey: "", unackedContent: false, unackedDelete: true, deletedHashes: item.hashes))
        }
        do {
            let result = try await client.exchange(host: host, records: records)
            for action in result.actions {
                try await apply(action, desktopRecords: result.records)
            }
            stats.markSynced()
        } catch SyncError.code(let code) {
            message = code == "E_PROTOCOL" ? NSLocalizedString("protocol_mismatch", comment: "") : code
        } catch {
            message = error.localizedDescription
        }
    }

    private func apply(_ action: SyncAction, desktopRecords: [SyncRecord]) async throws {
        switch action.kind {
        case "upload", "resurrect_desktop":
            guard let id = action.localKey, let asset = assets.first(where: { $0.localIdentifier == id }) else { return }
            let exported = try await PhotoLibrary.exportCurrentResources(for: asset)
            if exported.contains(where: { $0.role == "pairedVideo" }) == false && asset.mediaSubtypes.contains(.photoLive) {
                failures.append(id)
                return
            }
            let sent = try await client.upload(host: host, pairId: action.pairId, albums: PhotoLibrary.userAlbumTitles(for: asset), resources: exported.map { ($0.role, $0.url, $0.sha256, $0.filename) })
            stats.addSync(bytes: sent)
            pairs[id] = PhonePair(pairId: action.pairId, hashes: exported.map { "\($0.role):\($0.sha256)" })
        case "metadata":
            guard let id = action.localKey ?? pairs.first(where: { $0.value.pairId == action.pairId })?.key,
                  let asset = assets.first(where: { $0.localIdentifier == id }) else { return }
            try await client.metadata(host: host, pairId: action.pairId, albums: PhotoLibrary.userAlbumTitles(for: asset), favorite: asset.isFavorite, creationDate: Int64(asset.creationDate?.timeIntervalSince1970 ?? 0))
        case "import", "replace_phone", "resurrect_phone":
            if action.kind == "replace_phone" {
                let old = pairs.filter { $0.value.pairId == action.pairId }.map(\.key)
                if !old.isEmpty { try await PhotoLibrary.delete(localIdentifiers: old) }
            }
            let localId = try await importDesktop(action, desktopRecords: desktopRecords)
            pairs[localId] = PhonePair(pairId: action.kind == "conflict_split" ? (action.newPairId ?? action.pairId) : action.pairId, hashes: [])
            try await client.ack(host: host, pairId: action.pairId)
        case "conflict_split":
            conflicts.append(action.pairId)
            if let newID = action.newPairId {
                _ = try await importDesktop(SyncAction(kind: "import", pairId: newID, newPairId: newID, reboundFrom: nil, localKey: nil, reason: action.reason), desktopRecords: desktopRecords)
            }
            if let localId = pairs.first(where: { $0.value.pairId == action.pairId })?.key {
                try await uploadAsset(localId, pairId: action.pairId)
            }
        case "link":
            if let key = action.localKey {
                pairs[key] = PhonePair(pairId: action.pairId, hashes: [])
            }
            try await client.ack(host: host, pairId: action.pairId)
        case "ack_delete":
            try await client.ack(host: host, pairId: action.pairId)
        case "delete_desktop":
            try await client.deleteDesktop(host: host, pairId: action.pairId)
            offlineDeletes.removeAll { $0.pairId == action.pairId }
            OfflineDelete.save(offlineDeletes)
            try await client.ack(host: host, pairId: action.pairId)
        case "delete_phone":
            try await PhotoLibrary.delete(localIdentifiers: pairs.filter { $0.value.pairId == action.pairId }.map(\.key))
            try await client.ack(host: host, pairId: action.pairId)
        default:
            break
        }
    }

    private func uploadAsset(_ localId: String, pairId: String) async throws {
        guard let asset = PhotoLibrary.syncAssets().first(where: { $0.localIdentifier == localId }) else { return }
        let exported = try await PhotoLibrary.exportCurrentResources(for: asset)
        let sent = try await client.upload(host: host, pairId: pairId, albums: PhotoLibrary.userAlbumTitles(for: asset), resources: exported.map { ($0.role, $0.url, $0.sha256, $0.filename) })
        stats.addSync(bytes: sent)
        pairs[localId] = PhonePair(pairId: pairId, hashes: exported.map { "\($0.role):\($0.sha256)" })
    }

    private func importDesktop(_ action: SyncAction, desktopRecords: [SyncRecord]) async throws -> String {
        let record = desktopRecords.first { $0.pairId == action.pairId || $0.localKey == action.localKey }
        let resources = record?.resources ?? []
        var files: [(url: URL, filename: String)] = []
        for resource in resources {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + resource.filename)
            let received = try await client.download(host: host, pairId: action.pairId, role: resource.role, to: url)
            stats.addSync(bytes: received)
            files.append((url, resource.filename))
        }
        let created = record?.creationDate ?? 0
        return try await PhotoLibrary.importFiles(files, albums: record?.albumTitles ?? [], favorite: record?.favorite ?? false, creationDate: created == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(created)))
    }
}

struct CleanupStats: Codable {
    var deletedPhotos = 0
    var deletedVideos = 0
    var syncedBytes: Int64 = 0
    var lastSync: Date?
}

final class StatsStore: ObservableObject {
    @Published var stats = CleanupStats()
    private let url: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("cleanup-stats.json")
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(CleanupStats.self, from: data) {
            stats = decoded
        }
    }

    func recordDelete(photos: Int, videos: Int) {
        stats.deletedPhotos += photos
        stats.deletedVideos += videos
        save()
    }

    func addSync(bytes: Int64) {
        stats.syncedBytes += bytes
        stats.lastSync = Date()
        save()
    }

    func markSynced() {
        stats.lastSync = Date()
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(stats) {
            try? data.write(to: url)
        }
    }
}

struct PhonePair {
    var pairId: String
    var hashes: [String]
}

struct OfflineDelete: Codable {
    var pairId: String
    var hashes: [String]

    static func load() -> [OfflineDelete] {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("offline-deletes.json")
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([OfflineDelete].self, from: data)) ?? []
    }

    static func save(_ items: [OfflineDelete]) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: dir.appendingPathComponent("offline-deletes.json"))
        }
    }
}

struct RootView: View {
    @ObservedObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var showPair = false

    var body: some View {
        Group {
            if model.status != .authorized {
                VStack(spacing: 20) {
                    Text(NSLocalizedString("perm_title", comment: ""))
                        .font(.title2.weight(.semibold))
                    Text(NSLocalizedString("perm_body", comment: ""))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    Button(NSLocalizedString("perm_button", comment: "")) { Task { await model.refreshAccess() } }
                        .buttonStyle(.borderedProminent)
                }
                .padding(28)
            } else {
                ReviewView(assets: model.assets, statusText: model.statusText, store: model.review, stats: model.stats, onConfirm: { ids in
                    Task { await model.confirmDelete(ids) }
                }, onPair: { showPair = true })
            }
        }
        .sheet(isPresented: $showPair) { pairForm }
        .task { await model.refreshAccess() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { Task { await model.sync() } }
        }
        .onReceive(model.client.$discoveredHost) { host in
            if model.host.isEmpty, let host { model.host = host }
        }
        .task { model.client.startDiscovery() }
    }

    private var pairForm: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 16) {
                Text(NSLocalizedString("pair_body", comment: ""))
                    .foregroundStyle(.secondary)
                TextField(NSLocalizedString("pair_host", comment: ""), text: $model.host)
                    .textFieldStyle(.roundedBorder)
                TextField(NSLocalizedString("pair_pin", comment: ""), text: $model.pin)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                Button(NSLocalizedString("pair_button", comment: "")) { Task { await model.pair() } }
                    .buttonStyle(.borderedProminent)
                if !model.message.isEmpty { Text(model.message).foregroundStyle(.red) }
                Spacer()
            }
            .padding(24)
            .navigationTitle(NSLocalizedString("pair_title", comment: ""))
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
