import SwiftUI
import AVKit

/// AVKit supplies the video transport, system PiP button, captions menu and route controls.
struct SystemVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    var subtitle: String? = nil

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        private static var active: Coordinator?
        var retained: AVPlayerViewController?
        var pauseAfterPiP = false
        let subtitleLabel = UILabel()

        static func leavePhotoPage(_ player: AVPlayer) {
            if let active, active.retained?.player === player { active.pauseAfterPiP = true }
            else { player.pause() }
        }

        func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            retained = playerViewController
            Self.active = self
        }
        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            if pauseAfterPiP { playerViewController.player?.pause() }
            retained = nil
            if Self.active === self { Self.active = nil }
        }
        func playerViewController(_ playerViewController: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
            self.playerViewControllerDidStopPictureInPicture(playerViewController)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.delegate = context.coordinator
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.updatesNowPlayingInfoCenter = false
        if let overlay = controller.contentOverlayView {
            let label = context.coordinator.subtitleLabel
            label.translatesAutoresizingMaskIntoConstraints = false
            label.textColor = .white
            label.backgroundColor = UIColor.black.withAlphaComponent(0.7)
            label.textAlignment = .center
            label.numberOfLines = 0
            overlay.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                label.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, multiplier: 0.92),
                label.bottomAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -16)
            ])
        }
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
        context.coordinator.pauseAfterPiP = false
        context.coordinator.subtitleLabel.text = subtitle
        context.coordinator.subtitleLabel.isHidden = subtitle == nil
    }
    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        if coordinator.retained == nil { controller.delegate = nil }
    }
}

/// For audio-only items, feed AVKit a still frame and delegate all transport to the original player.
/// The artwork is a visual surface only: audio is never re-encoded or played by a second player.
struct AudioPiPButton: UIViewRepresentable {
    let player: AVPlayer
    let title: String
    let artwork: UIImage?

    func makeUIView(context: Context) -> AudioPiPView { AudioPiPView(player: player) }
    func updateUIView(_ view: AudioPiPView, context: Context) {
        view.show(title: title, artwork: artwork)
    }
}

final class AudioPiPView: UIView, AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    private static var active: AudioPiPView?
    private let player: AVPlayer
    private let display = AVSampleBufferDisplayLayer()
    private let button = UIButton(type: .system)
    private var controller: AVPictureInPictureController?
    private var ready: NSKeyValueObservation?
    private var rate: NSKeyValueObservation?
    private var jump: NSObjectProtocol?
    private var timebase: CMTimebase?
    private var lastTitle: String?
    private var lastArtwork: UIImage?

    init(player: AVPlayer) {
        self.player = player
        super.init(frame: .zero)
        layer.addSublayer(display)
        addSubview(button)
        button.backgroundColor = .black
        button.tintColor = .white
        button.setImage(UIImage(systemName: "pip.enter"), for: .normal)
        button.accessibilityLabel = "Picture in Picture"
        button.addTarget(self, action: #selector(start), for: .touchUpInside)
        button.isEnabled = false
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
        display.controlTimebase = timebase
        let pip = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: display, playbackDelegate: self))
        controller = pip
        pip.delegate = self
        ready = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] pip, _ in
            DispatchQueue.main.async { self?.button.isEnabled = pip.isPictureInPicturePossible }
        }
        rate = player.observe(\.rate, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.syncClock() }
        }
        jump = NotificationCenter.default.addObserver(forName: .AVPlayerItemTimeJumped, object: nil, queue: .main) { [weak self] note in
            guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
            self.syncClock()
        }
    }
    required init?(coder: NSCoder) { nil }
    deinit { if let jump { NotificationCenter.default.removeObserver(jump) } }
    override func layoutSubviews() {
        super.layoutSubviews()
        display.frame = bounds
        button.frame = bounds
    }

    @objc private func start() {
        syncClock()
        controller?.startPictureInPicture()
    }
    private func syncClock() {
        if let timebase, player.currentTime().isNumeric {
            CMTimebaseSetTime(timebase, time: player.currentTime())
            CMTimebaseSetRate(timebase, rate: Double(player.rate))
        }
        controller?.invalidatePlaybackState()
    }

    func show(title: String, artwork: UIImage?) {
        guard controller != nil, title != lastTitle || artwork !== lastArtwork else { return }
        let width = 480, height = 300
        var pixels: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &pixels) == kCVReturnSuccess,
              let pixels else { return }
        CVPixelBufferLockBaseAddress(pixels, [])
        let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        if let context {
            context.setFillColor(UIColor.black.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            (artwork ?? UIImage(systemName: "music.note")?.withTintColor(.white, renderingMode: .alwaysOriginal))?
                .draw(in: CGRect(x: 130, y: 10, width: 220, height: 220))
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byTruncatingTail
            (title as NSString).draw(in: CGRect(x: 10, y: 244, width: 460, height: 44),
                                     withAttributes: [.font: UIFont.boldSystemFont(ofSize: 26), .foregroundColor: UIColor.white, .paragraphStyle: style])
            UIGraphicsPopContext()
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format) == noErr,
              let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var frame: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &frame) == noErr, let frame else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: true) {
            let sample = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(sample, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        display.flush()
        display.enqueue(frame)
        lastTitle = title
        lastArtwork = artwork
        syncClock()
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) { Self.active = self }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        if Self.active === self { Self.active = nil }
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        playing ? player.play() : player.pause()
    }
    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { player.rate == 0 }
    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        let duration = player.currentItem?.duration ?? .invalid
        return CMTimeRange(start: .zero, duration: duration.isNumeric ? duration : .positiveInfinity)
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        let duration = player.currentItem?.duration.seconds ?? .infinity
        let target = max(0, min(duration.isFinite ? duration : .infinity, player.currentTime().seconds + interval.seconds))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { _ in completionHandler() }
    }
}
