import SwiftUI

enum MediaKind: String, Codable { case video, audio, image, pdf, comic, unsupported }

func mediaKind(for url: URL) -> MediaKind {
    if MovieFiles.usesVLC(url) { return .video }
    switch url.pathExtension.lowercased() {
    case "mp4", "m4v", "mov", "m3u8":                        return .video
    case "mp3", "m4a", "aac", "flac", "wav", "aiff", "caf":  return .audio
    case "png", "jpg", "jpeg", "webp", "gif", "heic", "bmp": return .image
    case "pdf":                                              return .pdf
    case "cbz":                                              return .comic
    default:                                                 return .unsupported
    }
}

final class MediaItem: ObservableObject, Identifiable {
    let id = UUID()
    let url: URL
    let kind: MediaKind
    let player: PlayerBox?
    @Published var page = 0          // comic page; survives tile <-> fullscreen

    private let scope: URL?
    private let scoped: Bool

    init(url: URL, kind: MediaKind, scope: URL? = nil, info: TrackInfo? = nil) {
        self.url = url
        self.kind = kind
        self.scope = scope
        // files picked from the Files app are security scoped; keep access for the tile's lifetime
        let ok = (scope?.isFileURL == true) ? (scope?.startAccessingSecurityScopedResource() ?? false) : false
        self.scoped = ok
        if kind == .video || kind == .audio {
            let box = PlayerBox(url: url, isAudio: kind == .audio)
            if let info { box.preset(info) }
            self.player = box
        } else {
            self.player = nil
        }
    }

    deinit {
        if scoped { scope?.stopAccessingSecurityScopedResource() }
    }

    var title: String { url.lastPathComponent }
}

/// A folder of slots (like an app folder): its members play and show exactly like normal slots.
struct SlotGroup: Identifiable {
    let id = UUID()
    var name: String
    var members: [MediaItem]
}

enum SlotEntry: Identifiable {
    case media(MediaItem)
    case group(SlotGroup)

    var id: UUID {
        switch self {
        case .media(let m): return m.id
        case .group(let g): return g.id
        }
    }
}

final class Library: ObservableObject {
    /// Top level: loose slots and groups, in grid order.
    @Published var entries: [SlotEntry] = [] { didSet { wireEnds() } }
    @Published var selected: Set<UUID> = []
    @Published var fullscreenID: UUID?
    @Published var openGroupID: UUID?          // nil = top level, else the group whose slots are showing
    @Published var loopAll = false             // repeat all: slots play one after another, in grid order
    @Published var draggingID: UUID?           // slot being dragged
    @Published var groupTargetID: UUID?        // slot the dragged one would be grouped with if dropped now
    @Published var toast: String?

    private var groupCounter = 0
    private var hoverKey: String?
    private var hoverTarget: UUID?
    private var hoverStamp = UUID()

    // MARK: what is where

    /// Every media slot, whichever group it lives in.
    var allItems: [MediaItem] {
        entries.flatMap { e -> [MediaItem] in
            switch e {
            case .media(let m): return [m]
            case .group(let g): return g.members
            }
        }
    }

    var currentGroup: SlotGroup? {
        guard let id = openGroupID else { return nil }
        for e in entries {
            if case .group(let g) = e, g.id == id { return g }
        }
        return nil
    }

    /// What the grid shows right now: the top level, or the open group's slots.
    var space: [SlotEntry] {
        if let g = currentGroup { return g.members.map { SlotEntry.media($0) } }
        return entries
    }

    var spaceName: String { currentGroup?.name ?? "Slots" }

    /// Media slots that share a container (the same group, or the top level) with this one.
    func siblings(of id: UUID) -> [MediaItem] {
        for e in entries {
            if case .group(let g) = e, g.members.contains(where: { $0.id == id }) { return g.members }
        }
        return entries.compactMap { e -> MediaItem? in
            if case .media(let m) = e { return m }
            return nil
        }
    }

    var fullscreenItem: MediaItem? { allItems.first { $0.id == fullscreenID } }

    /// Fullscreen swiping stays inside the container the fullscreen slot lives in.
    var fullscreenScope: [MediaItem] {
        guard let f = fullscreenID else { return [] }
        return siblings(of: f)
    }

    /// Like the desktop app: keys / buttons act on the selected tiles (or the fullscreen one).
    /// A selected group stands for all of its slots.
    var targets: [MediaItem] {
        if let f = fullscreenItem { return [f] }
        var out: [MediaItem] = []
        for e in space {
            switch e {
            case .media(let m): if selected.contains(m.id) { out.append(m) }
            case .group(let g): if selected.contains(g.id) { out.append(contentsOf: g.members) }
            }
        }
        return out
    }

    private func groupIndex(_ id: UUID) -> Int? {
        entries.firstIndex { e in
            if case .group(let g) = e { return g.id == id }
            return false
        }
    }

