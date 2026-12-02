import Photos
import SwiftUI
import UIKit

@main
struct PhotosMoveApp: App {
    @StateObject private var model = AppModel()
    @AppStorage(AppLocalization.preferenceKey) private var language = AppLocalization.defaultLanguage
    var body: some Scene {
        WindowGroup {
            RootView(model: model, membership: model.membership)
                .tint(Color(red: 0.79, green: 0.60, blue: 0.24))
                .environment(\.locale, Locale(identifier: AppLocalization.resolve(language, preferred: Locale.preferredLanguages)))
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var deleteError = ""
    @Published var preparingDeletion = false
    @Published var deletionProgress = ""
    @Published var assets: [PHAsset] = []
    @Published private(set) var deletionSuccess: DeletionSuccess?
    let review = ReviewStore()
    let stats = StatsStore()
    let membership = MembershipStore()

    func refreshAccess() async {
        status = await PhotoLibrary.requestAccess()
        guard status == .authorized else { return }
        assets = PhotoLibrary.reviewAssets()
    }

    func confirmDelete(_ ids: [String]) async {
        guard !preparingDeletion else { return }
        deleteError = ""
        deletionSuccess = nil
        preparingDeletion = true
        defer { preparingDeletion = false }
        let ids = Array(Set(ids))
        PhotoLibrary.traceDeletion("model requested=\(ids.count)")
        guard !ids.isEmpty else { return }
        let doomed = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var deletingAssets: [PHAsset] = []
        doomed.enumerateObjects { asset, _, _ in deletingAssets.append(asset) }
        PhotoLibrary.traceDeletion("model resolved=\(doomed.count)")
        guard !deletingAssets.isEmpty else {
            review.clearMarks(ids)
            assets = PhotoLibrary.reviewAssets()
            return
        }
        var bytesByID: [String: Int64] = [:]
        let deleted: Set<String>
        do {
            for (index, asset) in deletingAssets.enumerated() {
                deletionProgress = String(format: AppLocalization.text("delete_measuring_count", comment: ""), index + 1, deletingAssets.count)
                bytesByID[asset.localIdentifier] = try await PhotoLibrary.resourceByteCount(for: asset)
            }
            deletionProgress = AppLocalization.text("delete_system_confirmation", comment: "")
            deleted = try await PhotoLibrary.delete(localIdentifiers: ids)
        } catch {
            if PhotoLibrary.isUserCancelled(error) { return }
            PhotoLibrary.traceDeletion("model error=\(error as NSError)")
            deleteError = error.localizedDescription
            return
        }
        let completed = deletingAssets.filter { deleted.contains($0.localIdentifier) }
        let photos = completed.filter { $0.mediaType == .image }.count
        let videos = completed.filter { $0.mediaType == .video }.count
        let deletedBytes = deleted.reduce(Int64(0)) { $0 + (bytesByID[$1] ?? 0) }
        assets = PhotoLibrary.reviewAssets()
        let visibleIDs = Set(assets.map(\.localIdentifier))
        review.clearMarks(ids.filter { !visibleIDs.contains($0) })
        preparingDeletion = false
        if !completed.isEmpty {
            stats.recordDelete(photos: photos, videos: videos, bytes: deletedBytes)
            let result = DeletionSuccess(count: completed.count)
            deletionSuccess = result
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            UIAccessibility.post(notification: .announcement, argument: result.message)
        }
        PhotoLibrary.traceDeletion("model refreshed after deletion")
    }

    func dismissDeletionSuccess(_ id: UUID) {
        if deletionSuccess?.id == id { deletionSuccess = nil }
    }
}

struct DeletionSuccess: Identifiable, Equatable {
    let id = UUID()
    let count: Int

    var message: String {
        String(format: AppLocalization.text(count == 1 ? "delete_success_one" : "delete_success_count", comment: ""), count)
    }
}

struct DeletionSuccessFeedback: ViewModifier {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                ZStack {
                    if let result = model.deletionSuccess {
                        Label(result.message, systemImage: "checkmark.circle.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(TidyStyle.background)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(TidyStyle.gold, in: Capsule())
                            .padding(.horizontal, 16)
                            .padding(.top, 14)
                            .accessibilityIdentifier("deletion-success")
                            .transition(.scale(scale: 0.88, anchor: .top).combined(with: .opacity))
                            .id(result.id)
                    }
                }
                .allowsHitTesting(false)
                .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.67), value: model.deletionSuccess)
            }
            .task(id: model.deletionSuccess?.id) {
                guard let id = model.deletionSuccess?.id else { return }
                do { try await Task.sleep(nanoseconds: 2_400_000_000) } catch { return }
                model.dismissDeletionSuccess(id)
            }
    }
}

