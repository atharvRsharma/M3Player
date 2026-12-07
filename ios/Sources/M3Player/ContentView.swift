import SwiftUI
import UniformTypeIdentifiers

private let accent = Color(red: 0, green: 0.667, blue: 1)   // same #00aaff selection border as desktop

struct ContentView: View {
    @StateObject private var lib = Library()
    @State private var importing = false
    @State private var linkAlert = false
    @State private var linkText = ""

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                GridView(lib: lib, onAdd: { importing = true })
                BottomBar(lib: lib, onAdd: { importing = true }, onLink: { linkAlert = true })
            }

            if let item = lib.fullscreenItem {
                FullscreenView(item: item, lib: lib)
                    .transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(lib.fullscreenID != nil)
        .animation(.easeInOut(duration: 0.15), value: lib.fullscreenID)
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.item, .folder],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { lib.add(urls) }
        }
        .alert("Open link", isPresented: $linkAlert) {
            TextField("https://…", text: $linkText)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .autocorrectionDisabled(true)
            Button("Open") { lib.addLink(linkText); linkText = "" }
            Button("Cancel", role: .cancel) { linkText = "" }
        } message: {
            Text("Direct video / audio / m3u8 URL. yt-dlp isn't available on iOS.")
        }
        .onOpenURL { lib.add([$0]) }
    }
}

// MARK: - Grid

struct GridView: View {
    @ObservedObject var lib: Library
    let onAdd: () -> Void

    var body: some View {
        GeometryReader { geo in content(geo.size) }
    }

    /// Same sqrt layout as rebuildGrid() on desktop; rows and columns swap on a portrait screen.
    private func content(_ size: CGSize) -> AnyView {
        let n = lib.items.count
        if n == 0 {
            return AnyView(
                VStack(spacing: 14) {
                    Image(systemName: "square.grid.2x2").font(.system(size: 44))
                    Text("Open a few files and they tile here").font(.callout)
                    Button("Add files", action: onAdd).buttonStyle(.bordered)
                }
                .foregroundColor(.gray)
                .frame(width: size.width, height: size.height)
            )
        }

        var cols = Int(ceil(sqrt(Double(n))))
        var rows = Int(ceil(Double(n) / Double(cols)))
        if size.height > size.width { swap(&rows, &cols) }
        let width = cols
        let chunks: [[MediaItem]] = stride(from: 0, to: n, by: width).map {
            Array(lib.items[$0..<min($0 + width, n)])
        }

        return AnyView(
            VStack(spacing: 2) {
                ForEach(Array(chunks.enumerated()), id: \.offset) { pair in
                    HStack(spacing: 2) {
                        ForEach(pair.element) { item in
                            TileView(item: item, lib: lib)
                        }
                        ForEach(0..<(width - pair.element.count), id: \.self) { _ in
                            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            }
        )
    }
}

struct TileView: View {
    @ObservedObject var item: MediaItem
    @ObservedObject var lib: Library

    var body: some View {
        ZStack {
            Color(white: 0.07)
            SlotContent(item: item, controls: false)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(
            Rectangle().strokeBorder(lib.selected.contains(item.id) ? accent : Color.clear, lineWidth: 3)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { lib.fullscreenID = item.id }       // double-tap = fullscreen
        .onTapGesture { lib.toggle(item.id) }                        // tap = select (multi)
        .contextMenu {
            Button { lib.fullscreenID = item.id } label: { Label("Fullscreen", systemImage: "arrow.up.left.and.arrow.down.right") }
            if let box = item.player {
                Button { box.toggle() } label: { Label(box.isPlaying ? "Pause" : "Play", systemImage: "playpause") }
                Button { box.muted.toggle() } label: { Label(box.muted ? "Unmute" : "Mute", systemImage: "speaker.slash") }
            }
            Button(role: .destructive) { lib.remove([item.id]) } label: { Label("Remove", systemImage: "trash") }
        }
    }
}

// MARK: - Bottom bar (the desktop toolbar + keyboard shortcuts, as buttons)

struct BottomBar: View {
    @ObservedObject var lib: Library
    let onAdd: () -> Void
    let onLink: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            item("folder", onAdd)
            item("link", onLink)
            item("checkmark.circle", lib.selectAll).keyboardShortcut("a", modifiers: .command)
            Divider().frame(height: 22)
            item("playpause.fill", lib.playPause).keyboardShortcut(.space, modifiers: [])
            item("arrow.counterclockwise", lib.replay).keyboardShortcut("r", modifiers: [])
            item("speaker.slash.fill", lib.mute).keyboardShortcut("m", modifiers: [])
            item("arrow.up.left.and.arrow.down.right", lib.toggleFullscreen).keyboardShortcut("f", modifiers: [])
            item("trash", lib.removeSelected).keyboardShortcut(.delete, modifiers: [])
        }
        .padding(.vertical, 6)
        .background(Color(white: 0.1))
        .foregroundColor(.white)
    }

    private func item(_ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.title3).frame(maxWidth: .infinity, minHeight: 36)
        }
    }
}

// MARK: - Fullscreen

struct FullscreenView: View {
    @ObservedObject var item: MediaItem
    @ObservedObject var lib: Library
    @State private var showControls = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            SlotContent(item: item, controls: true)
                .onTapGesture { if item.kind == .video { showControls.toggle() } }

