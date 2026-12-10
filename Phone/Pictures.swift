import ImageIO
import Link
import SwiftUI
import UIKit

/// A thread's pictures as the screen draws them, decoded from the bytes in `ThreadTalk` and kept
/// here, in memory, for as long as the thread is on screen; and the one open full screen.
@MainActor
@Observable
final class Pictures {
    var open: TalkPicture?
    @ObservationIgnored private var decoded: [String: UIImage] = [:]

    /// The widest a picture is decoded for its row: the column at the phone's scale.
    private nonisolated static let rowPixels = 1_200

    func image(_ id: String, full: Bool) -> UIImage? {
        decoded[full ? "\(id) full" : id]
    }

    /// Decoded off the main thread, once.
    func decode(_ id: String, _ data: Data, full: Bool) async -> UIImage? {
        let key = full ? "\(id) full" : id
        if let image = decoded[key] { return image }
        let image = await Task.detached(priority: .userInitiated) { Self.decode(data, largest: full ? nil : Self.rowPixels) }.value
        decoded[key] = image
        return image
    }

    private nonisolated static func decode(_ data: Data, largest: Int?) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        options[kCGImageSourceThumbnailMaxPixelSize] = largest ?? TalkPicture.edge
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }
}

extension EnvironmentValues {
    @Entry var pictures: Pictures?
    /// Where an open picture grows from and shrinks back to.
    @Entry var pictureSpace: Namespace.ID?
}

/// One picture in a row, at its own shape before its bytes come, so the row never jumps. A tap
/// opens it full screen.
struct PictureTile: View {
    @Environment(PhoneClient.self) private var store
    @Environment(\.pictures) private var pictures
    @Environment(\.pictureSpace) private var space
    let picture: TalkPicture
    @State private var image: UIImage?

    var body: some View {
        let bytes = store.talk?.pictures[picture.id]
        // The card only until the picture is in, so a drawing's clear ground stays clear.
        (image == nil ? Ink.card : Color.clear)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                }
            }
            .clipShape(.rect(cornerRadius: 10, style: .continuous))
            .contentShape(.rect)
            .modifier(Source(id: picture.id, space: space))
            .onTapGesture { if image != nil { pictures?.open = picture } }
            .accessibilityLabel("Picture")
            .accessibilityAddTraits(.isButton)
            .task(id: bytes != nil) {
                guard let bytes, let pictures else { return }
                let decoded = await pictures.decode(picture.id, bytes, full: false)
                withAnimation(.easeOut(duration: 0.2)) { image = decoded }
            }
            .onAppear { image = image ?? pictures?.image(picture.id, full: false) }
    }

    private struct Source: ViewModifier {
        let id: String
        let space: Namespace.ID?

        func body(content: Content) -> some View {
            if let space { content.matchedTransitionSource(id: id, in: space) } else { content }
        }
    }
}

/// A run's pictures, or a drawing: one at the column's width, no wider than half its pixels, as a
/// picture taken at 2x is on the Mac, and no taller than most of a screen; several in a row that
/// moves sideways.
struct PictureRow: View {
    let pictures: [TalkPicture]

    private static let tallest: CGFloat = 460
    private static let rowHeight: CGFloat = 180

    var body: some View {
        if pictures.count == 1, let picture = pictures.first {
            PictureTile(picture: picture)
                .aspectRatio(picture.aspect, contentMode: .fit)
                .frame(maxWidth: min(CGFloat(picture.width) / 2, Self.tallest * picture.aspect))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(pictures) { picture in
                        PictureTile(picture: picture)
                            .frame(width: min(Self.rowHeight * picture.aspect, 300), height: Self.rowHeight)
                    }
                }
            }
            .scrollIndicators(.never)
            .scrollClipDisabled()
        }
    }
}

/// A picture full screen, on black: a pinch zooms it, a double tap goes between fitted and its
/// own pixels, a swipe down or the close button puts it back in its row.
struct PictureViewer: View {
    @Environment(PhoneClient.self) private var store
    @Environment(\.pictures) private var pictures
    @Environment(\.dismiss) private var dismiss
    let picture: TalkPicture
    @State private var image: UIImage?

    var body: some View {
        NavigationStack {
            Group {
                if let image {
                    ZoomingPicture(image: image)
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .ignoresSafeArea()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .task {
            guard let bytes = store.talk?.pictures[picture.id], let pictures else { return }
            image = pictures.image(picture.id, full: false)
            image = await pictures.decode(picture.id, bytes, full: true)
        }
    }
}

/// UIKit's own zooming scroll view around the picture, which SwiftUI has no control for.
struct ZoomingPicture: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> PictureScroll {
        let view = PictureScroll(image)
#if DEBUG
        // Screens+Talk.swift's `-Zoom`: its own pixels at its middle, as a double tap there would.
        if CommandLine.arguments.contains("-Zoom") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                view.zoom(to: 1, at: CGPoint(x: view.picture.bounds.midX, y: view.picture.bounds.midY * 0.6))
            }
        }
#endif
        return view
    }

    func updateUIView(_ view: PictureScroll, context: Context) {
        if view.picture.image !== image { view.show(image) }
    }
}

final class PictureScroll: UIScrollView, UIScrollViewDelegate {
    let picture = UIImageView()
    /// Fitted to the screen as it's laid out, until it's zoomed.
    private var fitting = true

    init(_ image: UIImage) {
        super.init(frame: .zero)
        delegate = self
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        addSubview(picture)
        let double = UITapGestureRecognizer(target: self, action: #selector(toggle(_:)))
        double.numberOfTapsRequired = 2
        addGestureRecognizer(double)
        show(image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// At zoom 1 a pixel of the picture is a pixel of the screen.
    func show(_ image: UIImage) {
        zoomScale = 1
        picture.image = image
        let scale = window?.screen.scale ?? 3
        picture.frame = CGRect(x: 0, y: 0, width: image.size.width * image.scale / scale, height: image.size.height * image.scale / scale)
        contentSize = picture.frame.size
        fitting = true
        setNeedsLayout()
    }

    /// The whole picture on screen, never drawn past a pixel of it to a point.
    private var fit: CGFloat {
        let size = picture.bounds.size
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        return min(window?.screen.scale ?? 3, bounds.width / size.width, bounds.height / size.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        minimumZoomScale = min(fit, 1)
        maximumZoomScale = max(fit * 4, 3)
        if fitting, abs(zoomScale - fit) > 0.001 { zoomScale = fit }
        center()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        center()
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        fitting = false
    }

    /// Smaller than the screen, it stays in its middle.
    private func center() {
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    /// Fitted to its own pixels where it's tapped, a small one to more than fitted; zoomed back to fitted.
    @objc func toggle(_ tap: UITapGestureRecognizer) {
        guard abs(zoomScale - fit) < 0.01 else {
            fitting = true
            setZoomScale(fit, animated: true)
            return
        }
        zoom(to: fit < 0.9 ? 1 : fit * 2.5, at: tap.location(in: picture))
    }

    func zoom(to level: CGFloat, at point: CGPoint) {
        fitting = false
        let size = CGSize(width: bounds.width / level, height: bounds.height / level)
        zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
    }
}
