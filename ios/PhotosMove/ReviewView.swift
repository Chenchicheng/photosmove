import AVFoundation
import AVKit
import CoreImage
import CoreLocation
import ImageIO
import LinkPresentation
import Photos
import SwiftUI
import UIKit

enum StreamYearFilter {
    static func years(in dates: [Date?], calendar: Calendar = Calendar(identifier: .gregorian)) -> [Int] {
        Set(dates.compactMap { date in
            date.map { calendar.component(.year, from: $0) }
        }).sorted(by: >)
    }

    static func includes(_ date: Date?, year: Int?, calendar: Calendar = Calendar(identifier: .gregorian)) -> Bool {
        guard let year else { return true }
        guard let date else { return false }
        return calendar.component(.year, from: date) == year
    }
}

enum StreamFilter: String, CaseIterable, Identifiable {
    case photos, videos, screenshots, selfies, live, motion, longPhoto, recent
    var id: String { rawValue }
    var requiresPro: Bool { ![StreamFilter.photos, .videos].contains(self) }
    var title: String {
        switch self {
        case .photos: return AppLocalization.text("filter_photos", comment: "")
        case .videos: return AppLocalization.text("filter_videos", comment: "")
        case .screenshots: return AppLocalization.text("filter_screenshots", comment: "")
        case .selfies: return AppLocalization.text("filter_selfies", comment: "")
        case .live: return AppLocalization.text("filter_live", comment: "")
        case .motion: return AppLocalization.text("filter_motion", comment: "")
        case .longPhoto: return AppLocalization.text("filter_long", comment: "")
        case .recent: return AppLocalization.text("filter_recent", comment: "")
        }
    }
    var symbol: String {
        switch self {
        case .photos: return "photo"
        case .videos: return "video"
        case .screenshots: return "camera.viewfinder"
        case .selfies: return "person.crop.rectangle"
        case .live: return "livephoto"
        case .motion: return "sparkles"
        case .longPhoto: return "rectangle.portrait"
        case .recent: return "clock"
        }
    }
    func includes(_ asset: PHAsset, selfies: Set<String>, motion: Set<String>) -> Bool {
        switch self {
        case .photos:
            return asset.mediaType == .image
        case .videos:
            return asset.mediaType == .video
        case .screenshots:
            return asset.mediaSubtypes.contains(.photoScreenshot)
        case .selfies:
            return selfies.contains(asset.localIdentifier)
        case .live:
            return asset.mediaSubtypes.contains(.photoLive)
        case .motion:
            return motion.contains(asset.localIdentifier)
        case .longPhoto:
            let width = asset.pixelWidth
            let height = asset.pixelHeight
            guard width > 0, height > width else { return false }
            return height * 10 >= width * 22
        case .recent:
            guard let date = asset.creationDate else { return false }
            return date.timeIntervalSinceNow > -30 * 24 * 60 * 60
        }
    }
}

enum ReviewMark: String, Codable {
    case unseen
    case keep
    case pendingDelete
}

struct ReviewState: Codable {
    var marks: [String: ReviewMark] = [:]
    var pendingOrder: [String] = []
    var cursor: String?
    var order: [String] = []
    // Optional so review files saved before deletion groups continue to decode.
    var deletionBatchAcknowledgedIDs: [String]?
}

struct DeletionBatchPolicy {
    static let preferenceKey = "cleannnn.deletionBatchSize"
    static let defaultSize = 10

    static func nextBatch<Item>(from pending: [Item], size: Int) -> ArraySlice<Item> {
        size > 0 ? pending.prefix(size) : pending[...]
    }
    private var acknowledgedIDs = Set<String>()

    mutating func acknowledge(pendingIDs: [String]) {
        acknowledgedIDs = Set(pendingIDs)
    }

    mutating func update(pendingIDs: [String], batchSize: Int, allowPrompt: Bool = true) -> Bool {
        let current = Set(pendingIDs)
        acknowledgedIDs.formIntersection(current)
        guard allowPrompt, batchSize > 0,
              current.subtracting(acknowledgedIDs).count >= batchSize else { return false }
        acknowledgedIDs = current
        return true
    }
}

struct ReviewRound {
    private(set) var count = 0
    private var reviewed = Set<String>()

    func hasReviewed(_ id: String) -> Bool { reviewed.contains(id) }

    mutating func record(_ id: String, limit: Int) -> Bool {
        guard limit > 0, count < limit, reviewed.insert(id).inserted else { return false }
        count += 1
        return count == limit
    }

    mutating func startNext() { count = 0 }
}

final class ReviewStore: ObservableObject {
    @Published var state = ReviewState()
    @Published private(set) var deletionBatchRequest = 0
    private var deletionBatchPolicy = DeletionBatchPolicy()
    private let preferences: UserDefaults
    private let url: URL
    private let persistenceQueue = DispatchQueue(label: "com.ccc.tidysync.review-persistence", qos: .utility)

    init(storageURL: URL? = nil, preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = storageURL ?? dir.appendingPathComponent("review.json")
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(ReviewState.self, from: data) {
            state = decoded
        }
        deletionBatchPolicy.acknowledge(pendingIDs: state.deletionBatchAcknowledgedIDs ?? [])
    }

    func mark(id: String, _ mark: ReviewMark) {
        let newlyPending = mark == .pendingDelete && state.marks[id] != .pendingDelete
        state.marks[id] = mark
        state.pendingOrder.removeAll { $0 == id }
        if mark == .pendingDelete {
            state.pendingOrder.append(id)
        }
        save()
        updateDeletionBatch(allowPrompt: newlyPending)
    }

    func undo() -> String? {
        guard let id = state.pendingOrder.popLast() else { return nil }
        state.marks[id] = .unseen
        state.cursor = id
        save()
        updateDeletionBatch(allowPrompt: false)
        return id
    }

    func markPending(ids: [String]) {
        var next = state
        var pending = Set(next.pendingOrder)
        for id in ids where pending.insert(id).inserted {
            next.marks[id] = .pendingDelete
            next.pendingOrder.append(id)
        }
        guard next.pendingOrder != state.pendingOrder else { return }
        state = next
        save()
        updateDeletionBatch(allowPrompt: true)
    }

    func restorePending(id: String) {
        guard state.marks[id] == .pendingDelete else { return }
        var next = state
        next.marks[id] = .unseen
        next.pendingOrder.removeAll { $0 == id }
        state = next
        save()
        updateDeletionBatch(allowPrompt: false)
    }

    func remove(_ id: String) {
        state.marks[id] = nil
        state.pendingOrder.removeAll { $0 == id }
        save()
        updateDeletionBatch(allowPrompt: false)
    }

    func setCursor(_ id: String?) {
        guard state.cursor != id else { return }
        state.cursor = id
        save()
    }

    func ensureOrder(_ assets: [PHAsset]) {
        let ids = assets.map(\.localIdentifier)
        let present = Set(ids)
        var order = state.order.filter { present.contains($0) }
        let known = Set(order)
        let newcomers = ids.filter { !known.contains($0) }.shuffled()
        if order.isEmpty {
            order = ids.shuffled()
        } else if !newcomers.isEmpty {
            order.insert(contentsOf: newcomers, at: 0)
        } else if order == state.order {
            return
        }
        state.order = order
        save()
    }

    func promote(_ ids: [String]) {
        state.order = ids
        state.cursor = ids.first
        save()
    }

    func clearMarks(_ ids: [String]) {
        let dropping = Set(ids)
        for id in ids {
            state.marks[id] = nil
        }
        state.pendingOrder.removeAll { dropping.contains($0) }
        save()
        updateDeletionBatch(allowPrompt: false)
    }

    func acknowledgeDeletionBatch() {
        deletionBatchPolicy.acknowledge(pendingIDs: state.pendingOrder)
        guard state.deletionBatchAcknowledgedIDs != state.pendingOrder else { return }
        state.deletionBatchAcknowledgedIDs = state.pendingOrder
        save()
    }

    private func updateDeletionBatch(allowPrompt: Bool) {
        let size = (preferences.object(forKey: DeletionBatchPolicy.preferenceKey) as? Int)
            ?? DeletionBatchPolicy.defaultSize
        let shouldPresent = deletionBatchPolicy.update(pendingIDs: state.pendingOrder, batchSize: size, allowPrompt: allowPrompt)
        let pending = Set(state.pendingOrder)
        let acknowledged = shouldPresent ? state.pendingOrder
            : (state.deletionBatchAcknowledgedIDs ?? []).filter { pending.contains($0) }
        if state.deletionBatchAcknowledgedIDs != acknowledged {
            state.deletionBatchAcknowledgedIDs = acknowledged
            save()
        }
        if shouldPresent { deletionBatchRequest += 1 }
    }

    func reshuffle(_ assets: [PHAsset]) {
        state.order = assets.map(\.localIdentifier).shuffled()
        state.cursor = state.order.first
        save()
    }

    private func save() {
        let snapshot = state
        let destination = url
        persistenceQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: destination, options: .atomic)
            }
        }
    }

    func flush() {
        persistenceQueue.sync {}
    }
}

enum VideoDeletionNavigation {
    static func nextID(deleting id: String, in ids: [String]) -> String? {
        guard let index = ids.firstIndex(of: id), ids.count > 1 else { return nil }
        return ids[index + 1 < ids.count ? index + 1 : index - 1]
    }
}

