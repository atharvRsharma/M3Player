import SwiftUI
import AVFoundation
import AVKit
import PDFKit
import ImageIO

// MARK: - Dispatcher

/// One tile's content. `controls == false` is the grid tile (read-only), `true` is fullscreen.
struct SlotContent: View {
    @ObservedObject var item: MediaItem
    let controls: Bool

    var body: some View {
        switch item.kind {
        case .video:
            if let b = item.player { VideoSlotView(box: b, controls: controls) }
        case .audio:
            if let b = item.player { AudioSlotView(box: b, controls: controls) }
        case .image:
            ImageSlotView(item: item, controls: controls)
        case .pdf:
            if controls { PDFFullView(url: item.url) } else { PDFTileView(url: item.url) }
        case .comic:
            ComicSlotView(item: item, controls: controls)
        case .unsupported:
            UnsupportedView(item: item)
        }
    }
}

struct UnsupportedView: View {
    let item: MediaItem
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle").font(.title2)
            Text(item.title).font(.caption).lineLimit(2)
            Text("not supported on iOS").font(.caption2)
        }
        .foregroundColor(.gray)
        .padding(6)
    }
}

struct PlayBadge: View {
    @ObservedObject var box: PlayerBox
    var body: some View {
        VStack {
            Spacer()
            HStack {
                Image(systemName: box.isPlaying ? "pause.fill" : "play.fill")
                    .font(.caption)
                    .padding(5)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Circle())
                Spacer()
            }
        }
        .padding(4)
        .foregroundColor(.white)
    }
}

// MARK: - Video

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var allowsPiP = false

    final class PlayerUIView: UIView, AVPictureInPictureControllerDelegate {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private static var active: PlayerUIView?
        private var pip: AVPictureInPictureController?
        private var observation: NSKeyValueObservation?

        func addPiPControl() {
            guard AVPictureInPictureController.isPictureInPictureSupported(),
                  let pip = AVPictureInPictureController(playerLayer: playerLayer) else { return }
            self.pip = pip
            pip.delegate = self
            let button = UIButton(type: .system)
            button.setImage(UIImage(systemName: "pip.enter"), for: .normal)
            button.tintColor = .white
            button.backgroundColor = UIColor.black.withAlphaComponent(0.5)
            button.layer.cornerRadius = 8
            button.accessibilityLabel = "Picture in Picture"
            button.addAction(UIAction { [weak pip] _ in pip?.startPictureInPicture() }, for: .touchUpInside)
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
            NSLayoutConstraint.activate([
                button.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 8),
                button.centerXAnchor.constraint(equalTo: centerXAnchor),
                button.widthAnchor.constraint(equalToConstant: 48),
                button.heightAnchor.constraint(equalToConstant: 44)
            ])
            observation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak button] pip, _ in
                DispatchQueue.main.async { button?.isEnabled = pip.isPictureInPicturePossible }
            }
        }
        func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) { Self.active = self }
        func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
            if Self.active === self { Self.active = nil }
        }
    }

    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        v.backgroundColor = .black
        if allowsPiP { v.addPiPControl() }
        return v
    }

    func updateUIView(_ v: PlayerUIView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }
}

struct VideoSlotView: View {
    @ObservedObject var box: PlayerBox
    let controls: Bool

    var body: some View {
        ZStack {
            if let playback = box.container {
                ContainerVideoView(playback: playback, detail: controls)
            } else { PlayerLayerView(player: box.player, allowsPiP: controls) }
            if let t = box.subtitleText {
                VStack {
                    Spacer()
                    Text(t)
                        .font(.system(size: controls ? 20 : 11))
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white)
                        .padding(4)
                        .background(Color.black.opacity(0.5))
                        .padding(.bottom, controls ? 130 : 6)
                }
            }
            if box.failed {
                Text("Can't play this file").font(.caption).foregroundColor(.gray)
            }
            if !controls { PlayBadge(box: box) }
        }
    }
}

// MARK: - Audio

struct SlotAudioPiP: View {
    @ObservedObject var box: PlayerBox
    var body: some View {
        AudioPiPButton(player: box.player, title: box.title, artwork: box.cover)
            .frame(width: 44, height: 44)
    }
}

