import SwiftUI
import AVKit
import UniformTypeIdentifiers

private let accent = Color(red: 0, green: 0.667, blue: 1)  // same #00aaff selection border as desktop

/// The Slots tab: the tiled grid (top level, or the inside of an open group) + its control bar.
/// (Tabs, fullscreen and the library browsers live in RootView.)
struct ContentView: View {
    @ObservedObject var lib: Library
    @State private var importing = false
    @State private var linkAlert = false
    @State private var linkText = ""

    var body: some View {
        VStack(spacing: 0) {
            GroupHeader(lib: lib)
            GridView(lib: lib, onAdd: { importing = true })
            BottomBar(lib: lib, onAdd: { importing = true }, onLink: { linkAlert = true })
        }
        .background(Color.black)
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [.item, .folder],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result { lib.add(urls) }
        }
        .alert("Open link", isPresented: $linkAlert) {
            TextField("https://…", text: $linkText)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .autocorrectionDisabled(true)
            Button("Open") {
                lib.addLink(linkText)
                linkText = ""
            }
            Button("Cancel", role: .cancel) { linkText = "" }
        } message: {
            Text("Direct video / audio / m3u8 URL. yt-dlp isn't available on iOS.")
        }
    }
}

// MARK: - Group header (only while a group is open)

struct GroupHeader: View {
    @ObservedObject var lib: Library
    @State private var renaming = false
    @State private var name = ""

    var body: some View {
        if let g = lib.currentGroup {
            HStack {
                Button {
                    lib.closeGroup()
                } label: {
                    Label("Slots", systemImage: "chevron.left")
                }
                .keyboardShortcut(shortcut(.escape, lib.fullscreenID == nil))
                Spacer()
                Button {
                    name = g.name
                    renaming = true
                } label: {
                    Text(g.name).bold().lineLimit(1)
                }
                Spacer()
                Text("\(g.members.count)").foregroundColor(.gray)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(white: 0.1))
            .foregroundColor(.white)
            .onDrop(of: [UTType.text], delegate: OutDrop(lib: lib))     // drop a slot here to take it out of the group
            .alert("Rename group", isPresented: $renaming) {
                TextField("Name", text: $name)
                Button("Save") { lib.renameGroup(g.id, name) }
                Button("Cancel", role: .cancel) {}
            }
        }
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
        let entries = lib.space
        let n = entries.count
        if n == 0 {
            return AnyView(
                VStack(spacing: 14) {
                    Image(systemName: "square.grid.2x2").font(.system(size: 44))
                    Text("Open a few files, or add songs from the other tabs").font(.callout)
                        .multilineTextAlignment(.center)
                    Button("Add files", action: onAdd).buttonStyle(.bordered)
                }
                .foregroundColor(.gray)
                .frame(width: size.width, height: size.height)
            )
        }

        var cols = Int(ceil(sqrt(Double(n))))
        var rows = Int(ceil(Double(n) / Double(cols)))
        if size.height > size.width { swap(&rows, &cols) }
        cols = max(cols, 1)
        let usedRows = (n + cols - 1) / cols  // rows actually filled; always re-derived from the current count
        let gap: CGFloat = 2
        let cellW = max((size.width - gap * CGFloat(cols - 1)) / CGFloat(cols), 1)
        let cellH = max((size.height - gap * CGFloat(usedRows - 1)) / CGFloat(usedRows), 1)
        let cell = CGSize(width: cellW, height: cellH)

        // One flat list keyed by id, each tile placed from its index. Deleting, dragging or grouping a tile
        // re-flows the others, and a tile that moves keeps its identity (no rebuild, playback continues).
        return AnyView(
            ZStack(alignment: .topLeading) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    tile(entry, cell)
                        .frame(width: cellW, height: cellH)
                        .offset(
                            x: CGFloat(index % cols) * (cellW + gap),
                            y: CGFloat(index / cols) * (cellH + gap))
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .animation(.easeInOut(duration: 0.2), value: entries.map { $0.id })
            .onDrop(of: [UTType.text], delegate: ClearDrop(lib: lib))   // dropped in a gap: just end the drag
        )
    }

