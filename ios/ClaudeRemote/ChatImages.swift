import SwiftUI
import UIKit
import ImageIO

// Pictures in a chat: screenshots and image files the model looked at (under their tool row), pictures it made
// (full width, as part of the reply), and ones you attached. The Mac sends only where to fetch each one and its
// size; the bytes load when the row comes into view and stay in memory while the app runs.

/// Where a chat picture's bytes are on the Mac, and its size in pixels when known.
struct ImageRef: Codable, Hashable {
    var url: String
    var width: Double?
    var height: Double?

    /// Width over height, when the Mac knew the size.
    var aspect: CGFloat? {
        guard let w = width, let h = height, w > 0, h > 0 else { return nil }
        return CGFloat(w / h)
    }
}

/// A picture to show: one on the Mac, or one this phone just sent (still in memory).
enum ChatPicture: Hashable {
    case remote(ImageRef)
    case local(UIImage)

    var aspect: CGFloat? {
        switch self {
        case .remote(let r): r.aspect
        case .local(let i): i.size.height > 0 ? i.size.width / i.size.height : nil
        }
    }
}

// MARK: - Loading

/// Chat pictures in memory: the bytes as downloaded, and decoded copies at the sizes drawn.
/// Thumbnails are decoded small (ImageIO), so a chat full of screenshots stays light.
final class ChatImageStore: @unchecked Sendable {
    static let shared = ChatImageStore()
    private let bytes = NSCache<NSString, NSData>()
    private let decoded = NSCache<NSString, UIImage>()
    private let downloads = Downloads()

    private init() {
        bytes.totalCostLimit = 48 << 20
        decoded.totalCostLimit = 100 << 20
    }

    private func key(_ ref: String, _ px: Int) -> NSString { "\(ref)#\(px)" as NSString }

    /// Already decoded at this size: drawn at once, with no placeholder flash.
    func cached(_ ref: String, px: Int) -> UIImage? { decoded.object(forKey: key(ref, px)) }

    /// The picture at `ref` (a path on the Mac), decoded so its longer side is at most `px` pixels (0: full size).
    func image(_ ref: String, api: API, px: Int) async -> UIImage? {
        if let i = cached(ref, px: px) { return i }
        let data: Data
        if let d = bytes.object(forKey: ref as NSString) {
            data = d as Data
        } else {
            guard let url = URL(string: ref, relativeTo: api.base)?.absoluteURL,
                  let d = await downloads.data(url, token: api.token) else { return nil }
            bytes.setObject(d as NSData, forKey: ref as NSString, cost: d.count)
            data = d
        }
        let img = await Task.detached(priority: .userInitiated) { Self.decode(data, px: px) }.value
        if let img, let cg = img.cgImage { decoded.setObject(img, forKey: key(ref, px), cost: cg.bytesPerRow * cg.height) }
        return img
    }

