import AVFoundation
import UIKit

struct SubCue { let start: Double; let end: Double; let text: String }

enum SRT {
    static func parse(_ data: Data) -> [SubCue] {
        var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        var cues: [SubCue] = []
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let ti = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[ti].components(separatedBy: "-->")
            guard parts.count >= 2, let s = seconds(parts[0]), let e = seconds(parts[1]) else { continue }
            let body = lines[(ti + 1)...].joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            if !body.isEmpty { cues.append(SubCue(start: s, end: e, text: body)) }
        }
        return cues
    }

    private static func seconds(_ raw: String) -> Double? {
        let t = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let first = t.split(separator: " ").first.map(String.init) ?? t
        let p = first.split(separator: ":").map(String.init)
        guard p.count == 3, let h = Double(p[0]), let m = Double(p[1]), let s = Double(p[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }
}

/// One AVPlayer + everything the video and audio tiles show about it.
final class PlayerBox: ObservableObject {
    let player: AVPlayer
    let container: ContainerPlayback?
    let isAudio: Bool

    @Published var isPlaying = false
    @Published var failed = false
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var muted = false { didSet { player.isMuted = muted; container?.audio?.isMuted = muted } }
    @Published var volume: Float = 1 { didSet { player.volume = volume; container?.audio?.volume = Int32(volume * 100) } }
    @Published var loopOne = false             // this slot repeats forever
    var onEnded: (() -> Void)?                 // set by the Library: lets "repeat all" start the next slot

    // tracks
    @Published var audioOptions: [AVMediaSelectionOption] = []
    @Published var subOptions: [AVMediaSelectionOption] = []
    @Published var selectedAudio: AVMediaSelectionOption?
    @Published var selectedSub: AVMediaSelectionOption?
    @Published var subtitleText: String?       // external .srt, drawn by us
    @Published var externalSubName: String?

    // audio metadata
    @Published var title = ""
    @Published var artist = ""
    @Published var lyrics = ""
    @Published var cover: UIImage?

    private var cues: [SubCue] = []
    private var timeToken: Any?
    private var endObs: NSObjectProtocol?
    private var rateObs: NSKeyValueObservation?
    private var statusObs: NSKeyValueObservation?
    private var audioGroup: AVMediaSelectionGroup?
    private var subGroup: AVMediaSelectionGroup?

    init(url: URL, isAudio: Bool) {
        self.isAudio = isAudio
        self.container = (MovieFiles.usesVLC(url) || AudioFiles.usesVLC(url)) ? ContainerPlayback(url: url) : nil
        self.player = container == nil ? AVPlayer(url: url) : AVPlayer()
        self.title = url.deletingPathExtension().lastPathComponent
        if let container {
            container.changed = { [weak self, weak container] in
                guard let self, let container else { return }
                self.isPlaying = container.engine.isPlaying
                self.failed = container.engine.state == .error
                self.duration = max(0, container.duration)
                self.tick(container.seconds)
            }
            container.ended = { [weak self] in self?.finished() }
            return
        }
        player.actionAtItemEnd = .pause          // tiles start paused, like the desktop app
        endObs = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
            self?.finished()
        }

        rateObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            DispatchQueue.main.async { self?.isPlaying = playing }
        }
        statusObs = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .failed { DispatchQueue.main.async { self?.failed = true } }
        }
        timeToken = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            self?.tick(t.seconds)
        }
        Task { @MainActor in await self.loadInfo() }
    }

    deinit {
        if let t = timeToken { player.removeTimeObserver(t) }
        if let o = endObs { NotificationCenter.default.removeObserver(o) }
        player.pause()
    }

    /// Tags already known from the Music library, so the tile has them straight away.
    func preset(_ info: TrackInfo) {
        title = info.title
        artist = info.artist
        lyrics = info.lyrics
        cover = info.cover
    }

    /// Reached the end: repeat this slot, or hand over to the next one (see Library.advance).
    private func finished() {
        if loopOne { replay(); return }
        onEnded?()
    }

    // MARK: transport

    func play() {
        if duration > 0, time >= duration - 0.3 { seek(to: 0) }
        if let container { container.engine.play() } else { player.play() }
    }
    func pause() { if let container { container.engine.pause() } else { player.pause() } }
    func toggle() { isPlaying ? pause() : play() }
    func replay() { seek(to: 0); play() }

    func seek(to s: Double) {
        let t = max(0, s)
        if let container { container.seek(t) }
        else { player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        time = t
    }
    func skip(_ delta: Double) {
        let hi = duration > 0 ? duration : Double.greatestFiniteMagnitude
        seek(to: min(max(0, time + delta), hi))
    }

    // MARK: tracks / subtitles

    func select(audio o: AVMediaSelectionOption) {
        guard let g = audioGroup else { return }
        player.currentItem?.select(o, in: g)
        selectedAudio = o
    }

    func select(sub o: AVMediaSelectionOption?) {
        if o == nil { container?.engine.currentVideoSubTitleIndex = -1 }
        if let g = subGroup { player.currentItem?.select(o, in: g) }
        selectedSub = o
        if o != nil { clearExternal() }
    }

    func loadSRT(_ url: URL) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        guard let d = try? Data(contentsOf: url) else { return }
        let parsed = SRT.parse(d)
        guard !parsed.isEmpty else { return }
        cues = parsed
        container?.engine.currentVideoSubTitleIndex = -1
        externalSubName = url.lastPathComponent
        if let g = subGroup { player.currentItem?.select(nil, in: g) }
        selectedSub = nil
    }

    func clearExternal() {
        cues = []
        subtitleText = nil
        externalSubName = nil
    }

    // MARK: internals

    private func tick(_ s: Double) {
        guard s.isFinite else { return }
        time = s
        if !cues.isEmpty {
            let now = cues.first { s >= $0.start && s <= $0.end }?.text
            if now != subtitleText { subtitleText = now }
        }
    }

    @MainActor private func loadInfo() async {
        guard let asset = player.currentItem?.asset else { return }

        if let d = try? await asset.load(.duration), d.isNumeric, d.seconds.isFinite { duration = d.seconds }

        if let g = try? await asset.loadMediaSelectionGroup(for: .audible) {
            audioGroup = g
            audioOptions = g.options
            selectedAudio = player.currentItem?.currentMediaSelection.selectedMediaOption(in: g)
        }
        if let g = try? await asset.loadMediaSelectionGroup(for: .legible) {
            subGroup = g
            subOptions = g.options
            selectedSub = player.currentItem?.currentMediaSelection.selectedMediaOption(in: g)
        }

        guard isAudio else { return }
        var all: [AVMetadataItem] = []
        if let c = try? await asset.load(.commonMetadata) { all += c }
        if let m = try? await asset.load(.metadata) { all += m }
        let items = all
        func find(_ id: AVMetadataIdentifier) -> AVMetadataItem? {
            AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first
        }
        if let it = find(.commonIdentifierTitle), let s = try? await it.load(.stringValue), !s.isEmpty { title = s }
        if let it = find(.commonIdentifierArtist), let s = try? await it.load(.stringValue) { artist = s }
        if let it = find(.id3MetadataUnsynchronizedLyric) ?? find(.iTunesMetadataLyrics),
           let s = try? await it.load(.stringValue) { lyrics = s }
        if let it = find(.commonIdentifierArtwork), let d = try? await it.load(.dataValue),
           let img = UIImage(data: d) { cover = img }
    }
}