    @ViewBuilder private func tile(_ entry: SlotEntry, _ cell: CGSize) -> some View {
        switch entry {
        case .media(let item): TileView(item: item, lib: lib, cell: cell)
        case .group(let g): GroupTile(group: g, lib: lib, cell: cell)
        }
    }
}

// MARK: - Drag & drop: edge = reorder, middle = group

/// Hover near a tile's edge for a moment: the dragged slot moves into that spot. Hover over the middle:
/// the target gets a ring, and dropping there groups them (or adds the slot to that group).
struct TileDrop: DropDelegate {
    let id: UUID
    let size: CGSize
    let lib: Library

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let p = info.location
        let inX = abs(p.x - size.width / 2) < size.width * 0.28
        let inY = abs(p.y - size.height / 2) < size.height * 0.28
        lib.hover(over: id, center: inX && inY, allowGroup: lib.canGroupDragged)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { lib.hoverExit(id) }

    func performDrop(info: DropInfo) -> Bool {
        lib.finishDrop(on: id)
        return true
    }
}

struct ClearDrop: DropDelegate {
    let lib: Library
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        lib.finishDrop(on: nil)
        return true
    }
}

/// The group header: dropping a slot on it takes the slot out of the group.
struct OutDrop: DropDelegate {
    let lib: Library
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        if let d = lib.draggingID { lib.moveOut(d) }
        lib.finishDrop(on: nil)
        return true
    }
}

// MARK: - Tiles

struct LoopBadge: View {
    @ObservedObject var box: PlayerBox
    var body: some View {
        if box.loopOne {
            Image(systemName: "repeat.1")
                .font(.caption.weight(.bold))
                .padding(5)
                .background(Color.black.opacity(0.6))
                .clipShape(Circle())
                .foregroundColor(accent)
                .padding(6)
        }
    }
}

struct TileView: View {
    @ObservedObject var item: MediaItem
    @ObservedObject var lib: Library
    let cell: CGSize