struct ReviewView: View {
    let assets: [PHAsset]
    @ObservedObject var store: ReviewStore
    @ObservedObject var stats: StatsStore
    @ObservedObject var membership: MembershipStore
    var onConfirm: ([String]) -> Void
    var onUpgrade: () -> Void
    var onBackup: () -> Void = {}
    var isCovered = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var showStats = false
    @State private var showMore = false
    @AppStorage(AppLocalization.preferenceKey) private var language = AppLocalization.defaultLanguage
    @AppStorage(DeletionBatchPolicy.preferenceKey) private var deletionBatchSize = DeletionBatchPolicy.defaultSize
    @State private var reviewRound = ReviewRound()
    @State private var showRoundComplete = false
    @State private var openPendingAfterRound = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum MoreAction { case upgrade, shuffle, undo, guide, stats, backup }
    @State private var moreAction: MoreAction?
    @State private var zoomedPhoto: PhotoZoomItem?
    @State private var dragOffset: CGFloat = 0
    @State private var focus: CGFloat = 0
    @State private var dragAxis = 0
    @State private var focusAtStart: CGFloat = 0
    @State private var draggedID: String?
    @State private var gestureCenterID: String?
    @State private var focusedID: String?
    @State private var lastAllowedID: String?
    @State private var checkingReviewID: String?
    @State private var pagingVideos = false
    @State private var videoFocus: CGFloat = 0
    @State private var videoFocusAtStart: CGFloat = 0
    @State private var playingID: String?
    @State private var favoriteOverrides: [String: Bool] = [:]
    @State private var shareBusy = false
    @State private var filter: StreamFilter = .photos
    @State private var selectedYear: Int?
    @State private var selfieIDs: Set<String> = []
    @State private var motionIDs: Set<String> = []
    @AppStorage("photosmove.swipeHintSeen") private var swipeHintSeen = false
    @AppStorage("tidysync.reviewSwipeTipCompleted") private var reviewSwipeTipSeen = false
    @State private var showReviewSwipeTip = false
    @State private var showPending = false
    @State private var confirmedDeletionIDs: [String] = []
    @State private var reviewing = false
    @State private var journalMode = false
    @State private var sourceAssets: [PHAsset] = []
    @State private var session: [PHAsset] = []
    @State private var sessionVideos: [PHAsset] = []
    @State private var sessionPositions: [String: Int] = [:]
    @State private var showGuide = false
    @State private var guideStep = 0
    @State private var cardPixelSize = CGSize(width: 1, height: 1)

    private let settle = Animation.spring(response: 0.42, dampingFraction: 0.86)
    private let pageGap: CGFloat = 112

    private var queue: [PHAsset] { session }

    private var availableYears: [Int] {
        StreamYearFilter.years(in: sourceAssets.map(\.creationDate))
    }

