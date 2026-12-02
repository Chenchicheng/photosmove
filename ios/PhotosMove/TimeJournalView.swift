import Photos
import SwiftUI
import AVKit

private enum JournalRoute: Hashable {
    case year(Int)
    case month(Int, Int)
    case unknown
}

struct TimeJournalView<Header: View>: View {
    let assets: [PHAsset]
    var active: Bool
    @ObservedObject var membership: MembershipStore
    @ObservedObject var store: ReviewStore
    var header: Header
    var onPending: () -> Void
    var onUpgrade: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [JournalRoute] = []
    @State private var index = TimeJournalIndex(entries: [], calendar: Calendar(identifier: .gregorian))
    @State private var byID: [String: PHAsset] = [:]
    @State private var preparing = true
    @State private var presented: PhotoZoomItem?
    @State private var automaticPendingPreview = false
    @State private var openingID: String?
    @State private var favorites: [String: Bool] = [:]
    @State private var anchors: [String: String] = [:]
    @State private var selecting = false
    @AppStorage(AppLocalization.preferenceKey) private var language = AppLocalization.defaultLanguage

    private var calendar: Calendar { Calendar(identifier: .gregorian) }
    private func text(_ key: String) -> String { AppLocalization.text(key, comment: "") }
    private var fingerprint: [JournalEntrySignature] {
        active ? assets.map { JournalEntrySignature(id: $0.localIdentifier, date: $0.creationDate, modified: $0.modificationDate) } : []
    }

    var body: some View {
        NavigationStack(path: $path) {
            journalRoot
                .navigationDestination(for: JournalRoute.self) { route in
                    destination(route)
                        .navigationBarBackButtonHidden()
                        .toolbar { ToolbarItem(placement: .navigationBarLeading) { backButton } }
                }
        }
        .tint(TidyStyle.gold)
        .preferredColorScheme(.dark)
        .task(id: fingerprint) { await rebuild() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if active && !selecting && pendingCount > 0 {
                PendingDeletionButton(count: pendingCount, action: onPending)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(TidyStyle.background)
            }
        }
        .fullScreenCover(item: $presented, onDismiss: {
            if automaticPendingPreview {
                automaticPendingPreview = false
                onPending()
            }
        }) { item in
            if item.asset.mediaType == .video {
                JournalVideoView(asset: item.asset, isActive: scenePhase == .active, store: store,
                    onTogglePending: { togglePending(item.id) })
            } else {
                JournalPhotoDetail(asset: item.asset, store: store, isFavorite: Binding(
                    get: { favorites[item.id] ?? item.asset.isFavorite },
                    set: { favorites[item.id] = $0 }
                ), onTogglePending: { togglePending(item.id) }, shareFile: { await share(item.asset) })
                .id(item.id)
            }
        }
        .onChange(of: store.deletionBatchRequest) { _ in
            guard active else { return }
            if presented != nil {
                automaticPendingPreview = true
                presented = nil
            } else {
                onPending()
            }
        }
        .onChange(of: assets) { updated in
            if let item = presented, !updated.contains(where: { $0.localIdentifier == item.id }) { presented = nil }
        }
        .onChange(of: membership.hasPro) { _ in
            if let item = presented, !membership.recordReview(item.id) { presented = nil }
        }
    }

