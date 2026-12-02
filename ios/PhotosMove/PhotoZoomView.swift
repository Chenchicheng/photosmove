import Photos
import SwiftUI
import UIKit

struct PhotoZoomItem: Identifiable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
}

struct PhotoActionButton: View {
    var symbol: String
    var title: String
    var filled: Bool
    var enabled: Bool
    var action: () -> Void
    private let cream = Color(red: 0.96, green: 0.93, blue: 0.86)
    private let gold = Color(red: 0.79, green: 0.60, blue: 0.24)

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(filled ? Color(red: 0.09, green: 0.09, blue: 0.1) : cream)
                    .frame(width: 62, height: 62)
                    .background(filled ? gold : cream.opacity(0.08), in: Circle())
                Text(title)
                    .font(.caption)
                    .foregroundStyle(cream.opacity(enabled ? 0.78 : 0.35))
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .buttonStyle(SoftPressStyle())
    }
}

struct PendingDeletionAction {
    let isPending: Bool
    var toggle: () -> Void
}

struct PendingMediaActionButton: View {
    let pending: PendingDeletionAction

    var body: some View {
        PhotoActionButton(symbol: pending.isPending ? "arrow.uturn.backward" : "trash",
            title: title, filled: pending.isPending, enabled: true, action: pending.toggle)
            .accessibilityLabel(title)
            .accessibilityIdentifier("journal-toggle-pending")
    }

    private var title: String {
        AppLocalization.text(pending.isPending ? "journal_restore_pending" : "journal_add_pending", comment: "")
    }
}

struct MediaBackButton: View {
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(AppLocalization.text("zoom_back", comment: ""), systemImage: "chevron.left")
                .font(.body.weight(.medium))
                .foregroundStyle(TidyStyle.cream)
                .padding(.horizontal, 16)
                .frame(height: 44)
                .background(.black.opacity(0.55), in: Capsule())
        }
    }
}

struct PhotoZoomView: View {
    let asset: PHAsset
    @Binding var isFavorite: Bool
    var canRestore: Bool
    var onRestore: () -> Void
    var shareFile: () async -> URL?
    var pendingDeletion: PendingDeletionAction? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var progress: Double?
    @State private var loadFailed = false
    @State private var visible = false
    @State private var requestID: PHImageRequestID?
    @State private var controlsVisible = true
    @State private var favoriteBusy = false
    @State private var shareBusy = false
    @State private var sharedPhoto: SharedPhoto?
    @State private var actionError: String?
    @State private var imageGeneration = UUID()

    private let cream = Color(red: 0.96, green: 0.93, blue: 0.86)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ZoomablePhoto(image: image, onTap: toggleControls, onDismiss: { dismiss() })
                .ignoresSafeArea()
            if image == nil {
                Group {
                    if loadFailed {
                        Text(AppLocalization.text("zoom_load_failed", comment: ""))
                            .foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .padding(32)
                    } else if let progress {
                        ProgressView(value: progress).frame(width: 160).tint(.white)
                    } else { ProgressView().tint(.white) }
                }
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if controlsVisible {
                HStack(spacing: 8) {
                    MediaBackButton { dismiss() }.fixedSize()
                    Spacer(minLength: 0)
                    BackedUpBadge(asset: asset, showsDate: true).allowsHitTesting(false)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.opacity)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if controlsVisible {
                actionBar
                    .frame(maxWidth: .infinity)
                    .padding(.top, 14).padding(.bottom, 16)
                    .background(Color.black)
                    .transition(.opacity)
            }
        }
        .sheet(item: $sharedPhoto) { photo in
            PhotoShareSheet(file: photo.file)
        }
        .alert(AppLocalization.text("zoom_action_failed", comment: ""), isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button(AppLocalization.text("zoom_ok", comment: ""), role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
        .preferredColorScheme(.dark)
        .background { MediaViewportReader { loadImage(viewportPixels: $0) } }
        .onAppear {
            visible = true
        }
        .onDisappear {
            visible = false
            imageGeneration = UUID()
            if let requestID { PhotoThumbCache.manager.cancelImageRequest(requestID) }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 22) {
            if let pendingDeletion {
                PendingMediaActionButton(pending: pendingDeletion)
            } else {
                PhotoActionButton(symbol: "arrow.uturn.backward", title: AppLocalization.text("restore_action", comment: ""),
                                  filled: false, enabled: canRestore && !favoriteBusy && !shareBusy, action: onRestore)
            }
            PhotoActionButton(symbol: isFavorite ? "heart.fill" : "heart", title: AppLocalization.text("favorite_action", comment: ""),
                              filled: isFavorite, enabled: !favoriteBusy, action: toggleFavorite)
                .accessibilityLabel(AppLocalization.text(isFavorite ? "unfavorite_action" : "favorite_action", comment: ""))
            PhotoActionButton(symbol: "square.and.arrow.up", title: AppLocalization.text("share_action", comment: ""),
                              filled: false, enabled: !shareBusy, action: share)
        }
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.18)) { controlsVisible.toggle() }
    }