    private func matchingAssets() -> [PHAsset] {
        let calendar = Calendar(identifier: .gregorian)
        let matching = sourceAssets.filter {
            filter.includes($0, selfies: selfieIDs, motion: motionIDs)
                && StreamYearFilter.includes($0.creationDate, year: selectedYear, calendar: calendar)
        }
        let byID = Dictionary(matching.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var ordered: [PHAsset] = []
        for id in store.state.order {
            guard let asset = byID[id], seen.insert(id).inserted else { continue }
            ordered.append(asset)
        }
        for asset in matching where seen.insert(asset.localIdentifier).inserted {
            ordered.append(asset)
        }
        return ordered
    }

    private func unmarked(_ list: [PHAsset]) -> [PHAsset] {
        list.filter {
            let mark = store.state.marks[$0.localIdentifier]
            return mark != .keep && mark != .pendingDelete
        }
    }

    private var pendingAssets: [PHAsset] {
        guard !store.state.pendingOrder.isEmpty else { return [] }
        let byID = Dictionary(sourceAssets.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        return store.state.pendingOrder.compactMap { byID[$0] }
    }

    private func reloadSession() {
        let next = unmarked(matchingAssets())
        session = next
        sessionVideos = next.filter { $0.mediaType == .video }
        sessionPositions = Dictionary(next.enumerated().map { ($0.element.localIdentifier, $0.offset) }, uniquingKeysWith: { first, _ in first })
        if reviewing && session.isEmpty {
            reviewing = false
            pagingVideos = false
            playingID = nil
        }
        let maxFocus = CGFloat(max(session.count - 1, 0))
        if focus > maxFocus || focus < 0 {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { focus = min(max(focus, 0), maxFocus) }
        }
        warmWindow(around: visualIndex)
    }

    private var visualIndex: Int {
        guard !queue.isEmpty else { return 0 }
        return min(max(Int(focus.rounded()), 0), queue.count - 1)
    }

    private var currentIndex: Int { visualIndex }

    private var videoQueue: [PHAsset] {
        sessionVideos
    }

    private var centeredAsset: PHAsset? {
        if let focusedID, let index = sessionPositions[focusedID], queue.indices.contains(index) {
            return queue[index]
        }
        guard queue.indices.contains(visualIndex) else { return nil }
        return queue[visualIndex]
    }

    private var backdropAsset: PHAsset? {
        if reviewing {
            return queue.indices.contains(visualIndex) ? queue[visualIndex] : nil
        }
        let previews = previewAssets
        return previews.count > 2 ? previews[2] : previews.first
    }

    private var reviewCanvas: some View {
        ZStack {
            if pagingVideos {
                Color.black.ignoresSafeArea()
            } else {
                PhotoColorBackdrop(asset: backdropAsset)
            }
            if reviewing {
                streamScreen.id("review")
            } else {
                entryStack.id("entry")
            }
            if showGuide {
                guideOverlay
            }
        }
        .animation(nil, value: reviewing)
        .animation(nil, value: pagingVideos)
        .onChange(of: visualIndex) { _ in trackDisplayedAsset() }
        .onChange(of: Int(videoFocus.rounded())) { _ in trackDisplayedAsset() }
        .onChange(of: centeredAsset?.localIdentifier) { _ in trackDisplayedAsset() }
        .onChange(of: reviewing) { active in
            if active {
                trackDisplayedAsset()
            } else { showReviewSwipeTip = false }
        }
        .onChange(of: membership.hasPro) { active in
            if !active && filter.requiresPro { select(.photos) }
            trackDisplayedAsset()
        }
        .onChange(of: membership.entitlementsLoaded) { _ in trackDisplayedAsset() }
    }

    private var interactiveReview: some View {
        reviewCanvas
        .overlay(alignment: .top) {
            if reviewing && !pagingVideos && showReviewSwipeTip {
                Label(AppLocalization.text("review_swipe_tip", comment: ""), systemImage: "arrow.up")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TidyStyle.gold)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(TidyStyle.background.opacity(0.9), in: Capsule())
                    .overlay(Capsule().strokeBorder(TidyStyle.gold.opacity(0.2)))
                    .padding(.top, 64)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("review-swipe-tip")
            }
        }
        .task(id: reviewTipEligible) {
            guard reviewTipEligible else { showReviewSwipeTip = false; return }
            showReviewSwipeTip = true
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            guard !Task.isCancelled, reviewTipEligible else { return }
            reviewSwipeTipSeen = true
            withAnimation(.easeOut(duration: 0.3)) { showReviewSwipeTip = false }
        }
        .onAppear {
            sourceAssets = assets
            store.ensureOrder(sourceAssets)
            reloadSession()
            restoreCursor()
            adoptFocus()
            warmWindow(around: visualIndex)
            loadSpecialSets()
        }
        .onChange(of: assets) { updatedAssets in
            sourceAssets = updatedAssets
            store.ensureOrder(updatedAssets)
            reloadSession()
            if let focusedID, let index = queue.firstIndex(where: { $0.localIdentifier == focusedID }) {
                focus = CGFloat(index)
            }
            adoptFocus()
            if pagingVideos {
                if let asset = centeredAsset, asset.mediaType == .video {
                    enterVideo(asset)
                } else {
                    pagingVideos = false
                    playingID = nil
                }
            }
            PhotoLibrary.traceDeletion("view refreshed source=\(sourceAssets.count), queue=\(queue.count)")
        }
        .onChange(of: store.state.pendingOrder.count) { _ in
            reloadSession()
            adoptFocus()
        }
        .onChange(of: store.state.marks.count) { _ in
            reloadSession()
            adoptFocus()
        }
        .onChange(of: selfieIDs.count) { _ in
            reloadSession()
            adoptFocus()
        }
        .onChange(of: motionIDs.count) { _ in
            reloadSession()
            adoptFocus()
        }
    }

    var body: some View {
        ZStack {
            interactiveReview
                .opacity(journalMode ? 0 : 1)
                .allowsHitTesting(!journalMode)
                .accessibilityHidden(journalMode)
            TimeJournalView(assets: assets, active: journalMode, membership: membership, store: store,
                header: modeTopBar, onPending: { showPending = true }, onUpgrade: onUpgrade)
                .opacity(journalMode ? 1 : 0)
                .allowsHitTesting(journalMode)
                .accessibilityHidden(!journalMode)
        }
        .sheet(isPresented: $showStats) {
            StatsSheet(stats: stats)
        }
        .sheet(isPresented: $showMore, onDismiss: performMoreAction) {
            moreSheet
                .presentationDetents([.height(550)])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showRoundComplete, onDismiss: {
            if openPendingAfterRound {
                openPendingAfterRound = false
                showPending = true
            } else {
                trackDisplayedAsset()
            }
        }) {
            roundComplete
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showPending, onDismiss: {
            let ids = confirmedDeletionIDs
            confirmedDeletionIDs = []
            if !ids.isEmpty { onConfirm(ids) }
        }) {
            PendingTray(assets: pendingAssets, batchSize: deletionBatchSize) { ids in
                confirmedDeletionIDs = ids
                showPending = false
            }
        }
        .onChange(of: showPending) { shown in
            if shown { store.acknowledgeDeletionBatch() }
        }
        .onChange(of: deletionBatchSize) { _ in
            store.acknowledgeDeletionBatch()
            reviewRound.startNext()
        }
        .fullScreenCover(item: $zoomedPhoto) { item in
            PhotoZoomView(asset: item.asset, isFavorite: Binding(
                get: { favoriteOverrides[item.id] ?? item.asset.isFavorite },
                set: { favoriteOverrides[item.id] = $0 }
            ), canRestore: !store.state.pendingOrder.isEmpty, onRestore: {
                jumpUndo()
                if let restored = centeredAsset, restored.mediaType == .image {
                    zoomedPhoto = PhotoZoomItem(asset: restored)
                } else {
                    zoomedPhoto = nil
                }
            }, shareFile: { await shareFile(for: item.asset) })
            .id(item.id)
        }
    }

    private var reviewTipEligible: Bool {
        guard reviewing, !pagingVideos, !reviewSwipeTipSeen,
              !isCovered, !showStats, !showMore, !showPending, !showGuide, !showRoundComplete,
              zoomedPhoto == nil, !shareBusy, scenePhase == .active,
              let asset = centeredAsset, asset.mediaType == .image else { return false }
        return membership.canReview(asset.localIdentifier)
    }

    private func recordRoundSwipe(_ id: String) {
        guard reviewing, !journalMode, !showRoundComplete, membership.canReview(id) else { return }
        if reviewRound.record(id, limit: deletionBatchSize) {
            showRoundComplete = true
        }
    }

    private var roundProgress: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(TidyStyle.cream.opacity(0.16))
                Capsule().fill(TidyStyle.gold)
                    .frame(width: geometry.size.width * min(1, CGFloat(reviewRound.count) / CGFloat(max(1, deletionBatchSize))))
            }
        }
        .frame(height: 3)
        .padding(.horizontal, 20)
        .padding(.vertical, 4)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: reviewRound.count)
        .accessibilityLabel(AppLocalization.text("review_round_progress", comment: ""))
        .accessibilityValue("\(reviewRound.count)/\(deletionBatchSize)")
        .accessibilityIdentifier("review-round-progress")
    }

    private var roundComplete: some View {
        ScrollView {
            let pendingCount = pendingAssets.count
            VStack(spacing: 18) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(TidyStyle.gold)
                    .accessibilityHidden(true)
                Text(AppLocalization.text("review_round_complete", comment: ""))
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("review-round-complete")
                if pendingCount > 0 {
                    Button {
                        reviewRound.startNext()
                        openPendingAfterRound = true
                        showRoundComplete = false
                    } label: {
                        Label(String(format: AppLocalization.text("review_round_pending", comment: ""), pendingCount),
                              systemImage: "tray.full")
                    }
                    .buttonStyle(TidyPrimaryButton())
                    .accessibilityIdentifier("review-round-pending")
                }
                if queue.contains(where: { !reviewRound.hasReviewed($0.localIdentifier) }) {
                    Button(AppLocalization.text("review_round_next", comment: "")) {
                        reviewRound.startNext()
                        advanceToUnreviewedItem()
                        showRoundComplete = false
                    }
                    .buttonStyle(TidyPrimaryButton(prominent: pendingCount == 0))
                    .accessibilityIdentifier("review-round-next")
                }
                Button(AppLocalization.text("review_round_done", comment: "")) {
                    reviewRound.startNext()
                    reviewing = false
                    pagingVideos = false
                    playingID = nil
                    showRoundComplete = false
                }
                .foregroundStyle(TidyStyle.cream.opacity(0.7))
            }
            .padding(26)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(TidyStyle.cream)
        .background(TidyStyle.background.ignoresSafeArea())
        .interactiveDismissDisabled()
    }

    private func advanceToUnreviewedItem() {
        if let centeredAsset, !reviewRound.hasReviewed(centeredAsset.localIdentifier) { return }
        guard let next = queue.first(where: { !reviewRound.hasReviewed($0.localIdentifier) }) else { return }
        if next.mediaType == .video { enterVideo(next) }
        else { showPhoto(next) }
    }

    private var streamScreen: some View {
        ZStack {
            pagerLayer
            controlsLayer
        }
        .overlay(alignment: .bottomTrailing) {
            if pagingVideos {
                videoRail
                    .padding(.trailing, 16)
                    .padding(.bottom, 108)
            }
        }
    }

    private var pagerLayer: some View {
        Group {
            if pagingVideos {
                videoPager
            } else {
                photoFan
            }
        }
    }

    private var photoFan: some View {
        GeometryReader { geo in
            let card = ReviewLayout.cardSize(in: geo.size)
            let cardW = card.width
            let cardH = card.height
            ZStack {
                ForEach(fanItems, id: \.asset.localIdentifier) { item in
                    let pose = fanPose(slot: item.slot, id: item.asset.localIdentifier)
                    ZStack(alignment: .bottom) {
                        Group {
                            if membership.canReview(item.asset.localIdentifier) { AssetPage(asset: item.asset) }
                            else { quotaCard }
                        }
                            .frame(width: cardW, height: cardH)
                            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                            .onTapGesture {
                                guard membership.canReview(item.asset.localIdentifier) else { onUpgrade(); return }
                                guard item.asset.mediaType == .image,
                                      item.asset.localIdentifier == centeredAsset?.localIdentifier,
                                      dragAxis == 0 else { return }
                                zoomedPhoto = PhotoZoomItem(asset: item.asset)
                            }
                            .accessibilityHint(AppLocalization.text("zoom_hint", comment: ""))
                        if abs(pose.place) < 1.15 {
                            MomentLabel(asset: item.asset)
                                .padding(.bottom, 16)
                                .opacity(Double(max(0, 1 - abs(pose.place) * 1.35)))
                                .allowsHitTesting(false)
                        }
                    }
                    .scaleEffect(pose.scale)
                    .rotationEffect(.degrees(pose.rotation))
                    .offset(x: pose.x, y: pose.y)
                    .zIndex(pose.z)
                    .opacity(abs(pose.place) > 1.2 ? 0 : 1)
                    .transition(.identity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .contentShape(Rectangle())
            .highPriorityGesture(photoDrag)
            .background {
                MediaViewportReader { pixels in
                    let size = ReviewLayout.cardSize(in: geo.size)
                    let scale = pixels.width / max(1, geo.size.width)
                    cardPixelSize = ReviewLayout.pixelSize(size, scale: scale)
                    warmWindow(around: visualIndex)
                }
            }
        }
    }

    private var videoPager: some View {
        GeometryReader { geo in
            let height = geo.size.height
            ZStack {
                Color.black
                ForEach(videoItems, id: \.asset.localIdentifier) { item in
                    Group {
                        if membership.canReview(item.asset.localIdentifier) {
                            VideoStage(asset: item.asset, plays: playingID == item.asset.localIdentifier)
                        } else { quotaCard }
                    }
                        .frame(width: geo.size.width, height: height)
                        .clipped()
                        .offset(y: (CGFloat(item.index) - videoFocus) * height)
                }
            }
            .frame(width: geo.size.width, height: height)
            .contentShape(Rectangle())
            .gesture(videoDrag(pageHeight: height))
        }
        .ignoresSafeArea()
        .background(Color.black.ignoresSafeArea())
    }

    private var controlsLayer: some View {
        VStack(spacing: 0) {
            topBar
            if deletionBatchSize > 0 { roundProgress }
            Spacer()
            if queue.isEmpty && reviewing {
                Text(AppLocalization.text("empty_none", comment: ""))
                    .font(.subheadline)
                    .foregroundStyle(cream.opacity(0.7))
                Spacer()
            }
            deletionControls
                .padding(.bottom, pagingVideos ? 36 : 12)
            if !queue.isEmpty && !pagingVideos {
                actionRow
            }
        }
        .foregroundStyle(cream)
    }

    @ViewBuilder private var topBar: some View {
        if !journalMode { modeTopBar }
    }

    private var modeTopBar: some View {
        HStack(spacing: 8) {
            if reviewing {
                MediaBackButton {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        reviewing = false
                        pagingVideos = false
                        playingID = nil
                        if filter == .videos {
                            randomizeVideoEntry()
                        }
                    }
                }
                .accessibilityIdentifier("review-back")
            } else {
                if !journalMode { filterMenu }
                modeMenu
            }
            Spacer()
            if reviewing && pagingVideos, let asset = centeredAsset {
                BackedUpBadge(asset: asset, showsDate: true)
            }
            Button {
                moreAction = nil
                showMore = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(cream.opacity(0.8))
                    .frame(width: 36, height: 36)
            }
            .accessibilityIdentifier("review-more")
        }
        .padding(.horizontal, reviewing ? 16 : 20)
        .padding(.top, reviewing ? 8 : 6)
    }

    private var modeMenu: some View {
        Menu {
            Button { journalMode = false } label: {
                Label(AppLocalization.text("journal_random", comment: ""),
                      systemImage: journalMode ? "shuffle" : "checkmark")
            }.accessibilityIdentifier("journal-random-mode")
            Button { journalMode = true } label: {
                Label(AppLocalization.text("journal_mode", comment: ""),
                      systemImage: journalMode ? "checkmark" : "book.closed")
            }.accessibilityIdentifier("journal-mode")
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                Text(AppLocalization.text(journalMode ? "journal_mode" : "journal_random", comment: ""))
                    .font(.subheadline.weight(.medium))
            }
            .foregroundStyle(cream)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(cream.opacity(0.1), in: Capsule())
        }
        .accessibilityIdentifier("review-mode")
        .accessibilityValue(AppLocalization.text(journalMode ? "journal_mode" : "journal_random", comment: ""))
    }

    private var filterMenu: some View {
        Menu {
            ForEach(StreamFilter.allCases) { item in
                Button {
                    if item.requiresPro && !membership.hasPro { onUpgrade() }
                    else { select(item) }
                } label: {
                    Label(item.title, systemImage: item.requiresPro && !membership.hasPro ? "lock" : item.symbol)
                }
            }
            Section(AppLocalization.text("filter_year", comment: "")) {
                Button {
                    selectYear(nil)
                } label: {
                    Label(AppLocalization.text("filter_all_years", comment: ""),
                          systemImage: selectedYear == nil ? "checkmark" : "calendar")
                }
                .accessibilityIdentifier("review-year-all")
                ForEach(availableYears, id: \.self) { year in
                    Button {
                        selectYear(year)
                    } label: {
                        Label(String(year), systemImage: selectedYear == year ? "checkmark" : "calendar")
                    }
                    .accessibilityIdentifier("review-year-\(year)")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                Text(filter.title)
                    .font(.subheadline.weight(.medium))
                if let selectedYear {
                    Text(String(selectedYear))
                        .font(.subheadline.weight(.medium))
                }
            }
            .foregroundStyle(cream)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(cream.opacity(0.1), in: Capsule())
        }
        .accessibilityIdentifier("review-filter")
    }

    private var moreSheet: some View {
        ZStack {
            TidyStyle.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    TidySheetHeader(title: AppLocalization.text("more_title", comment: ""), close: { showMore = false })
                    HStack(spacing: 12) {
                        Image(systemName: "rectangle.split.3x1").foregroundStyle(TidyStyle.gold)
                        Text(AppLocalization.text("delete_batch_title", comment: "")).font(.subheadline)
                        Spacer(minLength: 4)
                        DeletionBatchMenu(size: $deletionBatchSize)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 20))
                    Button { chooseMore(.upgrade) } label: {
                        HStack(spacing: 16) {
                            Image(systemName: "sparkles").font(.title2).foregroundStyle(TidyStyle.gold)
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Cleannnn Pro").font(.system(size: 23, weight: .light, design: .serif))
                                Text(membership.hasPro ? AppLocalization.text("pro_active", comment: "") : String(format: AppLocalization.text("pro_free_remaining", comment: ""), membership.remaining))
                                    .font(.caption).foregroundStyle(TidyStyle.cream.opacity(0.5))
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right").foregroundStyle(TidyStyle.gold)
                        }
                        .padding(20)
                        .background(TidyStyle.gold.opacity(0.08), in: RoundedRectangle(cornerRadius: 22))
                        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(TidyStyle.gold.opacity(0.2)))
                    }.buttonStyle(.plain)
                    VStack(spacing: 0) {
                        moreRow("externaldrive.badge.wifi", "backup_title", .backup)
                        moreRow("chart.bar.xaxis", "stats_title", .stats)
                    }.background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 22))
                    VStack(spacing: 0) {
                        moreRow("shuffle", "reshuffle", .shuffle)
                        moreRow("arrow.uturn.backward", "undo", .undo, enabled: !store.state.pendingOrder.isEmpty)
                        moreRow("hand.draw", "guide_again", .guide)
                    }.background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 22))
                    HStack(spacing: 16) {
                        Image(systemName: "globe").frame(width: 22).foregroundStyle(TidyStyle.gold)
                        Text(AppLocalization.text("language_title", comment: "")).font(.subheadline)
                        Spacer()
                        Picker(AppLocalization.text("language_title", comment: ""), selection: $language) {
                            ForEach(AppLanguage.allCases) { item in
                                Text(item.title).tag(item.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .tint(TidyStyle.gold)
                        .accessibilityIdentifier("app-language")
                    }
                    .padding(20)
                    .background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 22))
                }.padding(26).foregroundStyle(TidyStyle.cream)
            }
        }
    }

    private func moreRow(_ symbol: String, _ title: String, _ action: MoreAction, enabled: Bool = true) -> some View {
        Button { chooseMore(action) } label: {
            HStack(spacing: 16) {
                Image(systemName: symbol).frame(width: 22).foregroundStyle(TidyStyle.gold)
                Text(AppLocalization.text(title, comment: "")).font(.subheadline)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(TidyStyle.cream.opacity(0.25))
            }.padding(.horizontal, 20).padding(.vertical, 16).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.3)
    }

    private func chooseMore(_ action: MoreAction) {
        moreAction = action
        showMore = false
    }

    private func performMoreAction() {
        let action = moreAction
        moreAction = nil
        switch action {
        case .upgrade: onUpgrade()
        case .shuffle: reshuffle()
        case .undo: jumpUndo()
        case .guide: guideStep = 0; showGuide = true
        case .stats: showStats = true
        case .backup: onBackup()
        case nil: break
        }
    }

    private func loadSpecialSets() {
        let photos = assets
        DispatchQueue.global(qos: .utility).async {
            let selfies = PhotoLibrary.selfieIdentifiers()
            var motion = Set<String>()
            for asset in photos where asset.mediaType == .image {
                let resources = PHAssetResource.assetResources(for: asset)
                let isMotion = resources.contains { resource in
                    resource.uniformTypeIdentifier == "com.compuserve.gif"
                        || resource.originalFilename.lowercased().hasSuffix(".gif")
                }
                if isMotion { motion.insert(asset.localIdentifier) }
            }
            DispatchQueue.main.async {
                selfieIDs = selfies
                motionIDs = motion
            }
        }
    }

    private var entryStack: some View {
        VStack(spacing: 0) {
            topBar
            Button(action: openStack) {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    GeometryReader { geometry in
                        let scale = ReviewLayout.previewScale(in: geometry.size)
                        stackPreview
                            .scaleEffect(scale)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                    Text(AppLocalization.text("home_tap_to_clean", comment: ""))
                        .font(.subheadline.weight(.medium))
                        .tracking(2)
                        .foregroundStyle(cream.opacity(0.65))
                        .padding(.top, 22)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("start-cleaning")
            deletionControls
                .padding(.bottom, 12)
        }
    }

    private var previewAssets: [PHAsset] {
        Array(session.prefix(3))
    }

    private func randomizeVideoEntry() {
        let shuffledIDs = unmarked(matchingAssets()).map(\.localIdentifier).shuffled()
        let shuffledSet = Set(shuffledIDs)
        let otherIDs = store.state.order.filter { !shuffledSet.contains($0) }
        store.promote(shuffledIDs + otherIDs)
        focus = 0
        videoFocus = 0
        dragOffset = 0
        dragAxis = 0
        draggedID = nil
        gestureCenterID = nil
        reloadSession()
        focusedID = session.first?.localIdentifier
    }

    private var stackPreview: some View {
        ZStack {
            if sourceAssets.isEmpty {
                ProgressView().tint(cream)
            } else if previewAssets.isEmpty {
                Text(AppLocalization.text("empty_none", comment: ""))
                    .font(.subheadline)
                    .foregroundStyle(cream.opacity(0.7))
            } else {
                stackCard(0, rotation: -8, shift: CGSize(width: -108, height: 18), scale: 0.92)
                stackCard(1, rotation: 8, shift: CGSize(width: 108, height: 18), scale: 0.92)
                stackCard(2, rotation: 0, shift: .zero, scale: 1)
            }
        }
        .id(filter.rawValue + previewAssets.map(\.localIdentifier).joined(separator: "|"))
        .frame(height: 460)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    private struct FanItem {
        var slot: Int
        var asset: PHAsset
    }

    private struct VideoItem {
        var index: Int
        var asset: PHAsset
    }

    private var videoItems: [VideoItem] {
        guard !videoQueue.isEmpty else { return [] }
        let base = min(max(Int(videoFocus.rounded()), 0), videoQueue.count - 1)
        return (-1...1).compactMap { delta in
            let index = base + delta
            guard videoQueue.indices.contains(index) else { return nil }
            return VideoItem(index: index, asset: videoQueue[index])
        }
    }

    private var fanItems: [FanItem] {
        guard !queue.isEmpty else { return [] }
        let base = currentIndex
        return (-2...2).compactMap { delta in
            let slot = base + delta
            guard queue.indices.contains(slot) else { return nil }
            return FanItem(slot: slot, asset: queue[slot])
        }
    }

    private func fanPose(slot: Int, id: String) -> (x: CGFloat, y: CGFloat, rotation: Double, scale: CGFloat, z: Double, place: CGFloat) {
        let place = CGFloat(slot) - focus
        let x = fanX(place)
        let vertical: CGFloat = id == draggedID ? dragOffset : 0
        let y = vertical - 18 + abs(place) * 26
        let rotation = Double(place) * 16
        let scale = 1 - min(abs(place), 1.15) * 0.13
        let z = 4 - Double(abs(place))
        return (x, y, rotation, scale, z, place)
    }

    private func fanX(_ place: CGFloat) -> CGFloat {
        let sign: CGFloat = place < 0 ? -1 : 1
        let magnitude = abs(place)
        return sign * (min(magnitude, 1) * pageGap + max(magnitude - 1, 0) * 176)
    }

    private func warmWindow(around slot: Int) {
        guard !queue.isEmpty else {
            PhotoThumbCache.warm([], target: cardPixelSize)
            return
        }
        let lower = max(0, slot - 3)
        let upper = min(queue.count - 1, slot + 3)
        PhotoThumbCache.warm((lower...upper).map { queue[$0] }, target: cardPixelSize)
    }

    private func openStack() {
        guard !previewAssets.isEmpty else { return }
        if queue.isEmpty {
            store.clearMarks(categoryIDs)
        }
        let front = previewAssets.map(\.localIdentifier)
        let rest = categoryIDs.filter { !front.contains($0) }.shuffled()
        store.promote(front + rest)
        reviewRound = ReviewRound()
        reloadSession()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            focus = 0
            dragOffset = 0
            dragAxis = 0
            draggedID = nil
            gestureCenterID = nil
            focusedID = session.first?.localIdentifier
            videoFocus = 0
            playingID = nil
            pagingVideos = false
            reviewing = true
        }
        if let first = session.first, first.mediaType == .video {
            enterVideo(first)
        }
    }

    private var quotaCard: some View {
        Button(action: onUpgrade) {
            VStack(spacing: 14) {
                Image(systemName: "sparkles").font(.system(size: 36, weight: .light)).foregroundStyle(gold)
                Text(AppLocalization.text("pro_daily_limit", comment: "")).font(.headline)
                Text(AppLocalization.text("pro_unlock", comment: "")).font(.subheadline)
                    .foregroundStyle(TidyStyle.background)
                    .padding(.horizontal, 24).padding(.vertical, 14)
                    .background(gold, in: Capsule())
            }
            .foregroundStyle(cream)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(TidyStyle.background)
        }
    }

    private func trackDisplayedAsset() {
        guard reviewing, !showRoundComplete, membership.entitlementsLoaded else { return }
        let displayed: PHAsset?
        if pagingVideos {
            let index = min(max(Int(videoFocus.rounded()), 0), max(0, videoQueue.count - 1))
            displayed = videoQueue.indices.contains(index) ? videoQueue[index] : nil
        } else {
            displayed = queue.indices.contains(visualIndex) ? queue[visualIndex] : nil
        }
        guard let displayed else { return }
        if membership.recordReview(displayed.localIdentifier) {
            lastAllowedID = displayed.localIdentifier
            return
        }
        let id = displayed.localIdentifier
        guard checkingReviewID != id else { return }
        checkingReviewID = id
        Task { @MainActor in
            await membership.refreshEntitlements()
            guard checkingReviewID == id else { return }
            checkingReviewID = nil
            guard reviewing else { return }
            let currentID = pagingVideos
                ? (videoQueue.indices.contains(Int(videoFocus.rounded())) ? videoQueue[Int(videoFocus.rounded())].localIdentifier : nil)
                : (queue.indices.contains(visualIndex) ? queue[visualIndex].localIdentifier : nil)
            guard currentID == id else { trackDisplayedAsset(); return }
            if membership.recordReview(id) {
                lastAllowedID = id
                return
            }
            membership.saveEntitlementDiagnostics(reason: "review-blocked-after-refresh")
            rejectCurrentReview()
        }
    }

    private func rejectCurrentReview() {
        if let lastAllowedID, let previous = queue.first(where: { $0.localIdentifier == lastAllowedID }) {
            if previous.mediaType == .video { enterVideo(previous) }
            else { showPhoto(previous) }
        } else {
            reviewing = false
            pagingVideos = false
            playingID = nil
        }
        onUpgrade()
    }

    private var categoryIDs: [String] {
        matchingAssets().map(\.localIdentifier)
    }

    private func stackCard(_ offset: Int, rotation: Double, shift: CGSize, scale: CGFloat) -> some View {
        Group {
            if previewAssets.indices.contains(offset) {
                ZStack(alignment: .bottom) {
                    AssetPage(asset: previewAssets[offset])
                        .id(previewAssets[offset].localIdentifier)
                        .allowsHitTesting(false)
                        .frame(width: 214, height: 286)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    if offset == 2 {
                        MomentLabel(asset: previewAssets[offset])
                            .padding(.bottom, 8)
                            .allowsHitTesting(false)
                    }
                }
                    .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(cream.opacity(0.9), lineWidth: 2))
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 6)
                    .scaleEffect(scale)
                    .rotationEffect(.degrees(rotation))
                    .offset(shift)
                    .zIndex(offset == 2 ? 2 : 0)
            }
        }
    }

    @ViewBuilder private var deletionControls: some View {
        if !journalMode {
            PendingDeletionButton(count: pendingAssets.count) {
                showPending = true
            }
        }
    }

    private var videoRail: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 18) { videoRailButtons }
            HStack(spacing: 12) { videoRailButtons }
        }
    }

    @ViewBuilder private var videoRailButtons: some View {
            railButton(symbol: "arrow.uturn.backward", enabled: !store.state.pendingOrder.isEmpty) { jumpUndo() }
            railButton(symbol: currentFavorite ? "heart.fill" : "heart", enabled: centeredAsset != nil, gold: currentFavorite) { toggleFavorite() }
            railButton(symbol: "square.and.arrow.up", enabled: centeredAsset != nil && !shareBusy) { shareCurrent() }
            railButton(symbol: "trash", enabled: centeredAsset != nil) { dropCurrentVideo() }
    }

    private func railButton(symbol: String, enabled: Bool, gold: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(gold ? self.gold : .white)
                .frame(width: 46, height: 46)
                .background(.black.opacity(0.38), in: Circle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityIdentifier("video-action-" + symbol)
    }

    private var actionRow: some View {
        HStack(spacing: 22) {
            PhotoActionButton(
                symbol: "arrow.uturn.backward",
                title: AppLocalization.text("restore_action", comment: ""),
                filled: false,
                enabled: !store.state.pendingOrder.isEmpty
            ) {
                jumpUndo()
            }
            PhotoActionButton(
                symbol: currentFavorite ? "heart.fill" : "heart",
                title: AppLocalization.text("favorite_action", comment: ""),
                filled: currentFavorite,
                enabled: centeredAsset != nil
            ) {
                toggleFavorite()
            }
            PhotoActionButton(
                symbol: "square.and.arrow.up",
                title: AppLocalization.text("share_action", comment: ""),
                filled: false,
                enabled: centeredAsset != nil && !shareBusy
            ) {
                shareCurrent()
            }
        }
        .padding(.bottom, 26)
    }

    private var currentFavorite: Bool {
        guard let asset = centeredAsset else { return false }
        return favoriteOverrides[asset.localIdentifier] ?? asset.isFavorite
    }

    private func selectYear(_ year: Int?) {
        selectedYear = year
        select(filter)
    }

    private func select(_ next: StreamFilter) {
        guard !next.requiresPro || membership.hasPro else { onUpgrade(); return }
        UISelectionFeedbackGenerator().selectionChanged()
        filter = next
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            focus = 0
            dragOffset = 0
            dragAxis = 0
            draggedID = nil
            gestureCenterID = nil
            videoFocus = 0
            playingID = nil
            pagingVideos = false
            focusedID = nil
        }
        if next == .videos && !reviewing {
            randomizeVideoEntry()
        } else {
            reloadSession()
        }
        focusedID = session.first?.localIdentifier
        if reviewing, let first = session.first, first.mediaType == .video {
            enterVideo(first)
        }
    }

    private var cream: Color { Color(red: 0.96, green: 0.93, blue: 0.86) }
    private var gold: Color { Color(red: 0.79, green: 0.60, blue: 0.24) }

    private var guideSteps: [(String, String)] {
        [
            (AppLocalization.text("guide_swipe_title", comment: ""), AppLocalization.text("guide_swipe_body", comment: ""))
        ]
    }

    private var guideOverlay: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 22) {
                Spacer()
                VStack(alignment: .leading, spacing: 10) {
                    Text(guideSteps[guideStep].0)
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(cream)
                    Text(guideSteps[guideStep].1)
                        .font(.body)
                        .foregroundStyle(cream.opacity(0.6))
                        .lineSpacing(6)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    ForEach(guideSteps.indices, id: \.self) { step in
                        Capsule()
                            .fill(step == guideStep ? gold : cream.opacity(0.2))
                            .frame(width: step == guideStep ? 18 : 6, height: 6)
                    }
                    Spacer()
                    Button(AppLocalization.text("guide_ok", comment: "")) {
                        UISelectionFeedbackGenerator().selectionChanged()
                        swipeHintSeen = true
                        withAnimation(settle) { showGuide = false }
                    }
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .background(gold, in: Capsule())
                    .foregroundStyle(TidyStyle.background)
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 36)
            .background(alignment: .bottom) {
                LinearGradient(colors: [.clear, TidyStyle.background.opacity(0.95)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
        }
        .transition(.opacity)
    }

    private var photoDrag: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if dragAxis == 0 {
                    dragAxis = abs(dx) >= abs(dy) ? 1 : 2
                    alignGestureCenter()
                    focusAtStart = focus
                    if dragAxis == 2 {
                        draggedID = gestureCenterID
                    }
                    warmWindow(around: visualIndex)
                }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if dragAxis == 1 {
                        let maxFocus = CGFloat(max(queue.count - 1, 0))
                        var next = focusAtStart - dx / pageGap
                        if next < 0 {
                            next *= 0.28
                        } else if next > maxFocus {
                            next = maxFocus + (next - maxFocus) * 0.28
                        }
                        focus = next
                        dragOffset = 0
                    } else {
                        let blockedDown = dy > 0 && store.state.pendingOrder.isEmpty
                        dragOffset = blockedDown ? dy * 0.22 : dy
                    }
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                let predictedX = value.predictedEndTranslation.width
                let predictedY = value.predictedEndTranslation.height
                let axis = dragAxis
                dragAxis = 0
                if axis == 1 {
                    settleHorizontal(dx: dx, predictedX: predictedX)
                } else if dy < -56 || predictedY < -180 {
                    dropCentered()
                } else if (dy > 72 || predictedY > 200) && !store.state.pendingOrder.isEmpty {
                    withAnimation(settle) { dragOffset = 0 }
                    draggedID = nil
                    jumpUndo()
                } else {
                    withAnimation(settle) { dragOffset = 0 }
                    draggedID = nil
                }
            }
    }

    private func videoDrag(pageHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if dragAxis == 0 {
                    dragAxis = abs(dx) >= abs(dy) ? 1 : 2
                    videoFocusAtStart = videoFocus
                }
                guard dragAxis == 2 else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    let maxV = CGFloat(max(videoQueue.count - 1, 0))
                    var next = videoFocusAtStart - dy / pageHeight
                    if next < 0 {
                        next *= 0.28
                    } else if next > maxV {
                        next = maxV + (next - maxV) * 0.28
                    }
                    videoFocus = next
                    if videoQueue.indices.contains(Int(videoFocus.rounded())) {
                        let shown = videoQueue[min(max(Int(videoFocus.rounded()), 0), videoQueue.count - 1)]
                        focusedID = shown.localIdentifier
                        if let main = sessionPositions[shown.localIdentifier] {
                            focus = CGFloat(main)
                        }
                    }
                }
            }
            .onEnded { value in
                let axis = dragAxis
                dragAxis = 0
                if axis != 2 {
                    springVideo(to: min(max(Int(videoFocusAtStart.rounded()), 0), max(videoQueue.count - 1, 0)), velocityY: 0, pageHeight: pageHeight)
                    return
                }
                settleVideo(dy: value.translation.height, predictedY: value.predictedEndTranslation.height, pageHeight: pageHeight)
            }
    }

    private func settleHorizontal(dx: CGFloat, predictedX: CGFloat) {
        guard !queue.isEmpty else { return }
        let centerID = gestureCenterID ?? queue[visualIndex].localIdentifier
        guard let start = sessionPositions[centerID] else { return }
        let goNext = dx < -48 || predictedX < -160
        let goPrev = dx > 48 || predictedX > 160
        var dest = start
        if goNext, start + 1 < queue.count, queue[start + 1].localIdentifier != centerID {
            dest = start + 1
        } else if goPrev, start > 0, queue[start - 1].localIdentifier != centerID {
            dest = start - 1
        }
        if dest != start, queue[dest].localIdentifier == centerID {
            dest = start
        }
        if dest != start {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        if dest != start || goNext { recordRoundSwipe(centerID) }
        draggedID = nil
        gestureCenterID = nil
        let asset = queue[dest]
        focusedID = asset.localIdentifier
        store.setCursor(asset.localIdentifier)
        warmWindow(around: dest)
        if asset.mediaType == .video {
            enterVideo(asset)
            return
        }
        pagingVideos = false
        playingID = nil
        let distance = CGFloat(dest) - focus
        let pxPerSec = (predictedX - dx) / 0.2
        let focusVelocity = -pxPerSec / pageGap
        let relative: Double
        if abs(distance) < 0.01 {
            relative = 0
        } else {
            relative = min(max(Double(focusVelocity / distance), 0), 5)
        }
        withAnimation(glide(relativeVelocity: relative)) {
            focus = CGFloat(dest)
            dragOffset = 0
        }
    }

    private func glide(relativeVelocity: Double) -> Animation {
        .interpolatingSpring(mass: 0.9, stiffness: 210, damping: 28, initialVelocity: relativeVelocity)
    }

    private func restoreCursor() {
        guard let cursor = store.state.cursor, let found = queue.firstIndex(where: { $0.localIdentifier == cursor }) else { return }
        focus = CGFloat(found)
        focusedID = cursor
    }

    private func alignGestureCenter() {
        guard queue.indices.contains(visualIndex) else { return }
        gestureCenterID = queue[visualIndex].localIdentifier
        focusedID = gestureCenterID
    }

    private func adoptFocus() {
        if let focusedID, sessionPositions[focusedID] != nil {
            return
        }
        guard queue.indices.contains(visualIndex) else {
            focusedID = nil
            pagingVideos = false
            playingID = nil
            return
        }
        focusedID = queue[visualIndex].localIdentifier
    }

    private func dropCentered() {
        guard queue.indices.contains(visualIndex) else { return }
        let index = visualIndex
        let id = gestureCenterID ?? queue[index].localIdentifier
        guard membership.canReview(id) else { onUpgrade(); return }
        guard let dropping = queue.firstIndex(where: { $0.localIdentifier == id }) else { return }
        recordRoundSwipe(id)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        draggedID = id
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            dragOffset = -720
            store.mark(id: id, .pendingDelete)
            reloadSession()
            let landed = queue.isEmpty ? 0 : min(dropping, queue.count - 1)
            if queue.indices.contains(landed) {
                focus = CGFloat(landed)
                focusedID = queue[landed].localIdentifier
            } else {
                focus = 0
                focusedID = nil
            }
            dragOffset = 0
            draggedID = nil
        }
        gestureCenterID = nil
        guard let focusedID, let asset = queue.first(where: { $0.localIdentifier == focusedID }) else {
            pagingVideos = false
            playingID = nil
            return
        }
        store.setCursor(focusedID)
        if asset.mediaType == .video {
            enterVideo(asset)
        } else {
            pagingVideos = false
            playingID = nil
        }
    }

    private func reshuffle() {
        store.reshuffle(assets)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            focus = 0
            dragOffset = 0
            draggedID = nil
            gestureCenterID = nil
            videoFocus = 0
            playingID = nil
            pagingVideos = false
            focusedID = nil
        }
        reloadSession()
        focusedID = session.first?.localIdentifier
        if reviewing, let first = session.first, first.mediaType == .video {
            enterVideo(first)
        }
    }

    private func jumpUndo() {
        guard let id = store.undo() else { return }
        membership.recordUndo(id)
        let shownID = focusedID
        reloadSession()
        if let shownID, let shown = queue.firstIndex(where: { $0.localIdentifier == shownID }) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { focus = CGFloat(shown) }
        }
        guard let found = queue.firstIndex(where: { $0.localIdentifier == id }) else { return }
        let asset = queue[found]
        focusedID = id
        store.setCursor(id)
        dragOffset = 0
        draggedID = nil
        if asset.mediaType == .video {
            enterVideo(asset)
        } else {
            pagingVideos = false
            playingID = nil
            withAnimation(settle) { focus = CGFloat(found) }
        }
    }

    private func enterVideo(_ asset: PHAsset) {
        guard let vIndex = videoQueue.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            pagingVideos = true
            videoFocus = CGFloat(vIndex)
            playingID = asset.localIdentifier
            focusedID = asset.localIdentifier
            if let main = queue.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) {
                focus = CGFloat(main)
            }
        }
        store.setCursor(asset.localIdentifier)
    }

    private func showPhoto(_ asset: PHAsset) {
        guard let index = queue.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            pagingVideos = false
            playingID = nil
            focus = CGFloat(index)
            focusedID = asset.localIdentifier
            dragOffset = 0
            draggedID = nil
        }
        store.setCursor(asset.localIdentifier)
    }

    private func adjacentPhoto(after asset: PHAsset) -> PHAsset? {
        guard let idx = queue.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) else { return nil }
        let next = idx + 1
        guard queue.indices.contains(next), queue[next].mediaType != .video else { return nil }
        return queue[next]
    }

    private func adjacentPhoto(before asset: PHAsset) -> PHAsset? {
        guard let idx = queue.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }), idx > 0 else { return nil }
        let prev = queue[idx - 1]
        guard prev.mediaType != .video else { return nil }
        return prev
    }

    private func settleVideo(dy: CGFloat, predictedY: CGFloat, pageHeight: CGFloat) {
        guard !videoQueue.isEmpty else { return }
        let maxV = videoQueue.count - 1
        let start = min(max(Int(videoFocusAtStart.rounded()), 0), maxV)
        let goNext = dy < -48 || predictedY < -160
        let goPrev = dy > 48 || predictedY > 160
        let current = videoQueue[start]
        if goNext {
            recordRoundSwipe(current.localIdentifier)
            if start < maxV, videoQueue[start + 1].localIdentifier != current.localIdentifier {
                springVideo(to: start + 1, velocityY: predictedY - dy, pageHeight: pageHeight)
                return
            }
            if start == maxV, let photo = adjacentPhoto(after: current) {
                showPhoto(photo)
                return
            }
            springVideo(to: start, velocityY: predictedY - dy, pageHeight: pageHeight)
            return
        }
        if goPrev {
            if start > 0, videoQueue[start - 1].localIdentifier != current.localIdentifier {
                recordRoundSwipe(current.localIdentifier)
                springVideo(to: start - 1, velocityY: predictedY - dy, pageHeight: pageHeight)
                return
            }
            if start == 0, let photo = adjacentPhoto(before: current) {
                recordRoundSwipe(current.localIdentifier)
                showPhoto(photo)
                return
            }
            springVideo(to: start, velocityY: predictedY - dy, pageHeight: pageHeight)
            return
        }
        let nearest = min(max(Int(videoFocus.rounded()), 0), maxV)
        if videoQueue[nearest].localIdentifier == current.localIdentifier {
            springVideo(to: start, velocityY: predictedY - dy, pageHeight: pageHeight)
        } else {
            recordRoundSwipe(current.localIdentifier)
            springVideo(to: nearest, velocityY: predictedY - dy, pageHeight: pageHeight)
        }
    }

    private func springVideo(to index: Int, velocityY: CGFloat, pageHeight: CGFloat) {
        guard videoQueue.indices.contains(index) else { return }
        let asset = videoQueue[index]
        playingID = asset.localIdentifier
        focusedID = asset.localIdentifier
        if let main = queue.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { focus = CGFloat(main) }
        }
        store.setCursor(asset.localIdentifier)
        warmWindow(around: queue.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) ?? 0)
        let distance = CGFloat(index) - videoFocus
        let pxPerSec = velocityY / 0.2
        let focusVelocity = -pxPerSec / pageHeight
        let relative: Double
        if abs(distance) < 0.01 {
            relative = 0
        } else {
            relative = min(max(Double(focusVelocity / distance), 0), 5)
        }
        if index != min(max(Int(videoFocusAtStart.rounded()), 0), videoQueue.count - 1) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        withAnimation(glide(relativeVelocity: relative)) {
            videoFocus = CGFloat(index)
        }
    }

    private func toggleFavorite() {
        guard let asset = centeredAsset else { return }
        guard membership.canReview(asset.localIdentifier) else { onUpgrade(); return }
        let id = asset.localIdentifier
        let next = !(favoriteOverrides[id] ?? asset.isFavorite)
        favoriteOverrides[id] = next
        UISelectionFeedbackGenerator().selectionChanged()
        Task {
            do {
                try await PhotoLibrary.setFavorite(localIdentifier: id, favorite: next)
            } catch {
                await MainActor.run {
                    if favoriteOverrides[id] == next {
                        favoriteOverrides[id] = !next
                    }
                }
            }
        }
    }

    private func shareCurrent() {
        guard !shareBusy, let asset = centeredAsset else { return }
        guard membership.canReview(asset.localIdentifier) else { onUpgrade(); return }
        let id = asset.localIdentifier
        shareBusy = true
        Task {
            let file = await shareFile(for: asset)
            await MainActor.run {
                shareBusy = false
                guard centeredAsset?.localIdentifier == id, let file else { return }
                presentShare(file)
            }
        }
    }

    private func shareFile(for asset: PHAsset) async -> URL? {
        if asset.mediaType == .video {
            return try? await PhotoLibrary.exportCurrentResources(for: asset).first?.url
        }
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.version = .current
            var resumed = false
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, orientation, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if degraded || resumed { return }
                resumed = true
                guard let data, let jpeg = SharePhotoJPEG.encode(data, orientation: orientation) else {
                    continuation.resume(returning: nil)
                    return
                }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("photo-\(UUID().uuidString).jpg")
                do {
                    try jpeg.write(to: url)
                    continuation.resume(returning: url)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func presentShare(_ file: URL) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene.windows.first?.rootViewController else {
            return
        }
        let controller = UIActivityViewController(activityItems: [PhotoShareItem(file: file)], applicationActivities: nil)
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        top.present(controller, animated: true)
    }

    private func dropCurrentVideo() {
        guard let asset = centeredAsset else { return }
        guard membership.canReview(asset.localIdentifier) else { onUpgrade(); return }
        let id = asset.localIdentifier
        let nextID = VideoDeletionNavigation.nextID(deleting: id, in: videoQueue.map(\.localIdentifier))
        recordRoundSwipe(id)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        store.mark(id: id, .pendingDelete)
        reloadSession()
        if let nextID, let upcoming = videoQueue.first(where: { $0.localIdentifier == nextID }) {
            enterVideo(upcoming)
        } else if let first = session.first, first.mediaType == .video {
            enterVideo(first)
        } else if let first = session.first {
            pagingVideos = false
            playingID = nil
            showPhoto(first)
        } else {
            pagingVideos = false
            playingID = nil
        }
    }

}

