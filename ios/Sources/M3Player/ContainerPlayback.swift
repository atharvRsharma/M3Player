import SwiftUI
import UniformTypeIdentifiers
import MobileVLCKit

enum AudioFiles {
    static func usesVLC(_ url: URL) -> Bool { url.pathExtension.lowercased() == "flac" }
    static let pickerTypes = [UTType.audio] + [UTType(filenameExtension: "flac")].compactMap { $0 }
    static func accepts(_ url: URL) -> Bool {
        usesVLC(url) || UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true
    }
}

enum MovieFiles {
    static let extended = ["mkv", "webm", "avi", "wmv", "flv", "ts", "mts", "m2ts", "mpg", "mpeg", "vob", "ogv"]
    static let pickerTypes = [.movie] + extended.compactMap { UTType(filenameExtension: $0) }

    static func usesVLC(_ url: URL) -> Bool { extended.contains(url.pathExtension.lowercased()) }
    static func accepts(_ url: URL) -> Bool {
        usesVLC(url) || UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
    }
    // Called on the import worker, before the catalog record is committed.
    static func inspect(_ url: URL) -> (title: String?, artist: String?, album: String?, duration: Double) {
        let media = VLCMedia(url: url)
        let length: VLCTime? = media.lengthWait(until: Date(timeIntervalSinceNow: 3))
        let title = media.metaData.title
        return (title == url.lastPathComponent ? nil : title, media.metaData.artist, media.metaData.album,
                max(0, Double(length?.intValue ?? 0) / 1000))
    }
}

final class ContainerPlayback: NSObject, VLCMediaPlayerDelegate {
    let engine = VLCMediaPlayer()
    private let videoOutput = UIView()
    var audio: VLCAudio? { engine.audio }
    var changed: (() -> Void)?
    var ended: (() -> Void)?
    var seconds: Double { Double(engine.time.intValue) / 1000 }
    var duration: Double { Double(engine.media?.length.intValue ?? 0) / 1000 }
    init(url: URL) {
        super.init()
        // VLC opens the video output when playback starts, before SwiftUI may
        // have presented the movie. Keep that output across view transitions.
        videoOutput.backgroundColor = .black
        videoOutput.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        engine.drawable = videoOutput
        engine.delegate = self
        engine.media = VLCMedia(url: url)
    }
    deinit {
        engine.delegate = nil
        engine.stop()
    }
    func seek(_ seconds: Double) {
        engine.time = VLCTime(int: Int32(clamping: Int64(max(0, seconds) * 1000)))
    }
    func mediaPlayerTimeChanged(_ notification: Notification) { changed?() }
    func mediaPlayerStateChanged(_ notification: Notification) {
        changed?()
        if engine.state == .ended { ended?() }
    }
    // The grid and full screen may both be mounted. Give the visible full screen
    // surface precedence, and restore the tile when that surface is dismissed.
    private weak var tile: UIView?
    private weak var detail: UIView?
    private var waitingForSurface = false
    func startOnScreen() {
        waitingForSurface = true
        surfaceReady()
    }
    fileprivate func surfaceReady() {
        guard waitingForSurface, videoOutput.window != nil,
              videoOutput.bounds.width > 0, videoOutput.bounds.height > 0 else { return }
        waitingForSurface = false
        engine.play()
    }
    func attach(_ view: UIView, detail: Bool) {
        if detail { self.detail = view } else { tile = view }
        updateSurface()
    }
    func detach(_ view: UIView) {
        if detail === view { detail = nil }
        if tile === view { tile = nil }
        updateSurface()
    }
    private func updateSurface() {
        let view = detail ?? tile
        guard videoOutput.superview !== view else { return }
        videoOutput.removeFromSuperview()
        if let view {
            videoOutput.frame = view.bounds
            view.addSubview(videoOutput)
            surfaceReady()
        }
    }
}

struct ContainerVideoView: UIViewRepresentable {
    let playback: ContainerPlayback
    var detail = true
    final class Surface: UIView {
        weak var playback: ContainerPlayback?
        override func layoutSubviews() {
            super.layoutSubviews()
            playback?.surfaceReady()
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            playback?.surfaceReady()
        }
    }
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) {
        if view.playback !== playback { view.playback?.detach(view); view.playback = playback }
        playback.attach(view, detail: detail)
    }
    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.playback?.detach(view) }
}

struct ContainerTrackMenus: View {
    let playback: ContainerPlayback
    var selectingSubtitle: () -> Void = {}
    var body: some View {
        trackMenu("Video Tracks", names: playback.engine.videoTrackNames, ids: playback.engine.videoTrackIndexes,
                  current: playback.engine.currentVideoTrackIndex) { playback.engine.currentVideoTrackIndex = $0 }
        trackMenu("Audio Tracks", names: playback.engine.audioTrackNames, ids: playback.engine.audioTrackIndexes,
                  current: playback.engine.currentAudioTrackIndex) { playback.engine.currentAudioTrackIndex = $0 }
        trackMenu("Embedded Subtitles", names: playback.engine.videoSubTitlesNames, ids: playback.engine.videoSubTitlesIndexes,
                  current: playback.engine.currentVideoSubTitleIndex) { id in
            selectingSubtitle()
            playback.engine.currentVideoSubTitleIndex = id
        }
    }
    private func trackMenu(_ title: String, names: [Any], ids: [Any], current: Int32,
                           change: @escaping (Int32) -> Void) -> some View {
        Menu(title) {
            ForEach(0..<min(names.count, ids.count), id: \.self) { i in
                if let name = names[i] as? String, let number = ids[i] as? NSNumber {
                    Button { change(number.int32Value) } label: {
                        if number.int32Value == current { Label(name, systemImage: "checkmark") }
                        else { Text(name) }
                    }
                }
            }
        }.disabled(ids.isEmpty)
    }
}