struct AudioSlotView: View {
    @ObservedObject var box: PlayerBox
    let controls: Bool

    var body: some View {
        GeometryReader { g in
            VStack(spacing: controls ? 12 : 4) {
                if let c = box.cover {
                    Image(uiImage: c).resizable().scaledToFit()
                        .frame(maxHeight: g.size.height * (controls ? 0.4 : 0.55))
                        .cornerRadius(controls ? 8 : 4)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: controls ? 72 : 28)).foregroundColor(.gray)
                }
                Text(box.title)
                    .font(controls ? .title2 : .caption).bold()
                    .lineLimit(2).multilineTextAlignment(.center)
                if !box.artist.isEmpty {
                    Text(box.artist).font(controls ? .body : .caption2)
                        .foregroundColor(.gray).lineLimit(1)
                }
                if controls && !box.lyrics.isEmpty {
                    ScrollView {
                        Text(box.lyrics).font(.callout).multilineTextAlignment(.center).padding(.horizontal)
                    }
                    .frame(maxHeight: g.size.height * 0.28)
                }
                if box.failed { Text("Can't play this file").font(.caption).foregroundColor(.gray) }
            }
            .foregroundColor(.white)
            .padding(.bottom, controls ? 150 : 0)
            .frame(width: g.size.width, height: g.size.height)
            .overlay(Group { if !controls { PlayBadge(box: box) } })
        }
    }
}

// MARK: - Image

func loadDownsampled(_ url: URL, maxPixel: Int) -> UIImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    return UIImage(cgImage: cg)
}

struct ZoomedKey: PreferenceKey {
    static var defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// Pinch to zoom, drag to pan, double-tap to reset (desktop: drag to pan, +/- to zoom).
struct ZoomableImage: View {
    let image: UIImage
    let interactive: Bool

    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero

    private var pinch: some Gesture {
        MagnificationGesture()
            .onChanged { scale = min(max(base * $0, 0.25), 8) }
            .onEnded { _ in base = scale; if scale <= 1.01 { offset = .zero; baseOffset = .zero } }
    }

    private var drag: some Gesture {
        DragGesture()
            .onChanged { guard scale > 1.01 else { return }; offset = CGSize(width: baseOffset.width + $0.translation.width,
                                         height: baseOffset.height + $0.translation.height) }
            .onEnded { _ in baseOffset = offset }
    }

    var body: some View {
        Image(uiImage: image)
            .resizable().scaledToFit()
            .scaleEffect(scale)
            .offset(offset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .gesture(drag.simultaneously(with: pinch), including: interactive ? .all : .none)
            .onTapGesture(count: 2) {
                if interactive { scale = 1; base = 1; offset = .zero; baseOffset = .zero }
            }
            .preference(key: ZoomedKey.self, value: scale > 1.01)
    }
}

struct ImageSlotView: View {
    @ObservedObject var item: MediaItem
    let controls: Bool
    @EnvironmentObject private var lib: Library
    @State private var editing = false
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                ZoomableImage(image: image, interactive: controls)
            } else if failed {
                Text("Can't open image").font(.caption).foregroundColor(.gray)
            } else {
                ProgressView()
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if controls, image != nil {
                Button { editing = true } label: { Label("Edit Image", systemImage: "slider.horizontal.3") }
                    .padding(10).background(.black.opacity(0.65), in: Capsule()).padding()
            }
        }
        .sheet(isPresented: $editing) {
            ImageEditor(source: .file(item.url)) { saved in
                if case .file(let url) = saved { lib.addFiles([(url, .image)]) }
            }
        }
        .task(id: item.id) {
            let u = item.url
            let img = await Task.detached(priority: .userInitiated) { loadDownsampled(u, maxPixel: 4096) }.value
            image = img
            failed = (img == nil)
        }
    }
}

// MARK: - Comic (.cbz)