struct CleanupStats: Codable {
    var deletedPhotos = 0
    var deletedVideos = 0
    var deletedBytes: Int64 = 0
    var byteTrackingStartedAt = Date()

    init() {}

    private enum CodingKeys: String, CodingKey {
        case deletedPhotos, deletedVideos, deletedBytes, byteTrackingStartedAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deletedPhotos = try values.decode(Int.self, forKey: .deletedPhotos)
        deletedVideos = try values.decode(Int.self, forKey: .deletedVideos)
        deletedBytes = try values.decodeIfPresent(Int64.self, forKey: .deletedBytes) ?? 0
        byteTrackingStartedAt = try values.decodeIfPresent(Date.self, forKey: .byteTrackingStartedAt) ?? Date()
    }
}

final class StatsStore: ObservableObject {
    @Published var stats = CleanupStats()
    private let url: URL

    init(storageURL: URL? = nil) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = storageURL ?? dir.appendingPathComponent("cleanup-stats.json")
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(CleanupStats.self, from: data) {
            stats = decoded
        }
        save()
    }

    func recordDelete(photos: Int, videos: Int, bytes: Int64) {
        stats.deletedPhotos += photos
        stats.deletedVideos += videos
        stats.deletedBytes += bytes
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(stats) {
            try? data.write(to: url)
        }
    }
}

struct RootView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var membership: MembershipStore
    @StateObject private var backup = BackupStore()
    @Environment(\.scenePhase) private var scenePhase
    private enum RootSheet: String, Identifiable {
        case membership, backup
        var id: String { rawValue }
    }
    @State private var activeSheet: RootSheet?
    @State private var rootSheetPresented = false
    var body: some View {
        Group {
            if model.status != .authorized {
                ZStack {
                TidyStyle.background.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 24) {
                    Text("Cleannnn").font(.headline).tracking(1)
                    Spacer()
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 56, weight: .ultraLight))
                        .foregroundStyle(TidyStyle.gold)
                        .padding(.bottom, 12)
                    Text(AppLocalization.text("perm_title", comment: ""))
                        .font(.system(size: 32, weight: .light))
                    Text(AppLocalization.text("perm_body", comment: ""))
                        .font(.body).lineSpacing(7)
                        .foregroundStyle(TidyStyle.cream.opacity(0.55))
                    Spacer()
                    Button(AppLocalization.text("perm_button", comment: "")) { Task { await model.refreshAccess() } }
                        .buttonStyle(TidyPrimaryButton())
                }.padding(30).foregroundStyle(TidyStyle.cream)
                }
            } else if !membership.entitlementsLoaded {
                ZStack {
                    TidyStyle.background.ignoresSafeArea()
                    ProgressView(AppLocalization.text("launch_preparing", comment: ""))
                        .tint(TidyStyle.gold).foregroundStyle(TidyStyle.cream)
                }
            } else {
                ReviewView(assets: model.assets, store: model.review, stats: model.stats, membership: membership, onConfirm: { ids in
                    Task { await model.confirmDelete(ids) }
                }, onUpgrade: { activeSheet = .membership }, onBackup: { activeSheet = .backup }, isCovered: activeSheet != nil || rootSheetPresented || model.preparingDeletion)
            }
        }
        .preferredColorScheme(.dark)
        .sheet(item: $activeSheet, onDismiss: { rootSheetPresented = false }) { sheet in
            switch sheet {
            case .membership: MembershipSheet(membership: membership)
            case .backup: BackupSheet(store: backup, assets: model.assets)
            }
        }
        .onChange(of: activeSheet) { sheet in
            if sheet != nil { rootSheetPresented = true }
        }
        .overlay {
            if model.preparingDeletion {
                ZStack {
                    Color.black.opacity(0.35).ignoresSafeArea()
                    ProgressView(model.deletionProgress)
                        .tint(TidyStyle.gold)
                        .foregroundStyle(TidyStyle.cream)
                        .padding(24)
                        .background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 22))
                }
            }
        }
        .modifier(DeletionSuccessFeedback(model: model))
        .alert(AppLocalization.text("delete_failed", comment: ""), isPresented: Binding(
            get: { !model.deleteError.isEmpty },
            set: { if !$0 { model.deleteError = "" } }
        )) {
            Button(AppLocalization.text("guide_ok", comment: "")) { model.deleteError = "" }
        } message: {
            Text(model.deleteError)
        }
        .task {
            await model.refreshAccess()
            await membership.refreshEntitlements()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { model.review.flush(); backup.cancel() }
            if phase == .active {
                membership.refreshAllowance()
                Task { await membership.refreshEntitlements() }
            }
        }
        .onChange(of: membership.hasPro) { active in
            if active, activeSheet == .membership { activeSheet = nil }
        }
        .environment(\.backupStatus, backup.statusSnapshot)
    }
}
