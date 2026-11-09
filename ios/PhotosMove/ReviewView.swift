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
            VStack(spacing: 18) {
                ZStack {
                    Text(queue.isEmpty ? "" : "\(min(index + 1, queue.count))")
                        .font(.subheadline.weight(.medium))
                    HStack {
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
                                .font(.body.weight(.semibold))
                                .frame(width: 44, height: 44)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 4)
                filterControl
                    .padding(.horizontal, 48)
                Spacer()
                if queue.isEmpty {
                    VStack(spacing: 16) {
                        Text(NSLocalizedString("empty_photos", comment: ""))
                            .font(.title3.weight(.semibold))
                        Button(NSLocalizedString("reshuffle", comment: "")) { reshuffle() }
                            .buttonStyle(.borderedProminent)
                            .tint(.white)
                            .foregroundStyle(.black)
                    }
                    .padding(.bottom, 48)
                }
                if !store.state.pendingOrder.isEmpty {
                    Button(String(format: NSLocalizedString("pending_confirm", comment: ""), store.state.pendingOrder.count)) {
                        showConfirm = true
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                }
                HStack(spacing: 12) {
                    actionButton(NSLocalizedString("drop_action", comment: ""), filled: false) {
                        markCurrent(.pendingDelete)
                    }
                    actionButton(NSLocalizedString("keep_action", comment: ""), filled: true) {
                        markCurrent(.keep)
                    }
                }
                .padding(.horizontal, 20)
            }
            .foregroundStyle(.white)
            .padding(.bottom, 20)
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
        HStack(spacing: 0) {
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
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(filter == item ? Color.white : Color.clear, in: Capsule())
                .foregroundStyle(filter == item ? Color.black : Color.white.opacity(0.78))
            }
        }
        .padding(3)
        .background(.white.opacity(0.14), in: Capsule())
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

    private func actionButton(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(filled ? Color.white : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .foregroundStyle(filled ? Color.black : Color.white)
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

    var body: some View {
        Group {
            if asset.mediaType == .video, let player {
                VideoPlayer(player: player).onAppear { player.play() }.onTapGesture { toggle(player) }
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView()
            }
        }
        .onAppear(perform: load)
        .onDisappear { player?.pause() }
    }

    private func load() {
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                guard let avAsset else { return }
                try? AVAudioSession.sharedInstance().setCategory(.ambient)
                let item = AVPlayerItem(asset: avAsset)
                DispatchQueue.main.async { player = AVPlayer(playerItem: item) }
            }
            return
        }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 1200, height: 1200), contentMode: .aspectFit, options: options) { img, _ in
            image = img
        }
    }

    private func toggle(_ player: AVPlayer) {
        if player.timeControlStatus == .playing { player.pause() } else { player.play() }
    }
}
