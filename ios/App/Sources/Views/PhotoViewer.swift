import OscuruCore
import SwiftUI
import UIKit

/// A version of the photo opened full screen.
struct Viewed: Identifiable {
    let id = UUID()
    let state: EditingState
    /// The version before it, for comparing; nil for the original.
    let before: EditingState?
    let isCurrent: Bool
}

/// One version, filling the screen: zoom in, hold Before to compare, or bring it back.
struct PhotoViewer: View {
    @Environment(\.dismiss) private var dismiss
    let editor: PhotoEditor
    let item: Viewed
    @State private var image: CGImage?
    @State private var beforeImage: CGImage?
    @State private var comparing = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let shown = comparing ? (beforeImage ?? image) : image {
                ZoomablePhoto(image: shown)
                    .ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }
        }
        .overlay(alignment: .top) {
            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 30, height: 30)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(.commonClose)
                .accessibilityIdentifier("viewer.close")
                Spacer()
                if comparing {
                    Text(.photoBefore)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                }
                Spacer()
                // Balances the close button, so "Before" sits in the middle.
                Color.clear.frame(width: 44, height: 44)
            }
            .padding(.horizontal, 16)
        }
        .overlay(alignment: .bottom) {
            HStack {
                if item.before != nil {
                    Text(.photoBefore)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .onLongPressGesture(minimumDuration: 0, maximumDistance: 60, perform: {}, onPressingChanged: { comparing = $0 })
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint(.photoBeforeHint)
                        .accessibilityIdentifier("viewer.compare")
                }
                Spacer()
                if !item.isCurrent {
                    Button(.viewerRestore) {
                        editor.restore(item.state)
                        dismiss()
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(editor.isWorking)
                    .accessibilityIdentifier("viewer.restore")
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .statusBarHidden()
        .task {
            image = await editor.picture(of: item.state, filling: true)
            if let before = item.before { beforeImage = await editor.picture(of: before, filling: true) }
        }
    }
}

/// The photo, fitted to the screen, in the system's zooming scroll view: pinch to zoom, drag to
/// move, double-tap to zoom in and to fit again. Another picture of the same size (Before) takes
/// its place where it is, at the same zoom.
private struct ZoomablePhoto: UIViewRepresentable {
    let image: CGImage

    func makeUIView(context: Context) -> ZoomingView { ZoomingView() }

    func updateUIView(_ view: ZoomingView, context: Context) { view.show(image) }
}

private final class ZoomingView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var laidOut = CGSize.zero

    init() {
        super.init(frame: .zero)
        delegate = self
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        bouncesZoom = true
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        addSubview(imageView)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        accessibilityIdentifier = "viewer.photo"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ image: CGImage) {
        let size = CGSize(width: image.width, height: image.height)
        let sameSize = imageView.image?.size == size
        imageView.image = UIImage(cgImage: image)
        guard !sameSize else { return }
        zoomScale = 1
        imageView.frame = CGRect(origin: .zero, size: size)
        contentSize = size
        fit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != laidOut {
            laidOut = bounds.size
            fit()
        }
    }

    /// The whole photo on screen at the least zoom; eight times that at the most.
    private func fit() {
        guard bounds.width > 0, bounds.height > 0, let size = imageView.image?.size, size.width > 0, size.height > 0 else { return }
        let fitted = min(bounds.width / size.width, bounds.height / size.height)
        let wasFitted = zoomScale <= minimumZoomScale
        minimumZoomScale = fitted
        maximumZoomScale = fitted * 8
        if wasFitted || zoomScale < fitted { zoomScale = fitted }
        center()
    }

    /// Keeps the photo in the middle while it is smaller than the screen.
    private func center() {
        let horizontal = max(0, (bounds.width - imageView.frame.width) / 2)
        let vertical = max(0, (bounds.height - imageView.frame.height) / 2)
        contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }
        let point = tap.location(in: imageView)
        let scale = minimumZoomScale * 3
        let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
        zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
    }
}
