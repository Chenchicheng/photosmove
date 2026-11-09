import AVFoundation
import AVKit
import CoreLocation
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
    @State private var filter: StreamFilter = .photos
    @AppStorage("photosmove.guideSeen") private var guideSeen = false
    @State private var showGuide = false
    @State private var guideStep = 0
    @State private var reviewing = false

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
        ZStack {
            LinearGradient(colors: [Color(white: 0.24), Color(white: 0.07)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            if reviewing {
                reviewScreen
            } else {
                homeScreen
            }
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

    private var homeScreen: some View {
        VStack {
            HStack {
                Menu {
                    Button(NSLocalizedString("reshuffle", comment: "")) { reshuffle() }
                    Button(NSLocalizedString("guide_again", comment: "")) {
                        guideStep = 0
                        showGuide = true
                    }
                    Button(NSLocalizedString("pair_entry", comment: "")) { onPair() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.bold))
                        Text(filter.title)
                        Text("\(queue.count)")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.white.opacity(0.16), in: Capsule())
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.white.opacity(0.1), in: Capsule())
                }
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.top, 8)
            Spacer()
            if queue.isEmpty {
                Text(NSLocalizedString("empty_photos", comment: ""))
                    .font(.title3)
            } else {
                ZStack {
                    ForEach(Array(queue.prefix(3).enumerated()), id: \.element.localIdentifier) { offset, asset in
                        let rotation = [-10.0, 8.0, 0.0][offset]
                        let shift = [CGSize(width: -70, height: 18), CGSize(width: 78, height: 8), .zero][offset]
                        AssetPage(asset: asset)
                            .frame(width: 210, height: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(.white, lineWidth: 7))
                            .rotationEffect(.degrees(rotation))
                            .offset(shift)
                            .zIndex(offset == 2 ? 1 : 0)
                    }
                }
                .onTapGesture {
                    withAnimation(settle) { reviewing = true }
                }
            }
            Spacer()
            if !store.state.pendingOrder.isEmpty {
                Button(String(format: NSLocalizedString("pending_confirm", comment: ""), store.state.pendingOrder.count)) {
                    showConfirm = true
                }
                .font(.footnote)
                .padding(.bottom, 10)
            }
            bottomTabs
                .padding(.bottom, 18)
        }
        .foregroundStyle(.white)
    }

    private var reviewScreen: some View {
        VStack(spacing: 0) {
            HStack {
                circleIcon("chevron.left") { withAnimation(settle) { reviewing = false } }
                Spacer()
                progressBar
                    .frame(width: 120)
                Spacer()
                Menu {
                    Button(NSLocalizedString("reshuffle", comment: "")) { reshuffle() }
                    Button(NSLocalizedString("pair_entry", comment: "")) { onPair() }
                    Button(NSLocalizedString("guide_again", comment: "")) {
                        guideStep = 0
                        showGuide = true
                    }
                } label: {
                    circleIconLabel("ellipsis")
                }
            }
            .padding(.horizontal, 18)
            Text(NSLocalizedString("swipe_up_delete", comment: ""))
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.82))
                .padding(.top, 16)
            Spacer()
            ZStack {
                if queue.indices.contains(index + 1) {
                    photoCard(queue[index + 1])
                        .scaleEffect(0.94)
                        .offset(y: 18)
                }
                if queue.indices.contains(index) {
                    photoCard(queue[index])
                        .offset(x: cardX, y: dragOffset)
                        .rotationEffect(.degrees(cardTilt))
                        .gesture(drag(pageHeight: 520))
                }
            }
            Spacer()
            HStack {
                circleIcon("heart") { markCurrent(.keep) }
                Spacer()
                if queue.indices.contains(index) {
                    MomentLabel(asset: queue[index])
                }
                Spacer()
                circleIcon("arrow.uturn.backward") { jumpUndo() }
                    .opacity(store.state.pendingOrder.isEmpty ? 0.35 : 1)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 24)
        }
        .foregroundStyle(.white)
    }

    private var progressBar: some View {
        GeometryReader { geo in
            let fraction = queue.isEmpty ? 0 : CGFloat(index + 1) / CGFloat(queue.count)
            Capsule()
                .fill(.white.opacity(0.18))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.9)).frame(width: max(8, geo.size.width * fraction))
                }
        }
        .frame(height: 3)
    }

    private var bottomTabs: some View {
        HStack(spacing: 0) {
            tab("photo", title: NSLocalizedString("filter_photos", comment: ""), selected: filter == .photos) {
                select(.photos)
            }
            tab("video", title: NSLocalizedString("filter_videos", comment: ""), selected: filter == .videos) {
                select(.videos)
            }
        }
        .padding(6)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal, 64)
    }

    private func select(_ next: StreamFilter) {
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(settle) {
            filter = next
            index = 0
            dragOffset = 0
            cardX = 0
        }
    }

    private func tab(_ symbol: String, title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(selected ? Color.white.opacity(0.16) : Color.clear, in: Capsule())
        }
    }

    private func photoCard(_ asset: PHAsset) -> some View {
        ZStack(alignment: .topLeading) {
            AssetPage(asset: asset)
            if asset.mediaSubtypes.contains(.photoLive) {
                Text(NSLocalizedString("live_badge", comment: ""))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.35), in: Capsule())
                    .padding(12)
            }
        }
        .frame(width: 320, height: 460)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private func circleIcon(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { circleIconLabel(symbol) }
            .buttonStyle(SoftPressStyle())
    }

    private func circleIconLabel(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .frame(width: 52, height: 52)
            .background(.white.opacity(0.08), in: Circle())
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
                    if (dy < -48 || predictedY < -160) && queue.indices.contains(index) {
                        markCurrent(.pendingDelete)
                    } else if (dy > 48 || predictedY > 160) && index > 0 {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(settle) {
                            index -= 1
                            dragOffset = 0
                            cardX = 0
                            cardTilt = 0
                        }
                    } else {
                        withAnimation(settle) {
                            dragOffset = 0
                            cardX = 0
                            cardTilt = 0
                        }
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
        let dropping = mark == .pendingDelete
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            if dropping {
                dragOffset = -640
                cardX = 0
                cardTilt = -4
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

struct MomentLabel: View {
    let asset: PHAsset
    @State private var place = ""

    var body: some View {
        VStack(spacing: 2) {
            Text(relativeDate(asset.creationDate))
                .font(.subheadline.weight(.semibold))
            if !place.isEmpty {
                Text(place)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.62))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.white.opacity(0.08), in: Capsule())
        .task(id: asset.localIdentifier) { await resolvePlace() }
    }

    private func relativeDate(_ date: Date?) -> String {
        guard let date else { return "" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func resolvePlace() async {
        guard let location = asset.location else { return }
        let marks = (try? await CLGeocoder().reverseGeocodeLocation(location)) ?? []
        let text = marks.first?.locality ?? marks.first?.administrativeArea ?? ""
        await MainActor.run { place = text }
    }
}