    func announce(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            if self?.toast == s { self?.toast = nil }
        }
    }

    // MARK: adding / removing (new things land in the space you're looking at)

    func append(_ item: MediaItem) {
        if let gid = openGroupID, let i = groupIndex(gid), case .group(var g) = entries[i] {
            g.members.append(item)
            entries[i] = .group(g)
        } else {
            entries.append(.media(item))
        }
    }

    func add(_ urls: [URL]) {
        fullscreenID = nil
        for u in urls { addOne(u) }
    }

    private func addOne(_ url: URL) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }

        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if isDir {
            // dropping a folder adds everything playable inside it
            guard let en = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return }
            var found: [URL] = []
            for case let f as URL in en {
                let isFile = (try? f.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
                if isFile && mediaKind(for: f) != .unsupported { found.append(f) }
            }
            found.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            for f in found { append(MediaItem(url: f, kind: mediaKind(for: f), scope: url)) }
        } else {
            append(MediaItem(url: url, kind: mediaKind(for: url), scope: url))
        }
    }

    /// Direct http(s) links only. yt-dlp can't run on iOS (no subprocesses).
    func addLink(_ s: String) {
        fullscreenID = nil
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme, scheme.hasPrefix("http") else { return }
        var k = mediaKind(for: u)
        if k == .unsupported || k == .image || k == .comic { k = (k == .unsupported) ? .video : .unsupported }
        append(MediaItem(url: u, kind: k))
    }

    /// A ready-made group at the top level (e.g. a whole album added as one folder).
    func addGroup(_ name: String, _ members: [MediaItem]) {
        guard !members.isEmpty else { return }
        fullscreenID = nil
        entries.append(.group(SlotGroup(name: name, members: members)))
    }

    func remove(_ ids: Set<UUID>) {
        var out: [SlotEntry] = []
        for e in entries {
            switch e {
            case .media(let m):
                if !ids.contains(m.id) { out.append(e) }
            case .group(var g):
                if ids.contains(g.id) { continue }
                g.members.removeAll { ids.contains($0.id) }
                if g.members.isEmpty { continue }            // an empty group disappears
                out.append(.group(g))
            }
        }
        if let o = openGroupID, !out.contains(where: { $0.id == o }) { openGroupID = nil }
        entries = out
        if let f = fullscreenID, !allItems.contains(where: { $0.id == f }) { fullscreenID = nil }
        selected.subtract(ids)
    }

    func removeSelected() { remove(selected) }

    // MARK: groups

    func enterGroup(_ id: UUID) {
        fullscreenID = nil
        selected = []
        openGroupID = id
    }

    func closeGroup() {
        selected = []
        openGroupID = nil
    }

    func renameGroup(_ id: UUID, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let i = groupIndex(id), case .group(var g) = entries[i] else { return }
        g.name = n
        entries[i] = .group(g)
    }

    /// Put the slots of a group back at the top level, where the group was.
    func dissolveGroup(_ id: UUID) {
        guard let i = groupIndex(id), case .group(let g) = entries[i] else { return }
        var out = entries
        out.replaceSubrange(i...i, with: g.members.map { SlotEntry.media($0) })
        if openGroupID == id { openGroupID = nil }
        selected.remove(id)
        entries = out
    }

    /// Dropped one top-level slot on another: they become a group (or join the group it was dropped on).
    func groupDrop(_ dragged: UUID, onto target: UUID) {
        guard dragged != target, openGroupID == nil,
              let di = entries.firstIndex(where: { $0.id == dragged }),
              case .media(let dm) = entries[di],
              let ti = entries.firstIndex(where: { $0.id == target }) else { return }
        var out = entries
        switch entries[ti] {
        case .media(let tm):
            groupCounter += 1
            out[ti] = .group(SlotGroup(name: "Group \(groupCounter)", members: [tm, dm]))
        case .group(var g):
            g.members.append(dm)
            out[ti] = .group(g)
        }
        out.remove(at: di)
        entries = out
        selected = []
    }

    /// Take a slot out of its group; it lands right after the group at the top level.
    func moveOut(_ id: UUID) {
        guard let gi = entries.firstIndex(where: { e in
                  if case .group(let g) = e { return g.members.contains { $0.id == id } }
                  return false
              }),
              case .group(var g) = entries[gi],
              let mi = g.members.firstIndex(where: { $0.id == id }) else { return }
        let m = g.members.remove(at: mi)
        var out = entries
        if g.members.isEmpty {
            out[gi] = .media(m)
            if openGroupID == g.id { openGroupID = nil }
        } else {
            out[gi] = .group(g)
            out.insert(.media(m), at: gi + 1)
        }
        entries = out
        selected.remove(id)
    }

    // MARK: dragging (reorder, or group by hovering over the middle of another slot)

    /// Can the slot being dragged be grouped? Only loose slots at the top level can.
    var canGroupDragged: Bool {
        guard openGroupID == nil, let d = draggingID else { return false }
        return entries.contains { e in
            if case .media(let m) = e { return m.id == d }
            return false
        }
    }

    func hover(over target: UUID, center: Bool, allowGroup: Bool) {
        guard let d = draggingID, d != target else { endHover(); return }
        let intent = center && allowGroup
        let key = "\(target.uuidString)|\(intent)"
        if hoverKey == key { return }
        hoverKey = key
        hoverTarget = target
        groupTargetID = nil
        let stamp = UUID()
        hoverStamp = stamp
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.hoverStamp == stamp, let d = self.draggingID, d != target else { return }
            if intent {
                self.groupTargetID = target                  // ring on the target; dropping now groups
            } else {
                self.reorder(dragged: d, over: target)       // dwell near the edge = move into that spot
                self.hoverKey = nil
            }
        }
    }

    func hoverExit(_ target: UUID) {
        guard hoverTarget == target else { return }
        endHover()
    }

    func endHover() {
        hoverKey = nil
        hoverTarget = nil
        hoverStamp = UUID()
        groupTargetID = nil
    }

    func finishDrop(on target: UUID?) {
        if let t = target, let d = draggingID, groupTargetID == t { groupDrop(d, onto: t) }
        draggingID = nil
        endHover()
    }

    func reorder(dragged: UUID, over target: UUID) {
        guard dragged != target else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            if let gid = openGroupID, let gi = groupIndex(gid), case .group(var g) = entries[gi] {
                guard let f = g.members.firstIndex(where: { $0.id == dragged }),
                      let t = g.members.firstIndex(where: { $0.id == target }) else { return }
                g.members.move(fromOffsets: IndexSet(integer: f), toOffset: t > f ? t + 1 : t)
                entries[gi] = .group(g)
            } else {
                guard let f = entries.firstIndex(where: { $0.id == dragged }),
                      let t = entries.firstIndex(where: { $0.id == target }) else { return }
                entries.move(fromOffsets: IndexSet(integer: f), toOffset: t > f ? t + 1 : t)
            }
        }
    }

    // MARK: selection / actions

    func toggle(_ id: UUID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func selectAll() {
        let ids = Set(space.map { $0.id })
        selected = (!ids.isEmpty && ids.isSubset(of: selected)) ? [] : ids
    }

    func toggleFullscreen() {
        if fullscreenID != nil { fullscreenID = nil; return }
        for e in space {
            if case .media(let m) = e, selected.contains(m.id) { fullscreenID = m.id; return }
        }
        for e in space {
            if case .group(let g) = e, selected.contains(g.id) { enterGroup(g.id); return }
        }
    }

    /// Fullscreen -> neighbouring slot in the same group / level (wraps around). d = +1 next, -1 previous.
    func stepFullscreen(_ d: Int) {
        let list = fullscreenScope
        guard let cur = fullscreenID, list.count > 1,
              let i = list.firstIndex(where: { $0.id == cur }) else { return }
        fullscreenID = list[(i + d + list.count) % list.count].id
    }

    // MARK: playback order

    private func wireEnds() {
        for it in allItems {
            it.player?.onEnded = { [weak self, weak it] in
                guard let self, let it else { return }
                self.advance(from: it)
            }
        }
    }

    /// A slot finished (and isn't repeating itself). With repeat-all on, start the next playable slot
    /// in the same group / level that isn't already playing; after the last one it wraps to the first.
    func advance(from it: MediaItem) {
        guard loopAll else { return }
        let q = siblings(of: it.id).filter { $0.player != nil && $0.player?.failed == false }
        guard let i = q.firstIndex(where: { $0.id == it.id }) else { return }
        for k in 1...q.count {
            let cand = q[(i + k) % q.count]
            if cand.id == it.id || cand.player?.isPlaying == false {
                cand.player?.replay()
                if fullscreenID == it.id { fullscreenID = cand.id }
                return
            }
        }
    }

    /// Repeat-one on the selected slots (or the fullscreen one).
    func toggleLoopOne() {
        let ts = targets.compactMap { $0.player }
        guard !ts.isEmpty else { return }
        let on = !ts.allSatisfy { $0.loopOne }
        for t in ts { t.loopOne = on }
        objectWillChange.send()
    }

    /// Play / pause. For a selected group: if anything in it is playing, pause it all, else start its first slot
    /// (with repeat-all on, the rest follow in order).
    func playPause() {
        if let f = fullscreenItem { f.player?.toggle(); return }
        for e in space {
            switch e {
            case .media(let m):
                if selected.contains(m.id) { m.player?.toggle() }
            case .group(let g):
                if selected.contains(g.id) {
                    let boxes = g.members.compactMap { $0.player }
                    if boxes.contains(where: { $0.isPlaying }) { boxes.forEach { $0.pause() } }
                    else { g.members.first(where: { $0.player != nil })?.player?.play() }
                }
            }
        }
    }

    func mute() { for t in targets { t.player?.muted.toggle() } }

    func replay() {
        if let f = fullscreenItem { f.player?.replay(); return }
        for e in space {
            switch e {
            case .media(let m):
                if selected.contains(m.id) { m.player?.replay() }
            case .group(let g):
                if selected.contains(g.id) { g.members.first(where: { $0.player != nil })?.player?.replay() }
            }
        }
    }
}