struct SoftPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

private struct PhotoColorBackdrop: View {
    let asset: PHAsset?
    @State private var palette = [Color(red: 0.086, green: 0.094, blue: 0.11)]
    @State private var displayedKey = ""
    @State private var activeKey: String?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        ZStack {
            LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing)
                .id(displayedKey)
                .transition(.opacity)
        }
            .overlay(Color.black.opacity(0.48))
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.35), value: displayedKey)
            .onAppear { load(asset) }
            .onChange(of: asset) { updatedAsset in load(updatedAsset) }
            .onDisappear {
                activeKey = nil
                if let requestID { PhotoThumbCache.manager.cancelImageRequest(requestID) }
            }
    }

    private func load(_ asset: PHAsset?) {
        if let requestID { PhotoThumbCache.manager.cancelImageRequest(requestID) }
        requestID = nil
        activeKey = nil
        guard let asset else { return }
        let key = asset.localIdentifier + "|" + String(asset.modificationDate?.timeIntervalSince1970 ?? 0)
        activeKey = key
        if let cached = PhotoPalette.colors.object(forKey: key as NSString) as? [UIColor] {
            palette = cached.map { Color(uiColor: $0) }
            displayedKey = key
            return
        }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.version = .current
        requestID = PhotoThumbCache.manager.requestImage(
            for: asset, targetSize: CGSize(width: 64, height: 64),
            contentMode: .aspectFit, options: options
        ) { image, info in
            guard let image, (info?[PHImageResultIsDegradedKey] as? Bool) != true else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                guard let colors = PhotoPalette.dominantColors(of: image) else { return }
                PhotoPalette.colors.setObject(colors as NSArray, forKey: key as NSString)
                DispatchQueue.main.async {
                    guard activeKey == key else { return }
                    palette = colors.map { Color(uiColor: $0) }
                    displayedKey = key
                }
            }
        }
    }
}

