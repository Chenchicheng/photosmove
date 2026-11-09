import AVFoundation
import AVKit
import Photos
import SwiftUI
import UIKit

enum StreamFilter: String, CaseIterable, Identifiable {
    case all, photos, videos
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return NSLocalizedString("filter_all", comment: "")
        case .photos: return NSLocalizedString("filter_photos", comment: "")
        case .videos: return NSLocalizedString("filter_videos", comment: "")
        }
    }
    func includes(_ asset: PHAsset) -> Bool {
        switch self {
        case .all: return true
        case .photos: return asset.mediaType == .image
        case .videos: return asset.mediaType == .video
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
    var onConfirm: ([String]) -> Void
    var onPair: () -> Void
    @State private var index = 0
    @State private var showConfirm = false
    @State private var dragOffset: CGFloat = 0
    @State private var cardX: CGFloat = 0
    @State private var cardTilt: Double = 0
    @State private var filter: StreamFilter = .all
    @AppStorage("photosmove.guideSeen") private var guideSeen = false
    @State private var showGuide = false
    @State private var guideStep = 0

    private let settle = Animation.spring(response: 0.42, dampingFraction: 0.86)

    private var queue: [PHAsset] {
        let byID = Dictionary(assets.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        return store.state.order.compactMap { byID[$0] }.filter { asset in
            guard filter.includes(asset) else { return false }
            let mark = store.state.marks[asset.localIdentifier]
            return mark != .keep && mark != .pendingDelete
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                let height = geo.size.height
                ZStack {
                    if queue.indices.contains(index - 1) {
                        AssetPage(asset: queue[index - 1])
                            .id(queue[index - 1].localIdentifier)
                            .frame(width: geo.size.width, height: height)
                            .offset(y: -height + dragOffset)
                    }
                    if queue.indices.contains(index) {
                        AssetPage(asset: queue[index])
                            .id(queue[index].localIdentifier)
                            .frame(width: geo.size.width, height: height)
                            .offset(x: cardX, y: dragOffset)
                            .rotationEffect(.degrees(cardTilt))
                    }
                    if queue.indices.contains(index + 1) {
                        AssetPage(asset: queue[index + 1])
                            .id(queue[index + 1].localIdentifier)
                            .frame(width: geo.size.width, height: height)
                            .offset(y: height + dragOffset)
                    }
                }
                .frame(width: geo.size.width, height: height)
                .contentShape(Rectangle())
                .gesture(drag(pageHeight: height))
                .clipped()
            }
            .ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Text(queue.isEmpty ? "" : "\(min(index + 1, queue.count))")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Menu {
                        Button(NSLocalizedString("reshuffle", comment: "")) { reshuffle() }
                        Button(NSLocalizedString("undo", comment: "")) { jumpUndo() }
                            .disabled(store.state.pendingOrder.isEmpty)
                        Button(NSLocalizedString("guide_again", comment: "")) {
                            guideStep = 0
                            showGuide = true
                        }
                        Button(NSLocalizedString("pair_entry", comment: "")) { onPair() }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 36, height: 36)
                    }
                }
                .padding(.horizontal, 18)
                filterControl
                    .padding(.top, 2)
                Spacer()
                if queue.isEmpty {
                    VStack(spacing: 18) {
                        Text(NSLocalizedString("empty_photos", comment: ""))
                            .font(.title3.weight(.medium))
                        Button(NSLocalizedString("reshuffle", comment: "")) { reshuffle() }
                            .font(.body)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                Spacer()
                if !queue.isEmpty {
                    if let date = queue[index].creationDate {
                        Text(date.formatted(date: .abbreviated, time: .omitted))
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.78))
                            .padding(.bottom, 14)
                    }
                    if !store.state.pendingOrder.isEmpty {
                        Button {
                            showConfirm = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "trash")
                                    .font(.caption.weight(.semibold))
                                Text(String(store.state.pendingOrder.count))
                                    .font(.footnote.weight(.semibold))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                        }
                        .padding(.bottom, 16)
                    }
                    HStack(spacing: 36) {
                        roundAction(symbol: "xmark", title: NSLocalizedString("drop_action", comment: "")) {
                            markCurrent(.pendingDelete)
                        }
                        roundAction(symbol: "checkmark", title: NSLocalizedString("keep_action", comment: "")) {
                            markCurrent(.keep)
                        }
                    }
                    .padding(.bottom, 28)
                } else if !store.state.pendingOrder.isEmpty {
                    Button(String(format: NSLocalizedString("pending_confirm", comment: ""), store.state.pendingOrder.count)) {
                        showConfirm = true
                    }
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.bottom, 36)
                }
            }
            .foregroundStyle(.white)
            if showGuide {
                guideOverlay
            }
        }
        .onAppear {
            store.ensureOrder(assets)
            restoreCursor()
            if !guideSeen { showGuide = true }
        }
        .onChange(of: assets.count) { _ in
            store.ensureOrder(assets)
            if index >= queue.count { index = max(queue.count - 1, 0) }
        }
        .onChange(of: store.state.pendingOrder.count) { _ in
            if index >= queue.count { index = max(queue.count - 1, 0) }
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

    private var filterControl: some View {
        HStack(spacing: 22) {
            ForEach(StreamFilter.allCases) { item in
                Button(item.title) {
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(settle) {
                        filter = item
                        index = 0
                        dragOffset = 0
                        cardX = 0
                        cardTilt = 0
                    }
                }
                .font(.footnote.weight(filter == item ? .semibold : .regular))
                .foregroundStyle(.white.opacity(filter == item ? 1 : 0.38))
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func drag(pageHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if abs(dy) >= abs(dx) {
                    let blockedDown = dy > 0 && index == 0
                    let blockedUp = dy < 0 && index >= max(queue.count - 1, 0)
                    dragOffset = (blockedDown || blockedUp) ? dy * 0.22 : dy
                    cardX = 0
                    cardTilt = 0
                } else {
                    cardX = dx
                    cardTilt = Double(dx / 48)
                    dragOffset = 0
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                let predictedX = value.predictedEndTranslation.width
                let predictedY = value.predictedEndTranslation.height
                if abs(dy) >= abs(dx) {
                    let previous = index
                    var nextIndex = index
                    if (dy < -42 || predictedY < -180) && index + 1 < queue.count {
                        nextIndex = index + 1
                    } else if (dy > 42 || predictedY > 180) && index > 0 {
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
                } else if dx < -88 || predictedX < -260 {
                    markCurrent(.pendingDelete)
                } else if dx > 88 || predictedX > 260 {
                    markCurrent(.keep)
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
        let direction: CGFloat = mark == .keep ? 1 : -1
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            cardX = direction * 520
            cardTilt = direction * 8
            dragOffset = 0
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

    private func roundAction(symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.title3.weight(.semibold))
                    .frame(width: 64, height: 64)
                    .background(.ultraThinMaterial, in: Circle())
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.82))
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
                    .scaledToFit()
                    .padding(.horizontal, 12)
                    .padding(.top, 108)
                    .padding(.bottom, 168)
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