    var body: some View {
        ZStack {
            Color(white: 0.07)
            SlotContent(item: item, controls: false)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(
            Rectangle().strokeBorder(
                lib.groupTargetID == item.id ? Color.white
                    : (lib.selected.contains(item.id) ? accent : Color.clear),
                lineWidth: lib.groupTargetID == item.id ? 5 : 3)
        )
        .overlay(alignment: .topTrailing) {
            if let box = item.player { LoopBadge(box: box) }
        }
        .scaleEffect(lib.groupTargetID == item.id ? 0.94 : 1)
        .animation(.easeInOut(duration: 0.15), value: lib.groupTargetID == item.id)
        .opacity(lib.draggingID == item.id ? 0.35 : 1)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { lib.fullscreenID = item.id }  // double-tap = fullscreen
        .onTapGesture {  // tap = select (multi)
            lib.draggingID = nil
            lib.toggle(item.id)
        }
        .onDrag {  // press, hold and drag = reorder / group
            lib.draggingID = item.id
            return NSItemProvider(object: item.id.uuidString as NSString)
        }
        .onDrop(of: [UTType.text], delegate: TileDrop(id: item.id, size: cell, lib: lib))
        .contextMenu {
            Button {
                lib.fullscreenID = item.id
            } label: {
                Label("Fullscreen", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            if let box = item.player {
                Button {
                    box.toggle()
                } label: {
                    Label(box.isPlaying ? "Pause" : "Play", systemImage: "playpause")
                }
                Button {
                    box.muted.toggle()
                } label: {
                    Label(box.muted ? "Unmute" : "Mute", systemImage: "speaker.slash")
                }
                Button {
                    box.loopOne.toggle()
                } label: {
                    Label(box.loopOne ? "Stop repeating this slot" : "Repeat this slot", systemImage: "repeat.1")
                }
            }
            if lib.openGroupID != nil {
                Button {
                    lib.moveOut(item.id)
                } label: {
                    Label("Move out of group", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
            Button(role: .destructive) {
                lib.remove([item.id])
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }
}

// MARK: - Group tiles (like an app folder)

struct PlayDot: View {
    @ObservedObject var box: PlayerBox
    var body: some View {
        if box.isPlaying {
            Image(systemName: "speaker.wave.2.fill")
                .font(.system(size: 9))
                .padding(3)
                .background(Color.black.opacity(0.6))
                .clipShape(Circle())
                .foregroundColor(accent)
                .padding(2)
        }
    }
}

struct CoverGlyph: View {
    @ObservedObject var box: PlayerBox
    var body: some View {
        if let c = box.cover {
            Image(uiImage: c).resizable().scaledToFill()
        } else {
            Image(systemName: "music.note").foregroundColor(.gray)
        }
    }
}

/// Small stand-in for a slot inside a group tile (no players are created or rendered for this).
struct MemberGlyph: View {
    @ObservedObject var item: MediaItem

    private var symbol: String {
        switch item.kind {
        case .video: return "film"
        case .audio: return "music.note"
        case .image: return "photo"
        case .pdf: return "doc.text"
        case .comic: return "book"
        default: return "questionmark"
        }
    }

    var body: some View {
        ZStack {
            Color(white: 0.2)
            if item.kind == .audio, let box = item.player {
                CoverGlyph(box: box)
            } else {
                Image(systemName: symbol).foregroundColor(.gray)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let box = item.player { PlayDot(box: box) }
        }
        .clipped()
    }
}

struct GroupTile: View {
    let group: SlotGroup
    @ObservedObject var lib: Library
    let cell: CGSize
    @State private var renaming = false
    @State private var name = ""

    var body: some View {
        ZStack {
            Color(white: 0.12)
            VStack(spacing: 8) {
                VStack(spacing: 6) {
                    HStack(spacing: 6) { glyph(0); glyph(1) }
                    HStack(spacing: 6) { glyph(2); glyph(3) }
                }
                Text(group.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .foregroundColor(.white)
                if group.members.count > 4 {
                    Text("+\(group.members.count - 4)").font(.caption2).foregroundColor(.gray)
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(
            Rectangle().strokeBorder(
                lib.groupTargetID == group.id ? Color.white
                    : (lib.selected.contains(group.id) ? accent : Color.clear),
                lineWidth: lib.groupTargetID == group.id ? 5 : 3)
        )
        .scaleEffect(lib.groupTargetID == group.id ? 1.05 : 1)
        .animation(.easeInOut(duration: 0.15), value: lib.groupTargetID == group.id)
        .opacity(lib.draggingID == group.id ? 0.35 : 1)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { lib.enterGroup(group.id) }    // double-tap = open the group
        .onTapGesture {
            lib.draggingID = nil
            lib.toggle(group.id)
        }
        .onDrag {
            lib.draggingID = group.id
            return NSItemProvider(object: group.id.uuidString as NSString)
        }
        .onDrop(of: [UTType.text], delegate: TileDrop(id: group.id, size: cell, lib: lib))
        .contextMenu {
            Button {
                lib.enterGroup(group.id)
            } label: {
                Label("Open", systemImage: "folder")
            }
            Button {
                name = group.name
                renaming = true
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Button {
                lib.selected = [group.id]
                lib.playPause()
            } label: {
                Label("Play / pause", systemImage: "playpause")
            }
            Button {
                lib.dissolveGroup(group.id)
            } label: {
                Label("Ungroup", systemImage: "rectangle.expand.vertical")
            }
            Button(role: .destructive) {
                lib.remove([group.id])
            } label: {
                Label("Remove group", systemImage: "trash")
            }
        }
        .alert("Rename group", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Save") { lib.renameGroup(group.id, name) }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private func glyph(_ i: Int) -> some View {
        if i < group.members.count {
            MemberGlyph(item: group.members[i])
                .aspectRatio(1, contentMode: .fit)
                .cornerRadius(8)
        } else {
            Color.white.opacity(0.06)
                .aspectRatio(1, contentMode: .fit)
                .cornerRadius(8)
        }
    }
}

// MARK: - Bottom bar (the desktop toolbar + keyboard shortcuts, as buttons)

struct BottomBar: View {
    @ObservedObject var lib: Library
    let onAdd: () -> Void
    let onLink: () -> Void

    private var selectedRepeat: Bool {
        let ts = lib.targets.compactMap { $0.player }
        return !ts.isEmpty && ts.allSatisfy { $0.loopOne }
    }

    var body: some View {
        HStack(spacing: 0) {
            item("folder", onAdd)
            item("link", onLink)
            item("checkmark.circle", lib.selectAll).keyboardShortcut("a", modifiers: .command)
            Divider().frame(height: 22)
            item("playpause.fill", lib.playPause).keyboardShortcut(.space, modifiers: [])
            item("arrow.counterclockwise", lib.replay).keyboardShortcut("r", modifiers: [])
            item("speaker.slash.fill", lib.mute).keyboardShortcut("m", modifiers: [])
            item("repeat", { lib.loopAll.toggle() }, on: lib.loopAll)      // repeat all: play in grid order
            item("repeat.1", lib.toggleLoopOne, on: selectedRepeat)        // repeat the selected slot(s)
            item("arrow.up.left.and.arrow.down.right", lib.toggleFullscreen).keyboardShortcut(
                "f", modifiers: [])
            item("trash", lib.removeSelected).keyboardShortcut(.delete, modifiers: [])
        }
        .padding(.vertical, 6)
        .background(Color(white: 0.1))
        .foregroundColor(.white)
    }

    private func item(_ symbol: String, _ action: @escaping () -> Void, on: Bool = false) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .frame(maxWidth: .infinity, minHeight: 36)
                .foregroundColor(on ? accent : .white)
        }
    }
}

// MARK: - Fullscreen

// Only the page that is actually showing owns keyboard shortcuts (the neighbours are mounted too).
private struct PageActiveKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var pageActive: Bool {
        get { self[PageActiveKey.self] }
        set { self[PageActiveKey.self] = newValue }
    }
}

func shortcut(_ key: KeyEquivalent, _ on: Bool) -> KeyboardShortcut? {
    on ? KeyboardShortcut(key, modifiers: []) : nil
}

/// Drag / settle state for the fullscreen pager.
final class PagerState: ObservableObject {
    @Published var dx: CGFloat = 0
    @Published var zoomed = false
    var width: CGFloat = 390

    private unowned let lib: Library
    private var horizontal: Bool?          // nil = not decided yet, true = swiping, false = leave it alone
    private var settling = false

    init(lib: Library) { self.lib = lib }

    /// Finger moving: the pages follow it.
    func drag(_ t: CGSize) {
        guard lib.fullscreenScope.count > 1, !zoomed, !settling else { return }
        if horizontal == nil {
            if abs(t.width) < 12 && abs(t.height) < 12 { return }
            horizontal = abs(t.width) > abs(t.height) * 1.2
        }
        if horizontal == true { dx = t.width }
    }

    /// Finger lifted: finish the slide, or spring back.
    func end(_ t: CGSize, predicted: CGSize) {
        let swiping = (horizontal == true)
        horizontal = nil
        guard swiping, !settling else { return }
        let far = abs(t.width) > width * 0.25
        let flick = abs(predicted.width) > width * 0.6 && abs(t.width) > 30
        if far || flick {
            commit(t.width < 0 ? 1 : -1)
        } else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dx = 0 }
        }
    }

    /// Buttons / keys: same slide, no finger.
    func go(_ dir: Int) {
        guard lib.fullscreenScope.count > 1, !settling, !zoomed else { return }
        commit(dir)
    }

    private func commit(_ dir: Int) {
        settling = true
        withAnimation(.easeOut(duration: 0.2)) { dx = dir > 0 ? -width : width }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            // swap the current slot in the same frame the slide ends: same pixels, no animation, no rebuild
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                self.lib.stepFullscreen(dir)
                self.dx = 0
            }
            self.settling = false
        }
    }
}

struct PagerEntry {
    let item: MediaItem
    let rel: Int        // -1 previous, 0 current, +1 next
}

/// previous | current | next, all mounted and keyed by item id, so the slot you swipe to is already
/// loaded and simply becomes "current" when the slide ends (nothing is torn down or re-created).
struct FullscreenPager: View {
    @ObservedObject var lib: Library
    @StateObject private var st: PagerState
    @State private var snapshot: [PagerEntry] = []

    init(lib: Library) {
        _lib = ObservedObject(wrappedValue: lib)
        _st = StateObject(wrappedValue: PagerState(lib: lib))
    }

    private var window: [PagerEntry] {
        let list = lib.fullscreenScope
        guard let cur = lib.fullscreenItem,
              let i = list.firstIndex(where: { $0.id == cur.id }) else { return [] }
        let n = list.count
        var out = [PagerEntry(item: cur, rel: 0)]
        if n == 2 {
            // previous and next are the same slot: put it on whichever side the finger is pulling from
            out.append(PagerEntry(item: list[1 - i], rel: st.dx > 0 ? -1 : 1))
        } else if n > 2 {
            out.append(PagerEntry(item: list[(i + n - 1) % n], rel: -1))
            out.append(PagerEntry(item: list[(i + 1) % n], rel: 1))
        }
        return out
    }

    var body: some View {
        let w = window
        let entries = w.isEmpty ? snapshot : w     // keeps the last frame while the exit fade runs

        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                ForEach(entries, id: \.item.id) { e in
                    FullscreenView(item: e.item, lib: lib, pager: st)
                        .environment(\.pageActive, e.rel == 0)
                        .allowsHitTesting(e.rel == 0)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .offset(x: CGFloat(e.rel) * geo.size.width + st.dx)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .onAppear { st.width = geo.size.width; snapshot = window }
            .onChange(of: geo.size.width) { st.width = $0 }
        }
        .onChange(of: lib.fullscreenID) { _ in
            let w = window
            if !w.isEmpty { snapshot = w }
        }
        .onPreferenceChange(ZoomedKey.self) { st.zoomed = $0 }
    }
}

struct FullscreenView: View {
    @ObservedObject var item: MediaItem
    @ObservedObject var lib: Library
    let pager: PagerState
    @Environment(\.pageActive) private var active
    @State private var showControls = true

    private var position: String {
        let list = lib.fullscreenScope
        let i = list.firstIndex { $0.id == item.id } ?? 0
        return "\(i + 1) / \(list.count)"
    }

    /// Swipe left = next slot, right = previous; the pager moves with the finger.
    private var swipe: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { pager.drag($0.translation) }
            .onEnded { pager.end($0.translation, predicted: $0.predictedEndTranslation) }
    }

    var body: some View {
        let canStep = lib.fullscreenScope.count > 1
        let edgesVisible = canStep && (showControls || item.kind != .video)

        ZStack {
            Color.black.ignoresSafeArea()

            SlotContent(item: item, controls: true)
                .onTapGesture { if item.kind == .video { showControls.toggle() } }
                .simultaneousGesture(swipe)

            VStack {
                HStack {
                    Button {
                        lib.fullscreenID = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 28))
                            .foregroundColor(Color.white.opacity(0.85))
                    }
                    .keyboardShortcut(shortcut(.escape, active))
                    Spacer()
                    if let box = item.player, box.isAudio, AVPictureInPictureController.isPictureInPictureSupported() {
                        SlotAudioPiP(box: box)
                    }
                    if canStep && item.kind != .pdf {      // the PDF find bar owns that corner
                        Text(position)
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.black.opacity(0.5))
                            .clipShape(Capsule())
                            .foregroundColor(.white)
                    }
                }
                .padding(8)
                Spacer()
            }

            if canStep {
                HStack {
                    edge("chevron.left", -1).keyboardShortcut(shortcut("[", active))
                    Spacer()
                    edge("chevron.right", 1).keyboardShortcut(shortcut("]", active))
                }
                .padding(.horizontal, 4)
                .opacity(edgesVisible ? 1 : 0)
                .allowsHitTesting(edgesVisible)
            }

            if let box = item.player, showControls || item.kind == .audio {
                VStack {
                    Spacer()
                    Transport(box: box)
                }
            }
        }
    }

    private func edge(_ symbol: String, _ d: Int) -> some View {
        Button { pager.go(d) } label: {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .padding(.vertical, 22)
                .padding(.horizontal, 8)
                .background(Color.black.opacity(0.35))
                .foregroundColor(Color.white.opacity(0.85))
                .cornerRadius(8)
        }
    }
}

struct Transport: View {
    @ObservedObject var box: PlayerBox
    @Environment(\.pageActive) private var active
    @State private var scrubbing = false
    @State private var scrubTime: Double = 0
    @State private var pickSub = false

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(fmt(scrubbing ? scrubTime : box.time)).font(.caption.monospacedDigit())
                Slider(
                    value: Binding(
                        get: { scrubbing ? scrubTime : box.time }, set: { scrubTime = $0 }),
                    in: 0...max(box.duration, 1),
                    onEditingChanged: { editing in
                        if editing {
                            scrubTime = box.time
                            scrubbing = true
                        } else {
                            box.seek(to: scrubTime)
                            scrubbing = false
                        }
                    })
                Text(fmt(box.duration)).font(.caption.monospacedDigit())
            }

            HStack(spacing: 26) {
                if !box.isAudio {
                    Button { box.skip(-10) } label: { Image(systemName: "gobackward.10") }
                        .keyboardShortcut(shortcut(.leftArrow, active))
                }
                Button {
                    box.toggle()
                } label: {
                    Image(systemName: box.isPlaying ? "pause.fill" : "play.fill").font(.title)
                }
                if !box.isAudio {
                    Button { box.skip(10) } label: { Image(systemName: "goforward.10") }
                        .keyboardShortcut(shortcut(.rightArrow, active))
                }
                Button {
                    box.replay()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                Button {
                    box.loopOne.toggle()
                } label: {
                    Image(systemName: "repeat.1").foregroundColor(box.loopOne ? accent : .white)
                }
                .buttonStyle(InstantModeStyle())
                Button {
                    box.muted.toggle()
                } label: {
                    Image(systemName: box.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                if !box.isAudio { tracksMenu }
            }
            .font(.title3)

            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").font(.caption)
                Slider(
                    value: Binding(get: { Double(box.volume) }, set: { box.volume = Float($0) }),
                    in: 0...1)
            }
            .frame(maxWidth: 280)
        }
        .foregroundColor(.white)
        .padding(12)
        .background(Color.black.opacity(0.7))
        .fileImporter(
            isPresented: $pickSub,
            allowedContentTypes: [
                UTType(filenameExtension: "srt") ?? .plainText, .plainText, .item,
            ],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let u = urls.first { box.loadSRT(u) }
        }
    }

    private var tracksMenu: some View {
        Menu {
            if let playback = box.container { ContainerTrackMenus(playback: playback) { box.clearExternal() } }
            if !box.audioOptions.isEmpty {
                Menu("Audio") {
                    ForEach(box.audioOptions, id: \.self) { o in
                        row(o.displayName, box.selectedAudio == o) { box.select(audio: o) }
                    }
                }
            }
            Menu("Subtitles") {
                row("Off", box.selectedSub == nil && box.externalSubName == nil) {
                    box.select(sub: nil)
                    box.clearExternal()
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
        let h = t / 3600
        let m = (t % 3600) / 60
        let sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}