private enum PhotoPalette {
    static let colors: NSCache<NSString, NSArray> = {
        let cache = NSCache<NSString, NSArray>()
        cache.countLimit = 256
        return cache
    }()

    static func dominantColors(of image: UIImage) -> [UIColor]? {
        guard let cgImage = image.cgImage else { return nil }
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        return pixels.withUnsafeMutableBytes { bytes -> [UIColor]? in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
                data: bytes.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return nil }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            let data = bytes.bindMemory(to: UInt8.self)
            var buckets: [Int: (count: Int, red: Int, green: Int, blue: Int)] = [:]
            for offset in stride(from: 0, to: data.count, by: 4) where data[offset + 3] > 240 {
                let red = Int(data[offset]), green = Int(data[offset + 1]), blue = Int(data[offset + 2])
                let key = ((red >> 4) << 8) | ((green >> 4) << 4) | (blue >> 4)
                let previous = buckets[key] ?? (0, 0, 0, 0)
                buckets[key] = (previous.count + 1, previous.red + red, previous.green + green, previous.blue + blue)
            }
            let ranked = buckets.sorted {
                $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count > $1.value.count
            }
            var selected: [(red: CGFloat, green: CGFloat, blue: CGFloat)] = []
            for entry in ranked {
                let value = entry.value
                let denominator = CGFloat(value.count * 255)
                let candidate = (red: CGFloat(value.red) / denominator,
                                 green: CGFloat(value.green) / denominator,
                                 blue: CGFloat(value.blue) / denominator)
                let distinct = selected.allSatisfy { previous in
                    let r = candidate.red - previous.red
                    let g = candidate.green - previous.green
                    let b = candidate.blue - previous.blue
                    return r * r + g * g + b * b >= 0.08
                }
                if distinct { selected.append(candidate) }
                if selected.count == 3 { break }
            }
            guard !selected.isEmpty else { return nil }
            return selected.map { UIColor(red: $0.red, green: $0.green, blue: $0.blue, alpha: 1) }
        }
    }
}