    private func toggleFavorite() {
        guard !favoriteBusy else { return }
        let next = !isFavorite
        isFavorite = next
        favoriteBusy = true
        UISelectionFeedbackGenerator().selectionChanged()
        Task { @MainActor in
            do {
                try await PhotoLibrary.setFavorite(localIdentifier: asset.localIdentifier, favorite: next)
            } catch {
                isFavorite = !next
                actionError = AppLocalization.text("zoom_favorite_failed", comment: "")
            }
            favoriteBusy = false
        }
    }

    private func share() {
        guard !shareBusy else { return }
        shareBusy = true
        Task { @MainActor in
            let file = await shareFile()
            shareBusy = false
            guard visible else { return }
            if let file {
                sharedPhoto = SharedPhoto(file: file)
            } else {
                actionError = AppLocalization.text("zoom_share_failed", comment: "")
            }
        }
    }

    private func loadImage(viewportPixels: CGSize) {
        if let requestID { PhotoThumbCache.manager.cancelImageRequest(requestID) }
        let generation = UUID()
        imageGeneration = generation
        loadFailed = false
        let options = PhotoThumbCache.options()
        options.progressHandler = { value, _, _, _ in
            DispatchQueue.main.async {
                guard visible, imageGeneration == generation else { return }
                progress = value
            }
        }
        let target = CGSize(width: min(4096, viewportPixels.width * 3),
                            height: min(4096, viewportPixels.height * 3))
        requestID = PhotoThumbCache.manager.requestImage(for: asset, targetSize: target,
            contentMode: .aspectFit, options: options) { loaded, info in
            guard (info?[PHImageResultIsDegradedKey] as? Bool) != true else { return }
            DispatchQueue.main.async {
                guard visible, imageGeneration == generation else { return }
                if let loaded {
                    image = loaded
                    progress = nil
                } else if (info?[PHImageCancelledKey] as? Bool) != true {
                    loadFailed = true
                }
            }
        }
    }
}

enum PhotoZoomGeometry {
    static func canSwipeBack(scale: CGFloat, minimum: CGFloat) -> Bool { scale <= minimum + 0.01 }

    static func canBeginDismiss(scale: CGFloat, minimum: CGFloat, velocity: CGSize) -> Bool {
        canSwipeBack(scale: scale, minimum: minimum) && velocity.height > abs(velocity.width)
    }

    static func shouldDismiss(translation: CGSize, velocity: CGSize) -> Bool {
        translation.height > abs(translation.width) &&
            (translation.height > 100 || (translation.height > 24 && velocity.height > 900))
    }

