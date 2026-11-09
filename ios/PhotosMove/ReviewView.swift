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

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                let height = geo.size.height
                ZStack {
                    if assets.indices.contains(index - 1) {
                        AssetPage(asset: assets[index - 1])
                            .id(assets[index - 1].localIdentifier)
                            .frame(width: geo.size.width, height: height)
                            .offset(y: -height + dragOffset)
                    }
                    if assets.indices.contains(index) {
                        AssetPage(asset: assets[index])
                            .id(assets[index].localIdentifier)
                            .frame(width: geo.size.width, height: height)
                            .offset(y: dragOffset)
                    }
                    if assets.indices.contains(index + 1) {
                        AssetPage(asset: assets[index + 1])
                            .id(assets[index + 1].localIdentifier)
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
            VStack {
                HStack {
                    Button(NSLocalizedString("pair_entry", comment: "")) { onPair() }
                    Spacer()
                    Text(statusText)
                    Spacer()
                    Text(assets.isEmpty ? "0/0" : "\(min(index + 1, assets.count))/\(assets.count)")
                }
                .font(.caption)
                .padding()
                Spacer()
                if assets.isEmpty {
                    Text(NSLocalizedString("empty_photos", comment: ""))
                        .padding()
                }
                Text(NSLocalizedString("hint", comment: ""))
                    .font(.caption2)
                HStack(spacing: 16) {
                    Button(NSLocalizedString("mark_delete", comment: "")) { markCurrent(.pendingDelete) }
                    Button(NSLocalizedString("keep", comment: "")) { markCurrent(.keep) }
                    Button(NSLocalizedString("undo", comment: "")) { jumpUndo() }
                    Button(String(format: NSLocalizedString("tray", comment: ""), store.state.pendingOrder.count)) {
                        showConfirm = true
                    }
                    .disabled(store.state.pendingOrder.isEmpty)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .padding()
            }
            .foregroundStyle(.white)
        }
        .onAppear { restoreCursor() }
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
                if vertical && dy < -56 && index + 1 < assets.count {
                    nextIndex = index + 1
                } else if vertical && dy > 56 && index > 0 {
                    nextIndex = index - 1
                } else if !vertical && assets.indices.contains(index) && dx < -64 {
                    store.mark(id: assets[index].localIdentifier, .pendingDelete)
                    if index + 1 < assets.count { nextIndex = index + 1 }
                } else if !vertical && assets.indices.contains(index) && dx > 64 {
                    store.mark(id: assets[index].localIdentifier, .keep)
                    if index + 1 < assets.count { nextIndex = index + 1 }
                }
                withAnimation(.easeOut(duration: 0.22)) {
                    index = nextIndex
                    dragOffset = 0
                }
                if assets.indices.contains(nextIndex) {
                    store.setCursor(assets[nextIndex].localIdentifier)
                }
            }
    }

    private func advance(_ delta: Int) {
        let next = index + delta
        guard assets.indices.contains(next) else { return }
        index = next
        store.setCursor(assets[next].localIdentifier)
    }

    private func restoreCursor() {
        guard let cursor = store.state.cursor, let found = assets.firstIndex(where: { $0.localIdentifier == cursor }) else { return }
        index = found
    }

    private func markCurrent(_ mark: ReviewMark) {
        guard assets.indices.contains(index) else { return }
        store.mark(id: assets[index].localIdentifier, mark)
        advance(1)
    }

    private func jumpUndo() {
        guard let id = store.undo(), let found = assets.firstIndex(where: { $0.localIdentifier == id }) else { return }
        index = found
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