enum ReviewLayout {
    static func cardSize(in viewport: CGSize) -> CGSize {
        let height = max(1, min(viewport.height * 0.56, viewport.height - 120, 520))
        return CGSize(width: max(1, min(viewport.width - 64, height * 0.82)), height: height)
    }

    static func previewScale(in viewport: CGSize) -> CGFloat {
        max(0.001, min(1, viewport.width / 460, viewport.height / 460))
    }

    static func pixelSize(_ viewport: CGSize, scale: CGFloat) -> CGSize {
        CGSize(width: max(1, ceil(viewport.width * scale)),
               height: max(1, ceil(viewport.height * scale)))
    }
}

struct MediaViewportReader: View {
    @Environment(\.displayScale) private var displayScale
    var update: (CGSize) -> Void

    var body: some View {
        GeometryReader { geometry in
            Color.clear
                .onAppear { update(ReviewLayout.pixelSize(geometry.size, scale: displayScale)) }
                .onChange(of: geometry.size) { size in
                    update(ReviewLayout.pixelSize(size, scale: displayScale))
                }
                .onChange(of: displayScale) { scale in
                    update(ReviewLayout.pixelSize(geometry.size, scale: scale))
                }
        }.allowsHitTesting(false)
    }
}

enum PhotoThumbCache {
    static let manager: PHCachingImageManager = {
        let manager = PHCachingImageManager()
        manager.allowsCachingHighQualityImages = true
        return manager
    }()
    static func options() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.version = .current
        return options
    }
    private static var warmedIDs: [String] = []
    private static var warmedAssets: [String: PHAsset] = [:]
    private static var warmedTarget = CGSize.zero

    static func warm(_ assets: [PHAsset], target: CGSize) {
        let nextIDs = assets.map(\.localIdentifier)
        if nextIDs == warmedIDs && target == warmedTarget { return }
        if target != warmedTarget {
            manager.stopCachingImages(for: Array(warmedAssets.values), targetSize: warmedTarget,
                                      contentMode: .aspectFill, options: options())
            warmedIDs = []
            warmedAssets = [:]
        }
        let nextSet = Set(nextIDs)
        let drop = warmedIDs.compactMap { id -> PHAsset? in
            nextSet.contains(id) ? nil : warmedAssets[id]
        }
        if !drop.isEmpty {
            manager.stopCachingImages(for: drop, targetSize: warmedTarget, contentMode: .aspectFill, options: options())
        }
        let oldSet = Set(warmedIDs)
        let add = assets.filter { !oldSet.contains($0.localIdentifier) }
        if !add.isEmpty {
            manager.startCachingImages(for: add, targetSize: target, contentMode: .aspectFill, options: options())
        }
        warmedIDs = nextIDs
        warmedTarget = target
        warmedAssets = Dictionary(assets.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

struct AssetPage: View {
    let asset: PHAsset
    var playsVideo = false
    @State private var player: AVPlayer?
    @State private var image: UIImage?
    @State private var cloudProgress: Double?
    @State private var requestID: PHImageRequestID?
    @State private var stillRequestID: PHImageRequestID?
    @State private var stillGeneration = UUID()

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            }
            if asset.mediaType == .video, let player {
                VideoPlayer(player: player).onAppear { player.play() }.onTapGesture { toggle(player) }
            }
            if image == nil && player == nil {
                VStack(spacing: 12) {
                    if let cloudProgress {
                        ProgressView(value: cloudProgress)
                            .frame(width: 120)
                        Text(AppLocalization.text("icloud_downloading", comment: ""))
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.75))
                    } else {
                        ProgressView().tint(.white)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { MediaViewportReader { loadStill(target: $0) } }
        .onAppear {
            if playsVideo { loadVideo() }
        }
        .onChange(of: playsVideo) { play in
            if play { loadVideo() } else { stopVideo() }
        }
        .onDisappear {
            stillGeneration = UUID()
            if let stillRequestID { PhotoThumbCache.manager.cancelImageRequest(stillRequestID) }
            stopVideo()
            if let requestID {
                PhotoThumbCache.manager.cancelImageRequest(requestID)
            }
        }
    }

    private func loadStill(target: CGSize) {
        if let stillRequestID { PhotoThumbCache.manager.cancelImageRequest(stillRequestID) }
        let generation = UUID()
        stillGeneration = generation
        let options = PhotoThumbCache.options()
        options.progressHandler = { progress, _, _, _ in
            DispatchQueue.main.async {
                guard stillGeneration == generation else { return }
                cloudProgress = progress
            }
        }
        stillRequestID = PhotoThumbCache.manager.requestImage(
            for: asset,
            targetSize: target,
            contentMode: .aspectFill,
            options: options
        ) { img, info in
            DispatchQueue.main.async {
                guard stillGeneration == generation else { return }
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                if let img {
                    image = img
                    if !degraded { cloudProgress = nil }
                } else if inCloud {
                    cloudProgress = cloudProgress ?? 0
                }
            }
        }
    }

    private func loadVideo() {
        guard asset.mediaType == .video, player == nil else { return }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.progressHandler = { progress, _, _, _ in
            DispatchQueue.main.async { cloudProgress = progress }
        }
        requestID = PhotoThumbCache.manager.requestPlayerItem(forVideo: asset, options: options) { item, info in
            DispatchQueue.main.async {
                let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                if let item {
                    playVideoSound()
                    let next = AVPlayer(playerItem: item)
                    next.isMuted = false
                    next.volume = 1
                    player = next
                    cloudProgress = nil
                } else if inCloud {
                    cloudProgress = cloudProgress ?? 0
                }
            }
        }
    }

    private func stopVideo() {
        player?.pause()
        player = nil
    }

    private func toggle(_ player: AVPlayer) {
        if player.timeControlStatus == .playing { player.pause() } else { player.play() }
    }
}

struct VideoStage: View {
    let asset: PHAsset
    var plays: Bool
    @State private var isActive = false
    @State private var player: AVPlayer?
    @State private var image: UIImage?
    @State private var cloudProgress: Double?
    @State private var requestID: PHImageRequestID?
    @State private var stillRequestID: PHImageRequestID?
    @State private var stillGeneration = UUID()

    private var portrait: Bool {
        asset.pixelWidth > 0 && asset.pixelHeight > asset.pixelWidth
    }

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: portrait ? .fill : .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
            if let player {
                PlayerLayer(player: player, gravity: portrait ? .resizeAspectFill : .resizeAspect)
            }
            if image == nil && player == nil {
                if let cloudProgress {
                    ProgressView(value: cloudProgress)
                        .frame(width: 120)
                        .tint(.white)
                } else {
                    ProgressView().tint(.white)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .clipped()
        .background { MediaViewportReader { loadStill(target: $0) } }
        .onAppear {
            isActive = plays
            if isActive { loadPlayer() }
        }
        .onChange(of: plays) { play in
            isActive = play
            if play {
                if let player {
                    if let item = player.currentItem, item.duration.isNumeric {
                        let end = item.duration - CMTime(seconds: 0.05, preferredTimescale: 600)
                        if CMTimeCompare(player.currentTime(), end) >= 0 {
                            player.seek(to: .zero)
                        }
                    }
                    player.play()
                } else {
                    loadPlayer()
                }
            } else {
                player?.pause()
            }
        }
        .onDisappear {
            stillGeneration = UUID()
            if let stillRequestID { PhotoThumbCache.manager.cancelImageRequest(stillRequestID) }
            isActive = false
            player?.pause()
            player = nil
            if let requestID {
                PhotoThumbCache.manager.cancelImageRequest(requestID)
            }
        }
    }

    private func loadStill(target: CGSize) {
        if let stillRequestID { PhotoThumbCache.manager.cancelImageRequest(stillRequestID) }
        let generation = UUID()
        stillGeneration = generation
        let options = PhotoThumbCache.options()
        stillRequestID = PhotoThumbCache.manager.requestImage(
            for: asset,
            targetSize: target,
            contentMode: portrait ? .aspectFill : .aspectFit,
            options: options
        ) { img, info in
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            guard let img else { return }
            DispatchQueue.main.async {
                guard stillGeneration == generation else { return }
                if degraded, image != nil { return }
                image = img
            }
        }
    }

    private func loadPlayer() {
        guard player == nil else {
            player?.play()
            return
        }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.progressHandler = { progress, _, _, _ in
            DispatchQueue.main.async { cloudProgress = progress }
        }
        requestID = PhotoThumbCache.manager.requestPlayerItem(forVideo: asset, options: options) { item, info in
            DispatchQueue.main.async {
                guard isActive else { return }
                let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                if let item {
                    playVideoSound()
                    let next = AVPlayer(playerItem: item)
                    next.isMuted = false
                    next.volume = 1
                    next.actionAtItemEnd = .pause
                    player = next
                    next.play()
                    cloudProgress = nil
                } else if inCloud {
                    cloudProgress = cloudProgress ?? 0
                }
            }
        }
    }
}

func playVideoSound() {
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .moviePlayback)
    try? session.setActive(true)
}

enum SharePhotoJPEG {
    private static let context = CIContext()

    static func encode(_ data: Data, orientation: CGImagePropertyOrientation) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let pixels = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let upright = CIImage(cgImage: pixels).oriented(orientation)
        return context.jpegRepresentation(of: upright, colorSpace: colorSpace,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92])
    }
}