    static func fittedSize(image: CGSize, viewport: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, viewport.width > 0, viewport.height > 0 else { return .zero }
        let scale = min(viewport.width / image.width, viewport.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }
}

private struct ZoomablePhoto: UIViewRepresentable {
    let image: UIImage?
    var onTap: () -> Void
    var onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap, onDismiss: onDismiss) }

    func makeUIView(context: Context) -> PhotoZoomScrollView {
        let view = PhotoZoomScrollView(frame: .zero)
        view.delegate = context.coordinator
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTap(_:)))
        singleTap.require(toFail: doubleTap)
        view.addGestureRecognizer(singleTap)
        let leftSwipe = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.swipeBack(_:)))
        leftSwipe.direction = .left
        leftSwipe.numberOfTouchesRequired = 1
        leftSwipe.delegate = context.coordinator
        view.addGestureRecognizer(leftSwipe)
        let dismissPan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.dismissPan(_:)))
        dismissPan.maximumNumberOfTouches = 1
        dismissPan.delegate = context.coordinator
        view.addGestureRecognizer(dismissPan)
        view.panGestureRecognizer.require(toFail: dismissPan)
        return view
    }

    func updateUIView(_ view: PhotoZoomScrollView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onDismiss = onDismiss
        if let image, view.imageView.image !== image { view.display(image) }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var onTap: () -> Void
        var onDismiss: () -> Void

        init(onTap: @escaping () -> Void, onDismiss: @escaping () -> Void) {
            self.onTap = onTap
            self.onDismiss = onDismiss
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if let swipe = gestureRecognizer as? UISwipeGestureRecognizer, let view = swipe.view as? PhotoZoomScrollView {
                return !view.isZooming && PhotoZoomGeometry.canSwipeBack(scale: view.zoomScale, minimum: view.minimumZoomScale)
            }
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view as? PhotoZoomScrollView, !view.isZooming else { return false }
            let velocity = pan.velocity(in: view)
            return PhotoZoomGeometry.canBeginDismiss(scale: view.zoomScale, minimum: view.minimumZoomScale,
                                                    velocity: CGSize(width: velocity.x, height: velocity.y))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard gestureRecognizer is UISwipeGestureRecognizer, let view = gestureRecognizer.view as? PhotoZoomScrollView else { return true }
            return !view.isZooming && PhotoZoomGeometry.canSwipeBack(scale: view.zoomScale, minimum: view.minimumZoomScale)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            let swipe = gestureRecognizer is UISwipeGestureRecognizer ? gestureRecognizer : other
            let pan = gestureRecognizer is UISwipeGestureRecognizer ? other : gestureRecognizer
            guard swipe is UISwipeGestureRecognizer, let view = swipe.view as? PhotoZoomScrollView,
                  pan === view.panGestureRecognizer else { return false }
            return PhotoZoomGeometry.canSwipeBack(scale: view.zoomScale, minimum: view.minimumZoomScale)
        }

        @objc func swipeBack(_ gesture: UISwipeGestureRecognizer) {
            if gesture.state == .ended { onDismiss() }
        }

        @objc func singleTap(_ gesture: UITapGestureRecognizer) {
            if gesture.state == .ended { onTap() }
        }

        @objc func dismissPan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view as? PhotoZoomScrollView else { return }
            // Use the stationary superview so translating the image does not change gesture coordinates.
            let translation = gesture.translation(in: view.superview)
            let velocity = gesture.velocity(in: view.superview)
            if gesture.state == .changed {
                view.transform = CGAffineTransform(translationX: translation.x * 0.2, y: max(0, translation.y))
            } else if gesture.state == .ended && PhotoZoomGeometry.shouldDismiss(
                translation: CGSize(width: translation.x, height: translation.y),
                velocity: CGSize(width: velocity.x, height: velocity.y)) {
                onDismiss()
            } else if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
                UIView.animate(withDuration: 0.2) { view.transform = .identity }
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? PhotoZoomScrollView)?.imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? PhotoZoomScrollView)?.centerImage()
        }

        @objc func doubleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? PhotoZoomScrollView, view.imageView.image != nil else { return }
            if view.zoomScale > view.minimumZoomScale + 0.01 {
                view.setZoomScale(view.minimumZoomScale, animated: true)
            } else {
                let scale = min(3, view.maximumZoomScale)
                let point = gesture.location(in: view.imageView)
                let size = CGSize(width: view.bounds.width / scale, height: view.bounds.height / scale)
                view.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                     width: size.width, height: size.height), animated: true)
            }
        }
    }
}

private struct SharedPhoto: Identifiable {
    let id = UUID()
    let file: URL
}

private struct PhotoShareSheet: UIViewControllerRepresentable {
    let file: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [PhotoShareItem(file: file)], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private final class PhotoZoomScrollView: UIScrollView {
    let imageView = UIImageView()
    private var viewport = CGSize.zero
    private var needsImageLayout = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        minimumZoomScale = 1
        maximumZoomScale = 5
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .black
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func display(_ image: UIImage) {
        let replacing = imageView.image != nil
        imageView.image = image
        if !replacing { setZoomScale(minimumZoomScale, animated: false) }
        needsImageLayout = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let image = imageView.image, bounds.width > 0, bounds.height > 0 else { return }
        if needsImageLayout || viewport != bounds.size {
            needsImageLayout = false
            let previousScale = zoomScale
            let previousSize = contentSize
            let focus = CGPoint(x: (contentOffset.x + viewport.width / 2) / max(1, previousSize.width),
                                y: (contentOffset.y + viewport.height / 2) / max(1, previousSize.height))
            let hadViewport = viewport != .zero
            viewport = bounds.size
            setZoomScale(minimumZoomScale, animated: false)
            let size = PhotoZoomGeometry.fittedSize(image: image.size, viewport: viewport)
            imageView.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            if hadViewport {
                setZoomScale(previousScale, animated: false)
                centerImage()
                let x = focus.x * contentSize.width - bounds.width / 2
                let y = focus.y * contentSize.height - bounds.height / 2
                contentOffset = CGPoint(
                    x: min(max(x, -contentInset.left), max(-contentInset.left, contentSize.width - bounds.width + contentInset.right)),
                    y: min(max(y, -contentInset.top), max(-contentInset.top, contentSize.height - bounds.height + contentInset.bottom)))
            }
        }
        centerImage()
    }

    func centerImage() {
        let horizontal = max(0, (bounds.width - contentSize.width) / 2)
        let vertical = max(0, (bounds.height - contentSize.height) / 2)
        let insets = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if contentInset != insets { contentInset = insets }
    }
}