    private var journalRoot: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if preparing { ProgressView().frame(maxWidth: .infinity).padding(40) }
                else if index.years.isEmpty && index.unknownIDs.isEmpty { emptyState }
                ForEach(index.years, id: \.self) { year in
                    NavigationLink(value: JournalRoute.year(year)) {
                        HStack(spacing: 22) {
                            cover(index.ids(year: year).first).frame(width: 110, height: 150).clipped()
                                .overlay(alignment: .leading) { Rectangle().fill(TidyStyle.gold.opacity(0.3)).frame(width: 4) }
                            VStack(alignment: .leading, spacing: 10) {
                                Text(String(year)).font(.system(.largeTitle, design: .serif))
                                Text(count(index.ids(year: year).count)).font(.subheadline)
                            }
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(TidyStyle.background)
                        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
                        .background(TidyStyle.cream, in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(.plain).accessibilityIdentifier("journal-year-\(year)")
                }
                if !index.unknownIDs.isEmpty {
                    NavigationLink(value: JournalRoute.unknown) {
                        HStack { Label(text("journal_unknown"), systemImage: "calendar.badge.questionmark"); Spacer(); Text(count(index.unknownIDs.count)) }
                            .padding(20).background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 12))
                    }.accessibilityIdentifier("journal-unknown")
                }
            }.padding(24)
        }
        .background(TidyStyle.background.ignoresSafeArea()).foregroundStyle(TidyStyle.cream)
        .safeAreaInset(edge: .top, spacing: 0) {
            if active { header.padding(.bottom, 8).background(TidyStyle.background) }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    @ViewBuilder private func destination(_ route: JournalRoute) -> some View {
        switch route {
        case .year(let year): yearContents(year)
        case .month(let year, let month):
            JournalPages(title: monthTitle(year, month), days: index.days(year: year, month: month),
                unknownIDs: [], byID: byID, openingID: openingID, store: store, selecting: $selecting,
                anchor: anchor("\(year)-\(month)"), onOpen: open, onAddPending: addPending,
                onRestorePending: restorePending)
        case .unknown:
            JournalPages(title: text("journal_unknown"), days: [], unknownIDs: index.unknownIDs,
                byID: byID, openingID: openingID, store: store, selecting: $selecting,
                anchor: anchor("unknown"), onOpen: open, onAddPending: addPending,
                onRestorePending: restorePending)
        }
    }

    private func yearContents(_ year: Int) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                Text(String(year)).font(.system(.largeTitle, design: .serif))
                ForEach(1...12, id: \.self) { month in
                    let ids = index.ids(year: year, month: month)
                    NavigationLink(value: JournalRoute.month(year, month)) {
                        HStack(spacing: 18) {
                            cover(ids.first).frame(width: 64, height: 76).clipped()
                            VStack(alignment: .leading, spacing: 6) {
                                Text(monthName(month)).font(.title3.weight(.medium))
                                Text(ids.isEmpty ? text("journal_empty") : count(ids.count)).font(.subheadline)
                                    .foregroundStyle(TidyStyle.cream.opacity(0.65))
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }.padding(14).background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(.plain).accessibilityIdentifier("journal-month-\(year)-\(month)")
                }
            }.padding(24)
        }
        .background(TidyStyle.background.ignoresSafeArea()).foregroundStyle(TidyStyle.cream)
        .navigationTitle(text("journal_mode")).navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    @ViewBuilder private func cover(_ id: String?) -> some View {
        if let id, let asset = byID[id] { JournalThumbnail(asset: asset) }
        else { Rectangle().fill(TidyStyle.gold.opacity(0.12)).overlay { Image(systemName: "photo").foregroundStyle(TidyStyle.gold) } }
    }

    private var emptyState: some View {
        Label(text("journal_empty"), systemImage: "photo.on.rectangle").padding(.vertical, 40)
            .frame(maxWidth: .infinity).accessibilityIdentifier("journal-empty")
    }
    private var backButton: some View {
        Button { if !path.isEmpty { path.removeLast() } } label: {
            Label(text("zoom_back"), systemImage: "chevron.left")
        }.accessibilityIdentifier("journal-back")
    }
    private func count(_ value: Int) -> String { String(format: text("journal_count"), value) }
    private func monthName(_ month: Int) -> String {
        let formatter = DateFormatter(); formatter.locale = AppLocalization.locale
        return formatter.monthSymbols[month - 1]
    }
    private func monthTitle(_ year: Int, _ month: Int) -> String {
        let formatter = DateFormatter(); formatter.locale = AppLocalization.locale; formatter.calendar = calendar
        formatter.setLocalizedDateFormatFromTemplate("yMMMM")
        return formatter.string(from: calendar.date(from: DateComponents(year: year, month: month))!)
    }
    private func anchor(_ key: String) -> Binding<String?> {
        Binding(get: { anchors[key] }, set: { anchors[key] = $0 })
    }

    private var pendingCount: Int {
        guard !store.state.pendingOrder.isEmpty else { return 0 }
        let present = Set(assets.map(\.localIdentifier))
        return store.state.pendingOrder.filter { present.contains($0) }.count
    }

    private func addPending(_ ids: [String]) {
        let present = Set(assets.map(\.localIdentifier))
        store.markPending(ids: ids.filter { present.contains($0) })
    }

    private func togglePending(_ id: String) {
        guard assets.contains(where: { $0.localIdentifier == id }) else { return }
        if store.state.marks[id] == .pendingDelete {
            restorePending(id)
        } else {
            store.markPending(ids: [id])
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    private func restorePending(_ id: String) {
        guard store.state.marks[id] == .pendingDelete else { return }
        store.restorePending(id: id)
        UISelectionFeedbackGenerator().selectionChanged()
    }

    @MainActor private func rebuild() async {
        guard active else { return }
        let current = assets
        let entries = current.map { JournalEntry(id: $0.localIdentifier, date: $0.creationDate) }
        let currentCalendar = calendar
        let updated = await Task.detached(priority: .userInitiated) { TimeJournalIndex(entries: entries, calendar: currentCalendar) }.value
        guard !Task.isCancelled else { return }
        byID = Dictionary(current.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        index = updated
        preparing = false
    }

    private func open(_ asset: PHAsset) {
        guard openingID == nil else { return }
        let id = asset.localIdentifier
        openingID = id
        Task { @MainActor in
            defer { openingID = nil }
            if !membership.entitlementsLoaded || !membership.canReview(id) { await membership.refreshEntitlements() }
            guard active, scenePhase == .active, assets.contains(where: { $0.localIdentifier == id }) else { return }
            guard membership.recordReview(id) else { onUpgrade(); return }
            presented = PhotoZoomItem(asset: asset)
        }
    }

    private func share(_ asset: PHAsset) async -> URL? {
        await withCheckedContinuation { continuation in
            let options = PhotoThumbCache.options()
            var resumed = false
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, orientation, info in
                guard !resumed, (info?[PHImageResultIsDegradedKey] as? Bool) != true else { return }
                resumed = true
                guard let data, let jpeg = SharePhotoJPEG.encode(data, orientation: orientation) else { continuation.resume(returning: nil); return }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("journal-\(UUID().uuidString).jpg")
                do { try jpeg.write(to: url); continuation.resume(returning: url) }
                catch { continuation.resume(returning: nil) }
            }
        }
    }
}

private struct JournalEntrySignature: Equatable {
    let id: String
    let date: Date?
    let modified: Date?
}

private struct JournalPhotoDetail: View {
    let asset: PHAsset
    @ObservedObject var store: ReviewStore
    @Binding var isFavorite: Bool
    var onTogglePending: () -> Void
    var shareFile: () async -> URL?

    var body: some View {
        PhotoZoomView(asset: asset, isFavorite: $isFavorite, canRestore: false, onRestore: {},
            shareFile: shareFile,
            pendingDeletion: PendingDeletionAction(isPending: store.state.marks[asset.localIdentifier] == .pendingDelete,
                toggle: onTogglePending))
    }
}

private struct JournalVideoView: View {
    let asset: PHAsset
    let isActive: Bool
    @ObservedObject var store: ReviewStore
    var onTogglePending: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var request: PHImageRequestID?
    @State private var generation = UUID()
    @State private var failed = false
    @State private var progress: Double?
    var body: some View {
        ZStack {
            if let player { VideoPlayer(player: player) }
            else if failed {
                VStack(spacing: 18) {
                    Text(AppLocalization.text("zoom_load_failed", comment: "")).multilineTextAlignment(.center)
                    Button(action: load) { Label(AppLocalization.text("journal_retry", comment: ""), systemImage: "arrow.clockwise") }
                        .accessibilityIdentifier("journal-video-retry")
                }.font(.body).foregroundStyle(TidyStyle.cream).padding(30)
            } else if let progress { ProgressView(value: progress).frame(width: 160).tint(TidyStyle.gold) }
            else { ProgressView().tint(TidyStyle.gold) }
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea()).clipped()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PendingMediaActionButton(pending: PendingDeletionAction(
                    isPending: store.state.marks[asset.localIdentifier] == .pendingDelete,
                    toggle: onTogglePending))
                    .frame(maxWidth: .infinity).padding(.vertical, 16).background(Color.black)
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 8) {
                    MediaBackButton { dismiss() }.fixedSize()
                        .accessibilityIdentifier("journal-media-close")
                    Spacer(minLength: 0)
                    BackedUpBadge(asset: asset, showsDate: true).allowsHitTesting(false)
                }.padding(.horizontal, 16).padding(.top, 8)
            }
            .onAppear(perform: load)
            .onChange(of: isActive) { if $0 { player?.play() } else { player?.pause() } }
            .onDisappear { generation = UUID(); if let request { PhotoThumbCache.manager.cancelImageRequest(request) }; player?.pause(); player = nil }
    }
    private func load() {
        if let request { PhotoThumbCache.manager.cancelImageRequest(request) }
        player?.pause(); player = nil; failed = false; progress = nil
        let token = UUID(); generation = token
        let options = PHVideoRequestOptions(); options.isNetworkAccessAllowed = true; options.deliveryMode = .highQualityFormat
        options.progressHandler = { value, _, _, _ in
            DispatchQueue.main.async { if generation == token { progress = value } }
        }
        request = PhotoThumbCache.manager.requestPlayerItem(forVideo: asset, options: options) { item, _ in
            DispatchQueue.main.async {
                guard generation == token else { return }
                progress = nil
                if let item {
                    playVideoSound()
                    let next = AVPlayer(playerItem: item); player = next
                    if isActive { next.play() }
                } else { failed = true }
            }
        }
    }
}