struct ComicSlotView: View {
    @ObservedObject var item: MediaItem
    let controls: Bool
    @Environment(\.pageActive) private var active
    @State private var book: ComicBook?
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                ZoomableImage(image: image, interactive: controls).id(item.page)
            } else if failed {
                Text("Can't open comic").font(.caption).foregroundColor(.gray)
            } else {
                ProgressView()
            }
            if controls, let book {
                VStack {
                    Spacer()
                    HStack(spacing: 24) {
                        Button { go(-1, book) } label: { Image(systemName: "chevron.left") }
                            .keyboardShortcut(shortcut(.leftArrow, active))
                        Text("\(item.page + 1) / \(book.pages.count)").font(.callout.monospacedDigit())
                        Button { go(1, book) } label: { Image(systemName: "chevron.right") }
                            .keyboardShortcut(shortcut(.rightArrow, active))
                    }
                    .font(.title3)
                    .foregroundColor(.white)
                    .padding(10)
                    .background(Color.black.opacity(0.6))
                    .cornerRadius(10)
                    .padding(.bottom, 12)
                }
            }
        }
        .task(id: item.id) {
            let u = item.url
            let b = await Task.detached(priority: .userInitiated) { ComicBook(url: u) }.value
            book = b
            if b == nil { failed = true } else { await show() }
        }
        .onChange(of: item.page) { _ in Task { await show() } }
    }

    private func go(_ d: Int, _ b: ComicBook) {
        let n = item.page + d
        if n >= 0 && n < b.pages.count { item.page = n }
    }

    private func show() async {
        guard let b = book else { return }
        let p = item.page
        let img = await Task.detached(priority: .userInitiated) { b.image(p) }.value
        image = img
    }
}

// MARK: - PDF

struct PDFTileView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.document = PDFDocument(url: url)
        v.autoScales = true
        v.displayMode = .singlePage
        v.backgroundColor = .black
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ v: PDFView, context: Context) {}
}

final class PDFController: ObservableObject {
    let view = PDFView()
    @Published var count = 0
    @Published var current = 0
    private var results: [PDFSelection] = []

    init() {
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .black
    }

    func load(_ url: URL) {
        if view.document == nil { view.document = PDFDocument(url: url) }
    }

    func search(_ q: String) {
        guard let doc = view.document, !q.isEmpty else {
            results = []; count = 0; view.highlightedSelections = nil; return
        }
        results = doc.findString(q, withOptions: .caseInsensitive)
        for r in results { r.color = .yellow }
        view.highlightedSelections = results
        count = results.count
        current = 0
        jump()
    }

    func step(_ d: Int) {
        guard !results.isEmpty else { return }
        current = (current + d + results.count) % results.count
        jump()
    }

    private func jump() {
        guard results.indices.contains(current) else { return }
        let s = results[current]
        view.setCurrentSelection(s, animate: true)
        view.go(to: s)
    }
}

struct PDFHost: UIViewRepresentable {
    let view: PDFView
    func makeUIView(context: Context) -> PDFView { view }
    func updateUIView(_ v: PDFView, context: Context) {}
}

struct PDFThumbs: UIViewRepresentable {
    let view: PDFView
    func makeUIView(context: Context) -> PDFThumbnailView {
        let t = PDFThumbnailView()
        t.pdfView = view
        t.thumbnailSize = CGSize(width: 70, height: 100)
        t.layoutMode = .vertical
        t.backgroundColor = .black
        return t
    }
    func updateUIView(_ v: PDFThumbnailView, context: Context) {}
}

struct PDFFullView: View {
    let url: URL
    @StateObject private var ctl = PDFController()
    @State private var sidebar = false
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Spacer().frame(width: 40)            // the close button sits here
                Button { sidebar.toggle() } label: { Image(systemName: "sidebar.left") }
                TextField("Find", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.search)
                    .onSubmit { ctl.search(query) }
                if ctl.count > 0 {
                    Text("\(ctl.current + 1)/\(ctl.count)").font(.caption.monospacedDigit())
                    Button { ctl.step(-1) } label: { Image(systemName: "chevron.up") }
                    Button { ctl.step(1) } label: { Image(systemName: "chevron.down") }
                }
            }
            .foregroundColor(.white)
            .padding(8)
            .background(Color.black.opacity(0.85))

            HStack(spacing: 0) {
                if sidebar { PDFThumbs(view: ctl.view).frame(width: 96) }
                PDFHost(view: ctl.view)
            }
        }
        .onAppear { ctl.load(url) }
    }
}
