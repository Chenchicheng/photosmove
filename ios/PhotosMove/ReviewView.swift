import AVFoundation
import AVKit
import Photos
import SwiftUI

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

    private var queue: [PHAsset] {
        let byID = Dictionary(assets.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        return store.state.order.compactMap { byID[$0] }.filter { asset in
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
                            .offset(y: dragOffset)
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
            VStack(spacing: 14) {
                HStack {
                    Text(queue.isEmpty ? "0" : "\(min(index + 1, queue.count)) / \(queue.count)")
                        .font(.subheadline.weight(.medium))
                    if let date = queue.indices.contains(index) ? queue[index].creationDate : nil {
                        Text(date.formatted(date: .abbreviated, time: .omitted))
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    Spacer()
                    Button(NSLocalizedString("reshuffle", comment: "")) { reshuffle() }
                    Button(NSLocalizedString("pair_entry", comment: "")) { onPair() }
                }
                .font(.subheadline)
                .padding(.horizontal, 20)
                .padding(.top, 12)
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
                    .padding(.bottom, 80)
                }
                if !store.state.pendingOrder.isEmpty {
                    Button(String(format: NSLocalizedString("pending_confirm", comment: ""), store.state.pendingOrder.count)) {
                        showConfirm = true
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.16), in: Capsule())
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
                Text(NSLocalizedString("hint", comment: ""))
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.62))
                if !store.state.pendingOrder.isEmpty {
                    Button(NSLocalizedString("undo", comment: "")) { jumpUndo() }
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .foregroundStyle(.white)
            .padding(.bottom, 18)
        }
        .onAppear {
            store.ensureOrder(assets)
            restoreCursor()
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

    private func drag(pageHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                if abs(value.translation.height) >= abs(value.translation.width) {
                    dragOffset = value.translation.height
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                let vertical = abs(dy) >= abs(dx)
                var nextIndex = index
                if vertical && dy < -56 && index + 1 < queue.count {
                    nextIndex = index + 1
                } else if vertical && dy > 56 && index > 0 {
                    nextIndex = index - 1
                } else if !vertical && queue.indices.contains(index) && dx < -64 {
                    store.mark(id: queue[index].localIdentifier, .pendingDelete)
                } else if !vertical && queue.indices.contains(index) && dx > 64 {
                    store.mark(id: queue[index].localIdentifier, .keep)
                }
                withAnimation(.easeOut(duration: 0.22)) {
                    index = nextIndex
                    dragOffset = 0
                }
                if queue.indices.contains(nextIndex) {
                    store.setCursor(queue[nextIndex].localIdentifier)
                }
            }
    }

    private func restoreCursor() {
        guard let cursor = store.state.cursor, let found = queue.firstIndex(where: { $0.localIdentifier == cursor }) else { return }
        index = found
    }

    private func markCurrent(_ mark: ReviewMark) {
        guard queue.indices.contains(index) else { return }
        store.mark(id: queue[index].localIdentifier, mark)
        if index >= queue.count { index = max(queue.count - 1, 0) }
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
        Button(title, action: action)
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(filled ? Color.white : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .foregroundStyle(filled ? Color.black : Color.white)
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
