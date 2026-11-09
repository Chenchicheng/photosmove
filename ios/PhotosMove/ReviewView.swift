import AVFoundation
import AVKit
import CoreLocation
import Photos
import SwiftUI
import UIKit

enum StreamFilter: String, CaseIterable, Identifiable {
    case all, photos, videos, screenshots, selfies, live, motion, longPhoto, recent
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return NSLocalizedString("filter_all", comment: "")
        case .photos: return NSLocalizedString("filter_photos", comment: "")
        case .videos: return NSLocalizedString("filter_videos", comment: "")
        case .screenshots: return NSLocalizedString("filter_screenshots", comment: "")
        case .selfies: return NSLocalizedString("filter_selfies", comment: "")
        case .live: return NSLocalizedString("filter_live", comment: "")
        case .motion: return NSLocalizedString("filter_motion", comment: "")
        case .longPhoto: return NSLocalizedString("filter_long", comment: "")
        case .recent: return NSLocalizedString("filter_recent", comment: "")
        }
    }
    var symbol: String {
        switch self {
        case .all: return "square.grid.2x2"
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
        case .all:
            return true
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
}

final class ReviewStore: ObservableObject {
    @Published var state = ReviewState()
    private let url: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("review.json")
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(ReviewState.self, from: data) {
            state = decoded
        }
    }

    func mark(id: String, _ mark: ReviewMark) {
        state.marks[id] = mark
        state.pendingOrder.removeAll { $0 == id }
        if mark == .pendingDelete {
            state.pendingOrder.append(id)
        }
        save()
    }

    func undo() -> String? {
        guard let id = state.pendingOrder.popLast() else { return nil }
        state.marks[id] = .unseen
        state.cursor = id
        save()
        return id
    }

    func remove(_ id: String) {
        state.marks[id] = nil
        state.pendingOrder.removeAll { $0 == id }
        save()
    }

    func setCursor(_ id: String?) {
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
    }

    func reshuffle(_ assets: [PHAsset]) {
        state.order = assets.map(\.localIdentifier).shuffled()
        state.cursor = state.order.first
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: url)
        }
    }
}

struct ReviewView: View {
    let assets: [PHAsset]
    var statusText: String
    @ObservedObject var store: ReviewStore
    @ObservedObject var stats: StatsStore
    var onConfirm: ([String]) -> Void
    var onPair: () -> Void
    @State private var index = 0
    @State private var showConfirm = false
    @State private var showStats = false
    @State private var dragOffset: CGFloat = 0
    @State private var cardX: CGFloat = 0
    @State private var cardTilt: Double = 0
    @State private var filter: StreamFilter = .photos
    @State private var selfieIDs: Set<String> = []
    @State private var motionIDs: Set<String> = []
    @AppStorage("photosmove.guideSeen") private var guideSeen = false
    @State private var reviewing = false
    @State private var showGuide = false
    @State private var guideStep = 0

    private let settle = Animation.spring(response: 0.42, dampingFraction: 0.86)