final class PhotoShareItem: NSObject, UIActivityItemSource {
    let file: URL
    private let image: UIImage?
    init(file: URL) {
        self.file = file
        image = UIImage(contentsOfFile: file.path)
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        if let image { return image }
        return file
    }

    func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        if let image { return image }
        return file
    }

    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = ""
        if let image {
            metadata.imageProvider = NSItemProvider(object: image)
            metadata.iconProvider = NSItemProvider(object: image)
        } else {
            let generator = AVAssetImageGenerator(asset: AVAsset(url: file))
            generator.appliesPreferredTrackTransform = true
            if let cg = try? generator.copyCGImage(at: .zero, actualTime: nil) {
                let image = UIImage(cgImage: cg)
                metadata.imageProvider = NSItemProvider(object: image)
                metadata.iconProvider = NSItemProvider(object: image)
            }
        }
        return metadata
    }
}

struct PlayerLayer: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity

    func makeUIView(context: Context) -> PlayerHost {
        let view = PlayerHost()
        view.backgroundColor = .clear
        view.clipsToBounds = true
        view.playerLayer.player = player
        view.playerLayer.videoGravity = gravity
        return view
    }

    func updateUIView(_ uiView: PlayerHost, context: Context) {
        uiView.playerLayer.player = player
        uiView.playerLayer.videoGravity = gravity
    }
}