            VStack {
                HStack {
                    Button { lib.fullscreenID = nil } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 28))
                            .foregroundColor(Color.white.opacity(0.85))
                    }
                    .keyboardShortcut(.escape, modifiers: [])
                    Spacer()
                }
                .padding(8)
                Spacer()
            }

            if let box = item.player, showControls || item.kind == .audio {
                VStack {
                    Spacer()
                    Transport(box: box)
                }
            }
        }
    }
}

struct Transport: View {
    @ObservedObject var box: PlayerBox
    @State private var scrubbing = false
    @State private var scrubTime: Double = 0
    @State private var pickSub = false

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(fmt(scrubbing ? scrubTime : box.time)).font(.caption.monospacedDigit())
                Slider(
                    value: Binding(get: { scrubbing ? scrubTime : box.time }, set: { scrubTime = $0 }),
                    in: 0...max(box.duration, 1),
                    onEditingChanged: { editing in
                        if editing { scrubTime = box.time; scrubbing = true }
                        else { box.seek(to: scrubTime); scrubbing = false }
                    })
                Text(fmt(box.duration)).font(.caption.monospacedDigit())
            }

            HStack(spacing: 26) {
                Button { box.skip(-5) } label: { Image(systemName: "gobackward.5") }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button { box.toggle() } label: {
                    Image(systemName: box.isPlaying ? "pause.fill" : "play.fill").font(.title)
                }
                Button { box.skip(5) } label: { Image(systemName: "goforward.5") }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Button { box.replay() } label: { Image(systemName: "arrow.counterclockwise") }
                Button { box.muted.toggle() } label: {
                    Image(systemName: box.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                if !box.isAudio { tracksMenu }
            }
            .font(.title3)

            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").font(.caption)
                Slider(value: Binding(get: { Double(box.volume) }, set: { box.volume = Float($0) }), in: 0...1)
            }
            .frame(maxWidth: 280)
        }
        .foregroundColor(.white)
        .padding(12)
        .background(Color.black.opacity(0.7))
        .fileImporter(isPresented: $pickSub,
                      allowedContentTypes: [UTType(filenameExtension: "srt") ?? .plainText, .plainText, .item],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let u = urls.first { box.loadSRT(u) }
        }
    }

    private var tracksMenu: some View {
        Menu {
            if !box.audioOptions.isEmpty {
                Menu("Audio") {
                    ForEach(box.audioOptions, id: \.self) { o in
                        row(o.displayName, box.selectedAudio == o) { box.select(audio: o) }
                    }
                }
            }
            Menu("Subtitles") {
                row("Off", box.selectedSub == nil && box.externalSubName == nil) {
                    box.select(sub: nil); box.clearExternal()
                }
                ForEach(box.subOptions, id: \.self) { o in
                    row(o.displayName, box.selectedSub == o) { box.select(sub: o) }
                }
                if let name = box.externalSubName { row(name, true) {} }
                Button("Load .srt…") { pickSub = true }
            }
        } label: {
            Image(systemName: "captions.bubble")
        }
    }

    @ViewBuilder
    private func row(_ title: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if on { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let t = Int(s)
        let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}