private struct JournalPositions: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) { value.merge(nextValue(), uniquingKeysWith: { _, next in next }) }
}

private struct JournalPositionReporter: ViewModifier {
    let id: String
    func body(content: Content) -> some View {
        content.id(id).background {
            GeometryReader { geo in
                Color.clear.preference(key: JournalPositions.self, value: [id: geo.frame(in: .named("journal-pages")).minY])
            }
        }
    }
}

private struct JournalPages: View {
    let title: String
    let days: [JournalDay]
    let unknownIDs: [String]
    let byID: [String: PHAsset]
    let openingID: String?
    @ObservedObject var store: ReviewStore
    @Binding var selecting: Bool
    @Binding var anchor: String?
    var onOpen: (PHAsset) -> Void
    var onAddPending: ([String]) -> Void
    var onRestorePending: (String) -> Void
    @State private var restored = false
    @State private var selectedIDs: Set<String> = []
    private let columns = [GridItem(.adaptive(minimum: 140), spacing: 16)]
    private var visibleIDs: [String] { days.flatMap(\.ids) + unknownIDs }
    private var selectedAssets: [String] {
        visibleIDs.filter { selectedIDs.contains($0) && store.state.marks[$0] != .pendingDelete && byID[$0] != nil }
    }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    Text(title).font(.system(.largeTitle, design: .serif)).foregroundStyle(TidyStyle.cream)
                    if days.isEmpty && unknownIDs.isEmpty {
                        Text(AppLocalization.text("journal_empty", comment: "")).font(.body).foregroundStyle(TidyStyle.cream.opacity(0.65))
                            .padding(.vertical, 50).accessibilityIdentifier("journal-empty")
                    }
                    ForEach(days) { day in
                        page(ids: day.ids, label: dayTitle(day.date), key: String(day.date.timeIntervalSince1970))
                    }
                    if !unknownIDs.isEmpty { page(ids: unknownIDs, label: title, key: "unknown") }
                }.padding(24)
            }
            .coordinateSpace(name: "journal-pages")
            .onPreferenceChange(JournalPositions.self) { positions in
                guard restored else { return }
                if let top = positions.filter({ $0.value <= 30 }).max(by: { $0.value < $1.value }) { anchor = top.key }
            }
            .onAppear {
                guard !restored else { return }
                let saved = anchor
                DispatchQueue.main.async {
                    if let saved { proxy.scrollTo(saved, anchor: .top) }
                    DispatchQueue.main.async { restored = true }
                }
            }
        }
        .background(TidyStyle.background.ignoresSafeArea())
        .navigationTitle(AppLocalization.text("journal_mode", comment: "")).navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(AppLocalization.text(selecting ? "confirm_cancel" : "journal_select", comment: "")) {
                    selectedIDs.removeAll()
                    selecting.toggle()
                }
                .disabled(!selecting && visibleIDs.isEmpty)
                .accessibilityIdentifier("journal-select")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selecting { selectionBar }
        }
        .onChange(of: visibleIDs) { ids in selectedIDs.formIntersection(Set(ids)) }
        .onChange(of: store.state.pendingOrder) { ids in selectedIDs.subtract(ids) }
        .onDisappear { selecting = false; selectedIDs.removeAll() }
    }

    private func page(ids: [String], label: String, key: String) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack { Text(label).font(.system(.title3, design: .serif)); Spacer(); Text(String(ids.count)).font(.subheadline) }
                .foregroundStyle(TidyStyle.background)
            Rectangle().fill(TidyStyle.gold.opacity(0.4)).frame(height: 1)
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(ids, id: \.self) { id in
                    if let asset = byID[id] {
                        mediaCard(asset, label: label).modifier(JournalPositionReporter(id: id))
                    }
                }
            }
        }.padding(18).background(TidyStyle.cream, in: RoundedRectangle(cornerRadius: 6))
            .modifier(JournalPositionReporter(id: key))
    }
    private func mediaCard(_ asset: PHAsset, label: String) -> some View {
        let id = asset.localIdentifier
        let type = AppLocalization.text(asset.mediaType == .video ? "filter_videos" : "filter_photos", comment: "")
        let pending = store.state.marks[id] == .pendingDelete
        let selected = selectedIDs.contains(id)
        return Button {
            if selecting {
                if selected { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
            } else { onOpen(asset) }
        } label: {
            VStack(spacing: 8) {
                JournalThumbnail(asset: asset).frame(height: 155).clipped()
                    .overlay {
                        if pending {
                            Color.black.opacity(0.45)
                            Image(systemName: "trash.fill").font(.title2).foregroundStyle(.white)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if selecting && !pending {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.title2).foregroundStyle(selected ? TidyStyle.gold : .white)
                                .padding(8).shadow(color: .black.opacity(0.6), radius: 2)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if asset.mediaType == .video { Image(systemName: "play.circle.fill").foregroundStyle(.white).padding(8) }
                    }
                if openingID == id { ProgressView().tint(TidyStyle.gold) }
                else { Text(time(asset.creationDate)).font(.subheadline).foregroundStyle(TidyStyle.background.opacity(0.7)) }
            }.padding(8).background(.white.opacity(0.7), in: RoundedRectangle(cornerRadius: 3))
        }.buttonStyle(.plain).accessibilityIdentifier("journal-asset-\(id)")
            .accessibilityLabel(label + " " + time(asset.creationDate) + " " + type)
            .accessibilityValue(AppLocalization.text(pending ? "pending_tray" : (selected ? "journal_selected" : "journal_not_selected"), comment: ""))
            .disabled(selecting && pending)
            .overlay(alignment: .topTrailing) {
                if pending && !selecting { restoreButton(id) }
            }
    }

    private func restoreButton(_ id: String) -> some View {
        Button { onRestorePending(id) } label: {
            Image(systemName: "arrow.uturn.backward")
                .font(.body.weight(.semibold))
                .foregroundStyle(TidyStyle.background)
                .frame(width: 44, height: 44)
                .background(TidyStyle.gold, in: Circle())
        }
        .buttonStyle(.plain).padding(12)
        .accessibilityLabel(AppLocalization.text("journal_restore_pending", comment: ""))
        .accessibilityIdentifier("journal-restore-\(id)")
    }

    private var selectionBar: some View {
        Button {
            onAddPending(selectedAssets)
            selectedIDs.removeAll()
            selecting = false
        } label: {
            Label(String(format: AppLocalization.text("journal_add_selected", comment: ""), selectedAssets.count), systemImage: "trash")
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(TidyStyle.background)
                .background(TidyStyle.gold, in: Capsule())
        }
        .disabled(selectedAssets.isEmpty)
        .opacity(selectedAssets.isEmpty ? 0.45 : 1)
        .padding(.horizontal, 24).padding(.vertical, 10)
        .background(TidyStyle.background)
        .accessibilityIdentifier("journal-add-selected")
    }
    private func dayTitle(_ date: Date) -> String { date.formatted(.dateTime.month(.wide).day().weekday(.wide).locale(AppLocalization.locale)) }
    private func time(_ date: Date?) -> String { date?.formatted(.dateTime.hour().minute().locale(AppLocalization.locale)) ?? AppLocalization.text("journal_unknown", comment: "") }
}

private struct JournalThumbnail: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var failed = false
    @State private var request: PHImageRequestID?
    @State private var generation = UUID()
    var body: some View {
        ZStack {
            Rectangle().fill(TidyStyle.gold.opacity(0.12))
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else if failed {
                Button(action: load) { Label(AppLocalization.text("journal_retry", comment: ""), systemImage: "arrow.clockwise").font(.body) }.tint(TidyStyle.gold)
            } else { ProgressView().tint(TidyStyle.gold) }
        }
        .clipped()
        .task(id: JournalEntrySignature(id: asset.localIdentifier, date: asset.creationDate, modified: asset.modificationDate)) { image = nil; load() }
        .onDisappear { generation = UUID(); if let request { PhotoThumbCache.manager.cancelImageRequest(request) } }
    }
    private func load() {
        if let request { PhotoThumbCache.manager.cancelImageRequest(request) }
        let token = UUID(); generation = token; failed = false
        request = PhotoThumbCache.manager.requestImage(for: asset, targetSize: CGSize(width: 600, height: 600), contentMode: .aspectFill, options: PhotoThumbCache.options()) { result, info in
            DispatchQueue.main.async {
                guard generation == token else { return }
                if let result { image = result }
                else if (info?[PHImageCancelledKey] as? Bool) != true { failed = true }
            }
        }
    }
}