final class PlayerHost: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct DeletionBatchMenu: View {
    @Binding var size: Int

    private func title(for value: Int) -> String {
        value == 0 ? AppLocalization.text("delete_batch_off", comment: "")
            : String(format: AppLocalization.text("delete_batch_count", comment: ""), value)
    }

    var body: some View {
        Menu {
            Picker(AppLocalization.text("delete_batch_title", comment: ""), selection: $size) {
                ForEach([5, 10, 15, 30, 50, 0], id: \.self) { option in
                    Text(title(for: option)).tag(option)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(size == 0 ? AppLocalization.text("delete_batch_manual", comment: "")
                    : String(format: AppLocalization.text("delete_batch_per_group", comment: ""), size))
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .accessibilityHidden(true)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(TidyStyle.cream)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(TidyStyle.surface, in: Capsule())
            .overlay { Capsule().strokeBorder(TidyStyle.gold.opacity(0.35)) }
        }
        .accessibilityIdentifier("deletion-batch-size")
        .accessibilityValue(title(for: size))
    }
}

struct PendingDeletionButton: View {
    let count: Int
    var action: () -> Void

    @ViewBuilder var body: some View {
        if count > 0 {
            Button(action: action) {
                Label(AppLocalization.text("pending_tray", comment: "") + " · " + String(count), systemImage: "trash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(TidyStyle.background)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(TidyStyle.gold, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("pending-deletion")
            .accessibilityValue(String(count))
        }
    }
}

struct PendingTray: View {
    let assets: [PHAsset]
    let batchSize: Int
    var onConfirm: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss

    private let columns = [GridItem(.adaptive(minimum: 96, maximum: 180), spacing: 8)]
    private var batch: ArraySlice<PHAsset> { DeletionBatchPolicy.nextBatch(from: assets, size: batchSize) }
    private var remaining: Int { assets.count - batch.count }

    var body: some View {
        ZStack {
            TidyStyle.background.ignoresSafeArea()
            VStack(spacing: 0) {
                ZStack(alignment: .leading) {
                    Text(AppLocalization.text("pending_tray", comment: "") + " · " + String(assets.count))
                        .foregroundStyle(TidyStyle.cream)
                        .frame(maxWidth: .infinity)
                    Button(AppLocalization.text("delete_review_cancel", comment: "")) { dismiss() }
                        .foregroundStyle(TidyStyle.cream.opacity(0.6))
                        .accessibilityIdentifier("pending-tray-cancel")
                }
                .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                .padding(.horizontal, 26).padding(.vertical, 18)
                ScrollView {
                    if batch.isEmpty {
                        VStack(spacing: 20) {
                            Image(systemName: "tray").font(.system(size: 48, weight: .ultraLight)).foregroundStyle(TidyStyle.gold)
                            Text(AppLocalization.text("empty_none", comment: "")).font(.subheadline).foregroundStyle(TidyStyle.cream.opacity(0.5))
                        }.frame(maxWidth: .infinity).padding(.top, 80)
                    } else {
                        LazyVGrid(columns: columns, spacing: 8) {
                            ForEach(batch, id: \.localIdentifier) { asset in
                                AssetPage(asset: asset)
                                    .aspectRatio(0.75, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(TidyStyle.gold.opacity(0.12)))
                            }
                        }
                        .padding(.horizontal, 26).padding(.bottom, 26)
                    }
                }
                if !batch.isEmpty {
                    VStack(spacing: 8) {
                        if remaining > 0 {
                            Text(String(format: AppLocalization.text("delete_batch_remaining", comment: ""), remaining))
                                .font(.subheadline)
                                .foregroundStyle(TidyStyle.cream.opacity(0.75))
                        }
                        Button(String(format: AppLocalization.text("delete_pending_count", comment: ""), batch.count), role: .destructive) {
                            onConfirm(batch.map(\.localIdentifier))
                        }
                        .buttonStyle(TidyPrimaryButton())
                        .accessibilityIdentifier("confirm-reviewed-deletion")
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct StatsSheet: View {
    @ObservedObject var stats: StatsStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            TidyStyle.background.ignoresSafeArea()
            ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                TidySheetHeader(title: AppLocalization.text("stats_title", comment: ""), close: { dismiss() })
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: "leaf").font(.system(size: 28, weight: .light)).foregroundStyle(TidyStyle.gold)
                    Text(AppLocalization.text("stats_deleted_bytes", comment: ""))
                        .font(.subheadline).foregroundStyle(TidyStyle.cream.opacity(0.6))
                    Text(ByteCountFormatter.string(fromByteCount: stats.stats.deletedBytes, countStyle: .file))
                        .font(.system(size: 52, weight: .light, design: .rounded))
                        .minimumScaleFactor(0.5).lineLimit(1)
                        .foregroundStyle(TidyStyle.gold)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(26)
                .background(TidyStyle.gold.opacity(0.07), in: RoundedRectangle(cornerRadius: 26))
                .overlay(RoundedRectangle(cornerRadius: 26).strokeBorder(TidyStyle.gold.opacity(0.18)))
                HStack(spacing: 14) {
                    statLine(AppLocalization.text("stats_photos", comment: ""), "\(stats.stats.deletedPhotos)")
                    statLine(AppLocalization.text("stats_videos", comment: ""), "\(stats.stats.deletedVideos)")
                }
                Text(String(format: AppLocalization.text("stats_deleted_bytes_note", comment: ""), stats.stats.byteTrackingStartedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(AppLocalization.locale))))
                    .font(.caption)
                    .foregroundStyle(TidyStyle.cream.opacity(0.4))
                    .lineSpacing(5)
            }.padding(26)
            .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(TidyStyle.cream)
        .tint(TidyStyle.gold)
        .preferredColorScheme(.dark)
    }

    private func statLine(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(TidyStyle.cream.opacity(0.5))
            Text(value)
                .font(.system(size: 30, weight: .light, design: .rounded))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(TidyStyle.surface, in: RoundedRectangle(cornerRadius: 22))
    }
}

struct MomentLabel: View {
    let asset: PHAsset
    @State private var place = ""
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 8) {
                Text(clockText).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                BackedUpBadge(asset: asset)
            }
            Text(place.isEmpty ? AppLocalization.text("place_unknown", comment: "") : place)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.78))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.black.opacity(0.45), in: Capsule())
        .task(id: asset.localIdentifier + locale.identifier) { await resolvePlace() }
    }

    private var clockText: String {
        guard let date = asset.creationDate else { return AppLocalization.text("time_unknown", comment: "") }
        let day = date.formatted(.dateTime.year().month().day().locale(locale))
        let relative = RelativeDateTimeFormatter()
        relative.locale = locale
        relative.unitsStyle = .full
        return "\(day) · \(relative.localizedString(for: date, relativeTo: Date()))"
    }

    private func resolvePlace() async {
        guard let location = asset.location else { return }
        let marks = (try? await CLGeocoder().reverseGeocodeLocation(location, preferredLocale: locale)) ?? []
        let mark = marks.first
        let text = [mark?.subLocality, mark?.locality].compactMap { $0 }.joined(separator: locale.languageCode == "zh" ? "" : " · ")
        await MainActor.run { place = text }
    }
}