    private static func decode(_ data: Data, px: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // turned the way it was taken
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: px > 0 ? px : 8192,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Downloads from the Mac: one at a time per picture, four at once at most, so opening a chat full of
/// screenshots doesn't swamp the connection.
private actor Downloads {
    private var running = 0
    private var queue: [CheckedContinuation<Void, Never>] = []
    private var inFlight: [URL: Task<Data?, Never>] = [:]

    func data(_ url: URL, token: String) async -> Data? {
        if let t = inFlight[url] { return await t.value }
        let t = Task { await self.fetch(url, token: token) }
        inFlight[url] = t
        let d = await t.value
        inFlight[url] = nil
        return d
    }

    private func fetch(_ url: URL, token: String) async -> Data? {
        if running < 4 { running += 1 } else { await withCheckedContinuation { queue.append($0) } }
        defer { if queue.isEmpty { running -= 1 } else { queue.removeFirst().resume() } }
        for attempt in 0..<2 {
            var r = URLRequest(url: url, timeoutInterval: 30)
            r.setValue(token, forHTTPHeaderField: "x-token")
            if let (d, resp) = try? await URLSession.shared.data(for: r) {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { return d }
                if (400..<500).contains(status) { return nil }    // gone, or not allowed: trying again won't help
            }
            if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
        }
        return nil
    }
}

// MARK: - Thumbnails

/// One picture, filling `size` (cropped to it, so keep `size` to the picture's shape where that matters).
/// Loads once `load` is true.
struct ChatImageThumb: View {
    let picture: ChatPicture
    let size: CGSize
    var load = true
    var corner: CGFloat = 10
    @Environment(AppModel.self) private var app
    @State private var image: UIImage?
    @State private var failed = false

    init(picture: ChatPicture, size: CGSize, load: Bool = true, corner: CGFloat = 10) {
        self.picture = picture
        self.size = size
        self.load = load
        self.corner = corner
        if case .local(let i) = picture { _image = State(initialValue: i) }
        else if case .remote(let r) = picture { _image = State(initialValue: ChatImageStore.shared.cached(r.url, px: Self.pixels(size))) }
    }

    /// Decoded size for a frame, in steps so frames of about the same size share one copy.
    static func pixels(_ size: CGSize) -> Int {
        let longest = max(size.width, size.height) * 3
        return max(300, Int((longest / 300).rounded(.up)) * 300)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        Color(.secondarySystemFill)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if failed {
                    Image(systemName: "photo").font(.title3).foregroundStyle(.tertiary)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay(shape.stroke(.quaternary))
            .task(id: load) {
                guard load, image == nil, case .remote(let r) = picture, let api = app.api else { return }
                image = await ChatImageStore.shared.image(r.url, api: api, px: Self.pixels(size))
                failed = image == nil
            }
    }
}

/// The pictures a tool step returned, in a row under its row: rounded, their own shape, no taller than `height`.
/// Scrolls sideways when they don't fit. Tap one to see it full screen.
struct ChatImageStrip: View {
    let refs: [ImageRef]
    var height: CGFloat = 150
    var maxWidth: CGFloat = 300
    @State private var visible = false
    @State private var shown: ViewerStart?
    /// Handed to the full-screen viewer: on the Mac it doesn't come along by itself, and opening a picture crashed.
    @Environment(AppModel.self) private var app

    /// Its own shape, no taller than `height` or wider than `maxWidth`, and never larger than its pixels.
    private func size(_ r: ImageRef) -> CGSize {
        let a = r.aspect ?? 4 / 3
        let h = min(height, CGFloat(r.height ?? .infinity)), maxW = min(maxWidth, CGFloat(r.width ?? .infinity))
        let w = min(maxW, max(h * 0.35, h * a))
        return CGSize(width: w, height: min(h, w / a))
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(Array(refs.enumerated()), id: \.offset) { i, r in
                    Button { shown = ViewerStart(index: i) } label: {
                        ChatImageThumb(picture: .remote(r), size: size(r), load: visible)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(refs.count > 1 ? "Picture \(i + 1) of \(refs.count)" : "Picture")
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: refs.map { size($0).height }.max() ?? height)
        // Fetched only once the row is on screen.
        .onScrollVisibilityChange(threshold: 0.01) { if $0 { visible = true } }
        .fullScreenCover(item: $shown) { s in
            ChatImageViewer(pictures: refs.map { .remote($0) }, start: s.index) { shown = nil }.environment(app)
        }
    }
}

/// Pictures you attached, at the right of your message: square, one large or several smaller, three to a row.
struct SentPictures: View {
    let pictures: [ChatPicture]
    @State private var visible = false
    @State private var shown: ViewerStart?
    /// Handed to the full-screen viewer: on the Mac it doesn't come along by itself, and opening a picture crashed.
    @Environment(AppModel.self) private var app

    var body: some View {
        let side: CGFloat = pictures.count == 1 ? 180 : 96
        let rows = stride(from: 0, to: pictures.count, by: 3).map { Array($0..<min($0 + 3, pictures.count)) }
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(row, id: \.self) { i in
                        Button { shown = ViewerStart(index: i) } label: {
                            ChatImageThumb(picture: pictures[i], size: CGSize(width: side, height: side), load: visible, corner: 14)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Photo")
                    }
                }
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { if $0 { visible = true } }
        .fullScreenCover(item: $shown) { s in ChatImageViewer(pictures: pictures, start: s.index) { shown = nil }.environment(app) }
    }
}

/// Pictures a model made: full width, their own shape, as part of its reply.
struct MadePictures: View {
    let refs: [ImageRef]
    @State private var visible = false
    @State private var shown: ViewerStart?
    /// Handed to the full-screen viewer: on the Mac it doesn't come along by itself, and opening a picture crashed.
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(refs.enumerated()), id: \.offset) { i, r in
                let a = r.aspect ?? 1
                Button { shown = ViewerStart(index: i) } label: {
                    // As wide as the reply, and no taller than 560 points.
                    Color.clear
                        .aspectRatio(a, contentMode: .fit)
                        .frame(maxWidth: 560 * a, alignment: .leading)
                        .overlay {
                            GeometryReader { g in
                                ChatImageThumb(picture: .remote(r), size: g.size, load: visible, corner: 12)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Picture")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onScrollVisibilityChange(threshold: 0.01) { if $0 { visible = true } }
        .fullScreenCover(item: $shown) { s in ChatImageViewer(pictures: refs.map { .remote($0) }, start: s.index) { shown = nil }.environment(app) }
    }
}

struct ViewerStart: Identifiable {
    let index: Int
    var id: Int { index }
}

// MARK: - Full screen

/// A chat's pictures full screen: swipe between them, pinch or double-tap to zoom, share, and drag one down to put
/// them away (as in Photos and Messages).
struct ChatImageViewer: View {
    let pictures: [ChatPicture]
    @State private var index: Int
    @State private var loaded: [Int: UIImage] = [:]
    @State private var failed: Set<Int> = []
    /// How far the picture has been dragged to put it away, and the point of it under the finger.
    @State private var pull: CGSize = .zero
    @State private var pullAnchor: UnitPoint = .center
    /// Let go far enough down: on its way off the screen.
    @State private var closing = false
    @State private var height: CGFloat = 800
    @Environment(AppModel.self) private var app
    /// Puts the picture away (asking the system to dismiss it does nothing on the Mac).
    private let close: () -> Void

    init(pictures: [ChatPicture], start: Int, close: @escaping () -> Void) {
        self.pictures = pictures
        self.close = close
        _index = State(initialValue: min(max(0, start), max(0, pictures.count - 1)))
    }

    /// 0 at rest, 1 once the picture is dragged far enough down that the chat shows through completely.
    private var fade: CGFloat { closing ? 1 : min(1, max(0, pull.height) / 300) }

    var body: some View {
        TabView(selection: $index) {
            ForEach(pictures.indices, id: \.self) { i in
                ZoomableImage(image: loaded[i], onPull: pulled, onLetGo: letGo)
                    .overlay {
                        if loaded[i] == nil {
                            if failed.contains(i) {
                                Label("Couldn't load this picture", systemImage: "photo").foregroundStyle(.secondary)
                            } else {
                                ProgressView().tint(.white)
                            }
                        }
                    }
                    // Follows the finger, a little smaller the further down it goes.
                    .scaleEffect(i == index ? 1 - 0.25 * fade : 1, anchor: pullAnchor)
                    .offset(i == index ? pull : .zero)
                    .tag(i)
                    .task { await load(i) }
            }
        }
        .tabViewStyle(.page(indexDisplayMode: pictures.count > 1 ? .always : .never))
        .background(Color.black.opacity(1 - fade).ignoresSafeArea())
        .ignoresSafeArea()
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .overlay(alignment: .top) {
            HStack {
                Button { close() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(.regularMaterial, in: Circle())
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
                Spacer()
                if let img = loaded[index] {
                    ShareLink(item: Image(uiImage: img), preview: SharePreview("Picture", image: Image(uiImage: img))) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 38, height: 38)
                            .background(.regularMaterial, in: Circle())
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Share")
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            // Out of the way as soon as the picture is dragged.
            .opacity(1 - min(1, fade * 3))
        }
        .allowsHitTesting(!closing)
        // The chat shows through as the black fades.
        .presentationBackground(.clear)
        .environment(\.colorScheme, .dark)
    }

    /// The picture is being dragged (it isn't zoomed in): it follows the finger.
    private func pulled(_ moved: CGSize, _ anchor: UnitPoint) {
        guard !closing else { return }
        pullAnchor = anchor
        pull = moved
    }

    /// Let go far enough down, or flicked down, the picture goes off the bottom and the viewer closes;
    /// otherwise it springs back.
    private func letGo(_ moved: CGSize, _ speed: CGSize) {
        guard !closing else { return }
        guard speed.height > 700 || (moved.height > 110 && speed.height > -300) else {
            withAnimation(.snappy(duration: 0.3)) { pull = .zero }
            return
        }
        let duration = min(0.28, max(0.12, Double((height - moved.height) / max(speed.height, 1500))))
        withAnimation(.easeOut(duration: duration)) {
            closing = true
            pull = CGSize(width: moved.width, height: height)
        } completion: {
            // Already off the screen: no slide down as well.
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { close() }
        }
    }

    private func load(_ i: Int) async {
        guard loaded[i] == nil, pictures.indices.contains(i) else { return }
        switch pictures[i] {
        case .local(let img):
            loaded[i] = img
        case .remote(let r):
            guard let api = app.api else { failed.insert(i); return }
            // Full size for zooming, short of anything huge.
            if let img = await ChatImageStore.shared.image(r.url, api: api, px: 4096) { loaded[i] = img } else { failed.insert(i) }
        }
    }
}

/// A picture that fits the screen and zooms with a pinch or a double tap (UIKit's scroll view does this best).
/// While it isn't zoomed in, dragging it down tells `onPull` how far it has moved (and the point of it held, 0–1
/// across), and letting go tells `onLetGo` how far and how fast (points a second).
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage?
    var onPull: (CGSize, UnitPoint) -> Void = { _, _ in }
    var onLetGo: (CGSize, CGSize) -> Void = { _, _ in }

    func makeUIView(context: Context) -> ZoomingImageView { ZoomingImageView() }
    func updateUIView(_ view: ZoomingImageView, context: Context) {
        view.show(image)
        view.onPull = onPull
        view.onLetGo = onLetGo
    }
}

final class ZoomingImageView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var laidOut: CGSize = .zero
    var onPull: (CGSize, UnitPoint) -> Void = { _, _ in }
    var onLetGo: (CGSize, CGSize) -> Void = { _, _ in }
    /// One finger dragging the picture down, to put it away.
    private let pull = UIPanGestureRecognizer()
    private let pullRules = PullRules()
    private var pullAnchor = UnitPoint.center

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 6
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
        pull.addTarget(self, action: #selector(pulled(_:)))
        pull.maximumNumberOfTouches = 1
        pull.delegate = pullRules
        addGestureRecognizer(pull)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The drag to put the picture away starts only while it isn't zoomed in (zoomed, a drag moves around it),
    /// and only downwards (sideways goes to the next picture).
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pull else { return super.gestureRecognizerShouldBegin(g) }
        guard zoomScale <= minimumZoomScale + 0.01, !isZooming, !isZoomBouncing else { return false }
        let t = pull.translation(in: self)
        return t.y > abs(t.x)
    }

    @objc private func pulled(_ g: UIPanGestureRecognizer) {
        // Measured on the window: this view moves with the finger.
        let t = g.translation(in: nil), v = g.velocity(in: nil)
        switch g.state {
        case .began:
            let p = g.location(in: nil), f = convert(bounds, to: nil)
            pullAnchor = f.width > 0 && f.height > 0
                ? UnitPoint(x: (p.x - t.x - f.minX) / f.width, y: (p.y - t.y - f.minY) / f.height) : .center
            onPull(CGSize(width: t.x, height: t.y), pullAnchor)
        case .changed:
            onPull(CGSize(width: t.x, height: t.y), pullAnchor)
        case .ended:
            onLetGo(CGSize(width: t.x, height: t.y), CGSize(width: v.x, height: v.y))
        case .cancelled, .failed:
            onLetGo(.zero, .zero)   // springs back
        default:
            break
        }
    }

    func show(_ image: UIImage?) {
        guard imageView.image !== image else { return }
        imageView.image = image
        laidOut = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOut, let img = imageView.image, img.size.width > 0, img.size.height > 0 else { return }
        laidOut = bounds.size
        // Fit the picture to the screen at zoom 1.
        zoomScale = 1
        let s = min(bounds.width / img.size.width, bounds.height / img.size.height)
        let fit = CGSize(width: img.size.width * s, height: img.size.height * s)
        imageView.frame = CGRect(origin: .zero, size: fit)
        contentSize = fit
        center()
    }

    /// Keeps the picture in the middle while it's smaller than the screen.
    private func center() {
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        if zoomScale > 1.01 {
            setZoomScale(1, animated: true)
        } else {
            let p = g.location(in: imageView)
            let scale: CGFloat = 2.5
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }
}

/// The drag that puts a picture away goes first: the pages around it wait to see whether a drag is one before
/// they turn, and the picture's own scrolling carries on alongside it.
private final class PullRules: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard let mine = g.view, let theirs = other.view, theirs !== mine, other is UIPanGestureRecognizer else { return false }
        return mine.isDescendant(of: theirs)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === (g.view as? UIScrollView)?.panGestureRecognizer
    }
}