    private var queue: [PHAsset] {
        let byID = Dictionary(assets.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        return store.state.order.compactMap { byID[$0] }.filter { asset in
            guard filter.includes(asset, selfies: selfieIDs, motion: motionIDs) else { return false }
            let mark = store.state.marks[asset.localIdentifier]
            return mark != .keep && mark != .pendingDelete
        }
    }

    var body: some View {
        ZStack {
            Color(red: 0.086, green: 0.094, blue: 0.11).ignoresSafeArea()
            if reviewing {
                streamScreen
            } else {
                entryStack
            }
            if showGuide {
                guideOverlay
            }
        }
        .onAppear {
            store.ensureOrder(assets)
            restoreCursor()
            loadSpecialSets()
        }
        .onChange(of: assets.count) { _ in
            store.ensureOrder(assets)
            if index >= queue.count { index = max(queue.count - 1, 0) }
        }
        .onChange(of: store.state.pendingOrder.count) { _ in
            if index >= queue.count { index = max(queue.count - 1, 0) }
        }
        .sheet(isPresented: $showStats) {
            StatsSheet(stats: stats)
        }
        .confirmationDialog(NSLocalizedString("confirm", comment: ""), isPresented: $showConfirm, titleVisibility: .visible) {
            Button(NSLocalizedString("confirm", comment: ""), role: .destructive) {
                onConfirm(store.state.pendingOrder)
            }
        } message: {
            Text([
                NSLocalizedString("delete_iphone", comment: ""),
                NSLocalizedString("delete_computer", comment: ""),
                NSLocalizedString("delete_icloud", comment: "")
            ].joined(separator: "\n"))
        }
    }

    private var streamScreen: some View {
        ZStack {
            pagerLayer
            controlsLayer
        }
    }

    private var pagerLayer: some View {
        GeometryReader { geo in
                let cardW = geo.size.width - 64
                let cardH = min(geo.size.height * 0.56, 520)
                ZStack {
                    ForEach(fanItems, id: \.asset.localIdentifier) { item in
                        let pose = fanPose(delta: item.delta)
                        ZStack(alignment: .bottom) {
                            AssetPage(asset: item.asset)
                                .frame(width: cardW, height: cardH)
                                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                            if item.delta == 0 {
                                MomentLabel(asset: item.asset)
                                    .padding(.bottom, 16)
                            }
                        }
                            .scaleEffect(pose.scale)
                            .rotationEffect(.degrees(pose.rotation))
                            .offset(x: pose.x, y: pose.y)
                            .zIndex(pose.z)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                .gesture(drag(pageHeight: cardH))
            }
    }

    private var controlsLayer: some View {
        VStack(spacing: 0) {
            topBar
            Spacer()
            if queue.isEmpty {
                emptyState
                Spacer()
            }
            pendingBadge
            if !queue.isEmpty {
                actionRow
            }
        }
        .foregroundStyle(cream)
    }

    private var topBar: some View {
        HStack {
            if reviewing {
                Button {
                    withAnimation(settle) { reviewing = false }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.footnote.weight(.bold))
                        .frame(width: 36, height: 36)
                }
            }
            filterMenu
            Spacer()
            if !queue.isEmpty {
                Text("\(min(index + 1, queue.count))")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(cream.opacity(0.55))
            }
            Spacer()
            Menu {
                Button(NSLocalizedString("reshuffle", comment: "")) { reshuffle() }
                Button(NSLocalizedString("undo", comment: "")) { jumpUndo() }
                    .disabled(store.state.pendingOrder.isEmpty)
                Button(NSLocalizedString("guide_again", comment: "")) {
                    guideStep = 0
                    showGuide = true
                }
                Button(NSLocalizedString("stats_title", comment: "")) { showStats = true }
                Button(NSLocalizedString("pair_entry", comment: "")) { onPair() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(cream.opacity(0.8))
                    .frame(width: 36, height: 36)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
    }

    private var filterMenu: some View {
        Menu {
            ForEach(StreamFilter.allCases) { item in
                Button {
                    select(item)
                } label: {
                    Label(item.title, systemImage: item.symbol)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                Text(filter.title)
                    .font(.subheadline.weight(.medium))
            }
            .foregroundStyle(cream)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(cream.opacity(0.1), in: Capsule())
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
            Spacer()
            stackPreview
            Button(queue.isEmpty ? NSLocalizedString("empty_photos", comment: "") : NSLocalizedString("open_stack", comment: "")) {
                openStack()
            }
                .font(.footnote)
                .foregroundStyle(cream.opacity(0.62))
                .padding(.top, 28)
            Button(NSLocalizedString("stats_title", comment: "")) { showStats = true }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(gold)
                .padding(.top, 14)
            Spacer()
            pendingBadge
                .padding(.bottom, 28)
        }
    }

    private var previewAssets: [PHAsset] {
        let byID = Dictionary(assets.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        let orderedIDs = store.state.order.isEmpty ? assets.map(\.localIdentifier) : store.state.order
        let ordered = orderedIDs.compactMap { byID[$0] }.filter { filter.includes($0, selfies: selfieIDs, motion: motionIDs) }
        let fresh = ordered.filter {
            let mark = store.state.marks[$0.localIdentifier]
            return mark != .keep && mark != .pendingDelete
        }
        var picked: [PHAsset] = []
        for asset in fresh where picked.count < 3 {
            picked.append(asset)
        }
        if picked.count < 3 {
            for asset in ordered where picked.count < 3 {
                if !picked.contains(where: { $0.localIdentifier == asset.localIdentifier }) {
                    picked.append(asset)
                }
            }
        }
        return picked
    }

    private var stackPreview: some View {
        ZStack {
            if assets.isEmpty {
                ProgressView().tint(cream)
            } else if previewAssets.isEmpty {
                Text(NSLocalizedString("empty_photos", comment: ""))
            } else {
                stackCard(0, rotation: -12, shift: CGSize(width: -92, height: 16))
                stackCard(1, rotation: 12, shift: CGSize(width: 96, height: 8))
                stackCard(2, rotation: -2, shift: .zero)
            }
        }
        .frame(height: 360)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .highPriorityGesture(TapGesture().onEnded { openStack() })
    }

    private struct FanItem {
        var delta: Int
        var asset: PHAsset
    }

    private var fanItems: [FanItem] {
        [-1, 0, 1].compactMap { delta in
            let item = index + delta
            guard queue.indices.contains(item) else { return nil }
            return FanItem(delta: delta, asset: queue[item])
        }
    }

    private func fanPose(delta: Int) -> (x: CGFloat, y: CGFloat, rotation: Double, scale: CGFloat, z: Double) {
        let gap: CGFloat = 112
        let lift = min(max(-dragOffset / 260, CGFloat(0)), CGFloat(1))
        var place = CGFloat(delta) + cardX / gap
        if delta == 1 {
            place -= lift
        }
        let x = place * gap
        let restY: CGFloat = delta == 0 ? dragOffset : 18 * (1 - lift)
        let y = restY + abs(place) * 8 - 18
        let rotation = Double(place) * 16
        let scale: CGFloat = 1 - min(abs(place), 1.15) * 0.13
        let z = 3 - Double(abs(place))
        return (x, y, rotation, scale, z)
    }

    private func openStack() {
        guard !previewAssets.isEmpty else { return }
        if queue.isEmpty {
            store.clearMarks(categoryIDs)
        }
        let front = previewAssets.map(\.localIdentifier)
        let rest = categoryIDs.filter { !front.contains($0) }.shuffled()
        store.promote(front + rest)
        index = 0
        dragOffset = 0
        cardX = 0
        cardTilt = 0
        withAnimation(settle) { reviewing = true }
    }

    private var categoryIDs: [String] {
        assets.filter { filter.includes($0, selfies: selfieIDs, motion: motionIDs) }.map(\.localIdentifier)
    }

    private func stackCard(_ offset: Int, rotation: Double, shift: CGSize) -> some View {
        Group {
            if previewAssets.indices.contains(offset) {
                ZStack(alignment: .bottom) {
                    AssetPage(asset: previewAssets[offset])
                        .allowsHitTesting(false)
                        .frame(width: 188, height: 250)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    if offset == 2 {
                        MomentLabel(asset: previewAssets[offset])
                            .padding(.bottom, 10)
                            .allowsHitTesting(false)
                    }
                }
                    .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(cream, lineWidth: 6))
                    .shadow(color: .black.opacity(0.28), radius: 16, y: 10)
                    .rotationEffect(.degrees(rotation))
                    .offset(shift)
                    .zIndex(offset == 2 ? 1 : 0)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Text(NSLocalizedString("empty_photos", comment: ""))
                .font(.title3.weight(.medium))
            Button(NSLocalizedString("reshuffle", comment: "")) { reshuffle() }
                .font(.footnote)
                .foregroundStyle(gold)
        }
    }

    private var pendingBadge: some View {
        Group {
            if !store.state.pendingOrder.isEmpty {
                Button(action: { showConfirm = true }) {
                    HStack(spacing: 6) {
                        Image(systemName: "trash")
                            .font(.caption2.weight(.semibold))
                        Text(String(store.state.pendingOrder.count))
                            .font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(Color(red: 0.09, green: 0.09, blue: 0.1))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(gold, in: Capsule())
                }
                .padding(.bottom, 14)
            }
        }
    }

    private var actionRow: some View {
        HStack(spacing: 22) {
            roundAction(symbol: "xmark", title: NSLocalizedString("drop_action", comment: ""), accent: false) {
                markCurrent(.pendingDelete)
            }
            roundAction(symbol: "checkmark", title: NSLocalizedString("keep_action", comment: ""), accent: true) {
                markCurrent(.keep)
            }
        }
        .padding(.bottom, 26)
    }

    private func select(_ next: StreamFilter) {
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(settle) {
            filter = next
            index = 0
            dragOffset = 0
            cardX = 0
            cardTilt = 0
        }
    }

    private var cream: Color { Color(red: 0.96, green: 0.93, blue: 0.86) }
    private var gold: Color { Color(red: 0.79, green: 0.60, blue: 0.24) }

    private var guideSteps: [(String, String)] {
        [
            (NSLocalizedString("guide_1_title", comment: ""), NSLocalizedString("guide_1_body", comment: "")),
            (NSLocalizedString("guide_2_title", comment: ""), NSLocalizedString("guide_2_body", comment: "")),
            (NSLocalizedString("guide_3_title", comment: ""), NSLocalizedString("guide_3_body", comment: ""))
        ]
    }

    private var guideOverlay: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 22) {
                Spacer()
                VStack(alignment: .leading, spacing: 10) {
                    Text(guideSteps[guideStep].0)
                        .font(.title2.weight(.semibold))
                    Text(guideSteps[guideStep].1)
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.82))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    ForEach(guideSteps.indices, id: \.self) { step in
                        Capsule()
                            .fill(step == guideStep ? Color.white : Color.white.opacity(0.28))
                            .frame(width: step == guideStep ? 18 : 6, height: 6)
                    }
                    Spacer()
                    Button(guideStep == guideSteps.count - 1 ? NSLocalizedString("guide_start", comment: "") : NSLocalizedString("guide_next", comment: "")) {
                        UISelectionFeedbackGenerator().selectionChanged()
                        withAnimation(settle) {
                            if guideStep == guideSteps.count - 1 {
                                guideSeen = true
                                showGuide = false
                            } else {
                                guideStep += 1
                            }
                        }
                    }
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .background(.white, in: Capsule())
                    .foregroundStyle(.black)
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 36)
        }
        .transition(.opacity)
    }

    private func drag(pageHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if abs(dx) > abs(dy) {
                    let blockedRight = dx > 0 && index == 0
                    let blockedLeft = dx < 0 && index >= max(queue.count - 1, 0)
                    cardX = (blockedRight || blockedLeft) ? dx * 0.22 : dx
                    dragOffset = 0
                    cardTilt = 0
                } else {
                    let blockedDown = dy > 0 && store.state.pendingOrder.isEmpty
                    dragOffset = blockedDown ? dy * 0.22 : dy
                    cardX = 0
                    cardTilt = 0
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                let predictedX = value.predictedEndTranslation.width
                let predictedY = value.predictedEndTranslation.height
                if abs(dx) > abs(dy) {
                    let previous = index
                    var nextIndex = index
                    if (dx < -48 || predictedX < -160) && index + 1 < queue.count {
                        nextIndex = index + 1
                    } else if (dx > 48 || predictedX > 160) && index > 0 {
                        nextIndex = index - 1
                    }
                    if nextIndex != previous {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    withAnimation(settle) {
                        index = nextIndex
                        dragOffset = 0
                        cardX = 0
                        cardTilt = 0
                    }
                    if queue.indices.contains(nextIndex) {
                        store.setCursor(queue[nextIndex].localIdentifier)
                    }
                } else if dy < -56 || predictedY < -180 {
                    markCurrent(.pendingDelete)
                } else if (dy > 72 || predictedY > 200) && !store.state.pendingOrder.isEmpty {
                    withAnimation(settle) { dragOffset = 0 }
                    jumpUndo()
                } else {
                    withAnimation(settle) {
                        dragOffset = 0
                        cardX = 0
                        cardTilt = 0
                    }
                }
            }
    }

    private func restoreCursor() {
        guard let cursor = store.state.cursor, let found = queue.firstIndex(where: { $0.localIdentifier == cursor }) else { return }
        index = found
    }

    private func markCurrent(_ mark: ReviewMark) {
        guard queue.indices.contains(index) else { return }
        let id = queue[index].localIdentifier
        UIImpactFeedbackGenerator(style: mark == .keep ? .soft : .medium).impactOccurred()
        let dropping = mark == .pendingDelete
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            if dropping {
                dragOffset = -720
                cardX = 0
                cardTilt = -3
            } else {
                cardX = 420
                dragOffset = 0
                cardTilt = 6
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                store.mark(id: id, mark)
                cardX = 0
                cardTilt = 0
                if index >= queue.count { index = max(queue.count - 1, 0) }
            }
        }
    }

    private func reshuffle() {
        store.reshuffle(assets)
        index = 0
        dragOffset = 0
    }

    private func jumpUndo() {
        guard let id = store.undo() else { return }
        if let found = queue.firstIndex(where: { $0.localIdentifier == id }) {
            index = found
        }
    }

    private func roundAction(symbol: String, title: String, accent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(accent ? Color(red: 0.09, green: 0.09, blue: 0.1) : cream)
                    .frame(width: 62, height: 62)
                    .background(accent ? gold : cream.opacity(0.08), in: Circle())
                Text(title)
                    .font(.caption)
                    .foregroundStyle(cream.opacity(0.78))
            }
        }
        .buttonStyle(SoftPressStyle())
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

struct AssetPage: View {
    let asset: PHAsset
    @State private var player: AVPlayer?
    @State private var image: UIImage?
    @State private var cloudProgress: Double?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        ZStack {
            if asset.mediaType == .video, let player {
                VideoPlayer(player: player).onAppear { player.play() }.onTapGesture { toggle(player) }
            } else if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
            if image == nil && player == nil {
                VStack(spacing: 12) {
                    if let cloudProgress {
                        ProgressView(value: cloudProgress)
                            .frame(width: 120)
                        Text(NSLocalizedString("icloud_downloading", comment: ""))
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.75))
                    } else {
                        ProgressView().tint(.white)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear(perform: load)
        .onDisappear {
            player?.pause()
            if let requestID {
                PHImageManager.default().cancelImageRequest(requestID)
            }
        }
    }

    private func load() {
        let manager = PHImageManager.default()
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            options.progressHandler = { progress, _, _, _ in
                DispatchQueue.main.async { cloudProgress = progress }
            }
            requestID = manager.requestPlayerItem(forVideo: asset, options: options) { item, info in
                DispatchQueue.main.async {
                    let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                    if let item {
                        try? AVAudioSession.sharedInstance().setCategory(.ambient)
                        player = AVPlayer(playerItem: item)
                        cloudProgress = nil
                    } else if inCloud {
                        cloudProgress = cloudProgress ?? 0
                    }
                }
            }
            return
        }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.progressHandler = { progress, _, _, _ in
            DispatchQueue.main.async { cloudProgress = progress }
        }
        let scale = UIScreen.main.scale
        let target = CGSize(width: UIScreen.main.bounds.width * scale, height: UIScreen.main.bounds.height * scale)
        requestID = manager.requestImage(for: asset, targetSize: target, contentMode: .aspectFit, options: options) { img, info in
            DispatchQueue.main.async {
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

    private func toggle(_ player: AVPlayer) {
        if player.timeControlStatus == .playing { player.pause() } else { player.play() }
    }
}

struct StatsSheet: View {
    @ObservedObject var stats: StatsStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 22) {
                statLine(NSLocalizedString("stats_photos", comment: ""), "\(stats.stats.deletedPhotos)")
                statLine(NSLocalizedString("stats_videos", comment: ""), "\(stats.stats.deletedVideos)")
                statLine(NSLocalizedString("stats_bytes", comment: ""), ByteCountFormatter.string(fromByteCount: stats.stats.syncedBytes, countStyle: .file))
                statLine(NSLocalizedString("stats_time", comment: ""), syncText)
                Spacer()
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .navigationTitle(NSLocalizedString("stats_title", comment: ""))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("stats_done", comment: "")) { dismiss() }
                }
            }
        }
    }

    private var syncText: String {
        guard let date = stats.stats.lastSync else { return NSLocalizedString("stats_never", comment: "") }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func statLine(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title2.weight(.semibold))
        }
    }
}

struct MomentLabel: View {
    let asset: PHAsset
    @State private var place = ""

    var body: some View {
        VStack(spacing: 2) {
            Text(clockText)
                .font(.caption.weight(.semibold))
            Text(place.isEmpty ? NSLocalizedString("place_unknown", comment: "") : place)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.78))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.black.opacity(0.45), in: Capsule())
        .task(id: asset.localIdentifier) { await resolvePlace() }
    }

    private var clockText: String {
        guard let date = asset.creationDate else { return NSLocalizedString("time_unknown", comment: "") }
        let day = date.formatted(.dateTime.year().month().day().locale(Locale(identifier: "zh_CN")))
        let relative = RelativeDateTimeFormatter()
        relative.locale = Locale(identifier: "zh_CN")
        relative.unitsStyle = .full
        return "\(day) · \(relative.localizedString(for: date, relativeTo: Date()))"
    }

    private func resolvePlace() async {
        guard let location = asset.location else { return }
        let marks = (try? await CLGeocoder().reverseGeocodeLocation(location)) ?? []
        let mark = marks.first
        let text = [mark?.subLocality, mark?.locality].compactMap { $0 }.joined()
        await MainActor.run { place = text }
    }
}
