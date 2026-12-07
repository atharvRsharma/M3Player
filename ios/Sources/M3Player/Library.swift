import SwiftUI

enum MediaKind { case video, audio, image, pdf, comic, unsupported }

/// Same extension lists as makeSlot() in mediatypes.cpp, minus what AVFoundation can't decode
/// (mkv / avi / webm / ogg show up as an "unsupported" tile instead of silently vanishing).
func mediaKind(for url: URL) -> MediaKind {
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

    init(url: URL, kind: MediaKind, scope: URL? = nil) {
        self.url = url
        self.kind = kind
        self.scope = scope
        // files picked from the Files app are security scoped; keep access for the tile's lifetime
        let ok = (scope?.isFileURL == true) ? (scope?.startAccessingSecurityScopedResource() ?? false) : false
        self.scoped = ok
        if kind == .video || kind == .audio {
            self.player = PlayerBox(url: url, isAudio: kind == .audio)
        } else {
            self.player = nil
        }
    }

    deinit {
        if scoped { scope?.stopAccessingSecurityScopedResource() }
    }

    var title: String { url.lastPathComponent }
}

final class Library: ObservableObject {
    @Published var items: [MediaItem] = []
    @Published var selected: Set<UUID> = []
    @Published var fullscreenID: UUID?

    var fullscreenItem: MediaItem? { items.first { $0.id == fullscreenID } }

    /// Like the desktop app: keys / buttons act on the selected tiles (or the fullscreen one).
    var targets: [MediaItem] {
        if let f = fullscreenItem { return [f] }
        return items.filter { selected.contains($0.id) }
    }

    // MARK: adding / removing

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
            for f in found { items.append(MediaItem(url: f, kind: mediaKind(for: f), scope: url)) }
        } else {
            items.append(MediaItem(url: url, kind: mediaKind(for: url), scope: url))
        }
    }

    /// Direct http(s) links only. yt-dlp can't run on iOS (no subprocesses).
    func addLink(_ s: String) {
        fullscreenID = nil
        guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme, scheme.hasPrefix("http") else { return }
        var k = mediaKind(for: u)
        if k == .unsupported || k == .image || k == .comic { k = (k == .unsupported) ? .video : .unsupported }
        items.append(MediaItem(url: u, kind: k))
    }

    func remove(_ ids: Set<UUID>) {
        if let f = fullscreenID, ids.contains(f) { fullscreenID = nil }
        items.removeAll { ids.contains($0.id) }
        selected.subtract(ids)
    }

    func removeSelected() { remove(selected) }

    // MARK: selection / actions

    func toggle(_ id: UUID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func selectAll() {
        selected = (selected.count == items.count) ? [] : Set(items.map { $0.id })
    }

    func toggleFullscreen() {
        if fullscreenID != nil { fullscreenID = nil; return }
        fullscreenID = items.first { selected.contains($0.id) }?.id
    }

    func playPause() { for t in targets { t.player?.toggle() } }
    func mute()      { for t in targets { t.player?.muted.toggle() } }
    func replay()    { for t in targets { t.player?.replay() } }
}
