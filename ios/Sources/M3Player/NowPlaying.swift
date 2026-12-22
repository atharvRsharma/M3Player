import SwiftUI
import AVFoundation
import AVKit
import MediaPlayer

/// The "normal" player: tap a song / episode in the library tabs and it plays here (queue = the list you tapped in),
/// with a mini player above the tab bar and a full player screen. Separate from the slots.
final class NowPlaying: ObservableObject {
    enum RepeatMode { case off, all, one }

    struct Entry: Identifiable {
        let id = UUID()
        var track: MediaTrack
        var manual = false
    }

    @Published private(set) var queue: [Entry] = []
    private var ordered: [Entry] = []
    @Published private(set) var shuffled = UserDefaults.standard.bool(forKey: "music.shuffle") {
        didSet { UserDefaults.standard.set(shuffled, forKey: "music.shuffle") }
    }
    @Published private(set) var sourceQuality: String?
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var time: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var repeatMode: RepeatMode = .off {
        didSet {
            let command = MPRemoteCommandCenter.shared().changeRepeatModeCommand
            switch repeatMode {
            case .off: command.currentRepeatType = .off
            case .all: command.currentRepeatType = .all
            case .one: command.currentRepeatType = .one
            }
        }
    }
    @Published var expanded = false

    let player = AVPlayer()
    private(set) var container: ContainerPlayback?
    @Published private(set) var movieFailed = false
    let lyrics = LyricsStore()
    private var timeToken: Any?
    private var rateObs: NSKeyValueObservation?
    private var endObs: NSObjectProtocol?
    private var metadataObserver: NSObjectProtocol?
    private var removalObserver: NSObjectProtocol?
    private var artworkID: UInt64?
    private var lockArtwork: MPMediaItemArtwork?
    @Published private(set) var cover: UIImage?
    private let covers = NSCache<NSNumber, UIImage>()
    private var coverTasks: [UInt64: Task<Void, Never>] = [:]
    private var missingCovers: Set<UInt64> = []

    var current: MediaTrack? { queue.indices.contains(index) ? queue[index].track : nil }
    var upcoming: ArraySlice<Entry> { queue.dropFirst(index + 1) }

    init() {
        covers.countLimit = 12
        covers.totalCostLimit = 48 * 1024 * 1024
        player.actionAtItemEnd = .pause
        rateObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            DispatchQueue.main.async {
                guard self?.container == nil else { return }
                self?.isPlaying = playing
                self?.updateInfo()
            }
        }
        timeToken = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] t in
            if self?.container == nil, t.seconds.isFinite { self?.time = t.seconds }
        }
        endObs = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] n in
            guard let self, let it = n.object as? AVPlayerItem, it === self.player.currentItem else { return }
            self.ended()
        }
        metadataObserver = NotificationCenter.default.addObserver(forName: .mediaCoverChanged, object: nil, queue: .main) { [weak self] note in
            guard let self, let changed = note.userInfo?["track"] as? MediaTrack else { return }
            for i in self.ordered.indices where self.ordered[i].track.id == changed.id { self.ordered[i].track = changed }
            for i in self.queue.indices where self.queue[i].track.id == changed.id { self.queue[i].track = changed }
            self.covers.removeObject(forKey: NSNumber(value: changed.id))
            self.coverTasks.removeValue(forKey: changed.id)?.cancel()
            self.missingCovers.remove(changed.id)
            if self.current?.id == changed.id { self.artworkID = nil }
            self.updateInfo()
        }
        removalObserver = NotificationCenter.default.addObserver(forName: .libraryTracksRemoved, object: nil, queue: .main) { [weak self] note in
            guard let ids = note.object as? Set<UInt64> else { return }
            self?.removeLibraryTracks(ids)
        }
        setupRemote()
    }

    deinit {
        if let t = timeToken { player.removeTimeObserver(t) }
        if let o = endObs { NotificationCenter.default.removeObserver(o) }
        if let metadataObserver { NotificationCenter.default.removeObserver(metadataObserver) }
        if let removalObserver { NotificationCenter.default.removeObserver(removalObserver) }
        for task in coverTasks.values { task.cancel() }
    }

    // MARK: transport

    private func removeLibraryTracks(_ ids: Set<UInt64>) {
        guard let track = current else { return }
        if ids.contains(track.id) {
            container?.ended = nil
            container?.changed = nil
            container = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
            for task in coverTasks.values { task.cancel() }
            coverTasks.removeAll()
            missingCovers.removeAll()
            artworkID = nil
            lockArtwork = nil
            cover = nil
            ordered = []
            queue = []
            index = 0
            time = 0
            duration = 0
            isPlaying = false
            movieFailed = false
            sourceQuality = nil
            expanded = false
        } else {
            let playingID = queue[index].id
            ordered.removeAll { ids.contains($0.track.id) }
            queue.removeAll { ids.contains($0.track.id) }
            index = queue.firstIndex { $0.id == playingID } ?? 0
        }
        updateInfo()
    }

    func start(_ tracks: [MediaTrack], at i: Int, shuffle: Bool = false) {
        guard !tracks.isEmpty else { return }
        ordered = tracks.map { Entry(track: $0) }
        if shuffle { shuffled = true }
        index = min(max(i, 0), tracks.count - 1)
        queue = ordered
        if shuffle {
            queue.shuffle()
            index = 0
        } else if shuffled {
            shuffleAroundCurrent()
        }
        if current?.kind == .video { expanded = true }
        loadCurrent()
    }

    func jump(to id: UUID) {
        guard let i = queue.firstIndex(where: { $0.id == id }) else { return }
        index = i
        loadCurrent()
    }

    func toggleShuffle() {
        shuffled.toggle()
        if queue.indices.contains(index) {
            let requested = upcoming.filter(\.manual)
            let remaining = Set(upcoming.filter { !$0.manual }.map(\.id))
            var automatic = ordered.filter { remaining.contains($0.id) }
            if shuffled { automatic.shuffle() }
            queue = Array(queue.prefix(index + 1)) + requested + automatic
        }
        MPRemoteCommandCenter.shared().changeShuffleModeCommand.currentShuffleType = shuffled ? .items : .off
        updateInfo()
    }

    private func shuffleAroundCurrent() {
        let current = queue[index]
        var rest = queue.filter { $0.id != current.id }
        let original = rest.map(\.id)
        rest.shuffle()
        if rest.count > 1 && rest.map(\.id) == original { rest.swapAt(0, 1) }
        queue = [current] + rest
        index = 0
    }

    func enqueue(_ tracks: [MediaTrack], next: Bool) {
        guard !tracks.isEmpty else { return }
        guard current != nil else {
            start([tracks[0]], at: 0)
            if tracks.count > 1 { enqueue(Array(tracks.dropFirst()), next: false) }
            return
        }
        let entries = tracks.map { Entry(track: $0, manual: true) }
        let insertion = next ? index + 1 : index + 1 + upcoming.prefix(while: { $0.manual }).count
        ordered.append(contentsOf: entries)
        queue.insert(contentsOf: entries, at: insertion)
        updateInfo()
    }

    func removeUpcoming(_ ids: Set<UUID>) {
        let removed = ids.intersection(upcoming.map(\.id))
        ordered.removeAll { removed.contains($0.id) }
        queue.removeAll { removed.contains($0.id) }
        updateInfo()
    }

    func moveUpcoming(_ displayed: [Entry], from offsets: IndexSet, to destination: Int) {
        let ids = Set(displayed.map(\.id))
        let positions = queue.indices.filter { $0 > index && ids.contains(queue[$0].id) }
        guard positions.map({ queue[$0].id }) == displayed.map(\.id) else { return }
        var tail = displayed
        tail.move(fromOffsets: offsets, toOffset: destination)
        let remaining = Set(tail.map(\.id))
        ordered.removeAll { remaining.contains($0.id) }
        ordered.append(contentsOf: tail)
        for (position, entry) in zip(positions, tail) { queue[position] = entry }
    }

    private func loadCurrent() {
        guard let t = current else { return }
        container = nil
        movieFailed = false
        time = 0
        duration = t.duration
        sourceQuality = nil
        if MovieFiles.usesVLC(t.url) || AudioFiles.usesVLC(t.url) {
            player.replaceCurrentItem(with: nil)
            let playback = ContainerPlayback(url: t.url)
            container = playback
            playback.changed = { [weak self, weak playback] in
                guard let self, let playback, self.container === playback else { return }
                self.time = max(0, playback.seconds)
                self.duration = max(t.duration, playback.duration)
                self.movieFailed = playback.engine.state == .error
                if self.isPlaying != playback.engine.isPlaying {
                    self.isPlaying = playback.engine.isPlaying
                    self.updateInfo()
                }
            }
            playback.ended = { [weak self] in self?.ended() }
            if t.kind == .audio { sourceQuality = "FLAC" }
            if expanded && t.kind == .video { playback.startOnScreen() } else { play() }
            updateInfo()
            return
        }
        let item = AVPlayerItem(url: t.url)
        player.replaceCurrentItem(with: item)
        if t.kind == .audio {
            Task { @MainActor [weak self] in
                let quality = await audioSourceQuality(item.asset)
                guard self?.player.currentItem === item else { return }
                self?.sourceQuality = quality
            }
        }
        player.play()
        updateInfo()
    }

    func toggle() {
        if isPlaying {
            pause()
        } else {
            if duration > 0, time >= duration - 0.3 { seek(0) }
            play()
        }
    }

    private func play() {
        if let container { container.engine.play() } else { player.play() }
    }
    private func pause() {
        if let container { container.engine.pause() } else { player.pause() }
    }

    func next() {
        guard !queue.isEmpty else { return }
        if index + 1 < queue.count {
            index += 1
        } else if repeatMode == .all {
            index = 0
        } else {
            return
        }
        loadCurrent()
    }

    func previous() {
        if time > 3 || (index == 0 && repeatMode != .all) { seek(0); return }
        guard !queue.isEmpty else { return }
        index = index == 0 ? queue.count - 1 : index - 1
        loadCurrent()
    }

    func seek(_ s: Double) {
        time = s
        if let container { container.seek(s) }
        else { player.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        updateInfo()
    }

    func cycleRepeat() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    private func ended() {
        switch repeatMode {
        case .one:
            seek(0)
            play()
        case .all, .off:
            next()
        }
    }

    // MARK: lock screen / control centre

    private func setupRemote() {
        let c = MPRemoteCommandCenter.shared()
        c.changeShuffleModeCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let enabled = event.shuffleType != .off
            DispatchQueue.main.async {
                if let self, self.shuffled != enabled { self.toggleShuffle() }
            }
            return .success
        }
        c.changeRepeatModeCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            let mode: RepeatMode
            switch event.repeatType {
            case .all: mode = .all
            case .one: mode = .one
            default: mode = .off
            }
            DispatchQueue.main.async { self?.repeatMode = mode }
            return .success
        }
        c.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.play() }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.pause() }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.toggle() }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.next() }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.previous() }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            if let e = e as? MPChangePlaybackPositionCommandEvent {
                DispatchQueue.main.async { self?.seek(e.positionTime) }
            }
            return .success
        }
    }

    private func updateInfo() {
        guard let t = current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: t.artist,
            MPMediaItemPropertyAlbumTitle: t.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyPlaybackQueueIndex: index,
            MPNowPlayingInfoPropertyPlaybackQueueCount: queue.count,
        ]
        refreshCovers()
        if let lockArtwork { info[MPMediaItemPropertyArtwork] = lockArtwork }
        MPRemoteCommandCenter.shared().changeShuffleModeCommand.currentShuffleType = shuffled ? .items : .off
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func refreshCovers() {
        guard let current else { return }
        let neighbors = queue[max(0, index - 1)..<min(queue.count, index + 4)]
        let wanted = Set(neighbors.map(\.track.id))
        for id in Array(coverTasks.keys) where !wanted.contains(id) {
            coverTasks.removeValue(forKey: id)?.cancel()
        }
        missingCovers.formIntersection(wanted)
        if artworkID != current.id {
            if let image = covers.object(forKey: NSNumber(value: current.id)) {
                displayCover(image, for: current.id)
            } else if missingCovers.contains(current.id) {
                displayCover(nil, for: current.id)
            }
            // On a miss, leave the displayed image in place until this track resolves.
        }
        for track in [current] + neighbors.filter({ $0.track.id != current.id }).map(\.track) {
            let id = track.id
            if id == current.id && artworkID == id { continue }
            guard coverTasks[id] == nil, !missingCovers.contains(id),
                  covers.object(forKey: NSNumber(value: id)) == nil else { continue }
            coverTasks[id] = Task(priority: id == current.id ? .userInitiated : .utility) { @MainActor [weak self] in
                let image = await ArtCache.playbackCover(track)
                guard !Task.isCancelled, let self else { return }
                self.coverTasks.removeValue(forKey: id)
                if let image {
                    let pixels = image.cgImage
                    self.covers.setObject(image, forKey: NSNumber(value: id),
                                          cost: (pixels?.bytesPerRow ?? 0) * (pixels?.height ?? 0))
                } else { self.missingCovers.insert(id) }
                if self.current?.id == id {
                    self.displayCover(image, for: id)
                    self.updateInfo()
                }
            }
        }
    }

    private func displayCover(_ image: UIImage?, for id: UInt64) {
        artworkID = id
        cover = image
        lockArtwork = image.map { picture in
            MPMediaItemArtwork(boundsSize: picture.size) { _ in picture }
        }
    }
}

private struct PlaybackCover: View {
    let image: UIImage?
    var icon = "music.note"
    var fit = false
    var body: some View {
        Color(white: 0.15).overlay {
            if let image { Image(uiImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill) }
            else { Image(systemName: icon).foregroundColor(.gray) }
        }.clipped().cornerRadius(6)
    }
}

// MARK: - Mini player (sits above the tab bar, like Apple Music)

struct MiniPlayer: View {
    @EnvironmentObject var np: NowPlaying

    var body: some View {
        if let t = np.current {
            HStack(spacing: 12) {
                PlaybackCover(image: np.cover, icon: t.kind == .video ? "film" : "music.note")
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.title).font(.subheadline).lineLimit(1)
                    if !t.artist.isEmpty {
                        Text(t.artist).font(.caption).foregroundColor(.gray).lineLimit(1)
                    }
                }
                Spacer()
                Button { np.toggle() } label: {
                    Image(systemName: np.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3).frame(width: 38, height: 38)
                }
                Button { np.next() } label: {
                    Image(systemName: "forward.fill").font(.title3).frame(width: 38, height: 38)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(white: 0.14))
            .foregroundColor(.white)
            .overlay(alignment: .top) {
                GeometryReader { g in
                    Rectangle()
                        .fill(appAccent)
                        .frame(width: g.size.width * CGFloat(np.duration > 0 ? min(np.time / np.duration, 1) : 0), height: 2)
                }
                .frame(height: 2)
            }
            .contentShape(Rectangle())
            .onTapGesture { np.expanded = true }
        }
    }
}

// MARK: - Full player

struct NowPlayingView: View {
    @EnvironmentObject var catalog: MediaCatalog
    @State private var editing: MediaTrack?
    @EnvironmentObject var np: NowPlaying
    @EnvironmentObject var lib: Library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrubbing = false
    @State private var scrubTime = 0.0
    @State private var showQueue = false
    @State private var showQuality = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let current = np.current {
                let t = catalog.local.decorated(current)
                if t.kind == .video {
                    MoviePlayerScreen(track: t, catalog: catalog).id(t.id)
                } else {
                    GeometryReader { bounds in
                        if bounds.size.height < 450 {
                            ScrollView { playerContent(t).frame(width: bounds.size.width, height: 560) }
                        } else {
                            playerContent(t).frame(width: bounds.size.width, height: bounds.size.height)
                        }
                    }
                }
            }
        }
        .foregroundColor(.white)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showQueue) { UpNextView().environmentObject(np) }
        .sheet(isPresented: $showQuality) { qualitySheet }
        .sheet(item: $editing) { MediaInfoView(track: $0, catalog: catalog) }
    }

    private var minimizeDrag: some Gesture {
        DragGesture(minimumDistance: 16).onEnded { drag in
            let y = drag.translation.height
            if y > 40 && y > abs(drag.translation.width) && drag.predictedEndTranslation.height > 80 { dismiss() }
        }
    }

    private func playerContent(_ t: MediaTrack) -> some View {
        VStack(spacing: 12) {
                    HStack {
                        Spacer()
                        if t.kind == .audio, AVPictureInPictureController.isPictureInPictureSupported() {
                            AudioPiPButton(player: np.player, title: t.title, artwork: np.cover)
                                .frame(width: 44, height: 44)
                        }
                        Menu {
                            Button("Info / Metadata") { editing = t }
                            if t.kind == .audio {
                                SongNavigationActions(track: t)
                                Button { showQuality = true } label: { Label("Audio Quality", systemImage: "waveform") }
                            }
                            Button {
                                lib.addTracks([t])
                                lib.announce("Added to \(lib.spaceName)")
                            } label: { Label("Add to Slots", systemImage: "plus.square.on.square") }
                        } label: {
                            Image(systemName: "ellipsis.circle").font(.title2).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Track options")
                    }
                    .padding(.horizontal)
                    .overlay {
                        Button { dismiss() } label: {
                            Capsule().fill(Color.gray).frame(width: 38, height: 5)
                                .frame(width: 60, height: 44).contentShape(Rectangle())
                        }.accessibilityLabel("Minimize player")
                    }
                    .contentShape(Rectangle()).simultaneousGesture(minimizeDrag)

                        GeometryReader { space in
                            let side = max(0, min(space.size.width - 48, space.size.height))
                            PlaybackCover(image: np.cover, fit: true)
                                .frame(width: side, height: side)
                                .scaleEffect(np.isPlaying ? 1 : 0.91)
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: np.isPlaying)
                                .frame(width: space.size.width, height: space.size.height)
                        }
                        .contentShape(Rectangle()).simultaneousGesture(minimizeDrag)
                    VStack(spacing: 4) {
                        Text(t.title).font(.title3.bold()).multilineTextAlignment(.center).lineLimit(2)
                        if !t.artist.isEmpty { Text(t.artist).foregroundColor(.gray).lineLimit(1) }
                    }
                    .padding(.horizontal)

                    scrubber
                    controls
                    HStack(spacing: 10) {
                        Image(systemName: "speaker.fill").frame(width: 24)
                        SystemVolumeSlider().frame(maxWidth: .infinity).frame(height: 32)
                        Image(systemName: "speaker.wave.3.fill").frame(width: 24)
                    }
                    .foregroundColor(.gray)
                    .padding(.horizontal, 24)
                    HStack {
                        LyricsControls(track: t, store: np.lyrics).id(t.id).frame(maxWidth: .infinity)
                        OutputPicker().frame(width: 44, height: 44).frame(maxWidth: .infinity)
                        Button { showQueue = true } label: {
                            Label("Up Next", systemImage: "list.bullet").labelStyle(.iconOnly)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 6)
        }
    }

    private var qualitySheet: some View {
            NavigationStack {
                VStack(spacing: 12) {
                    Text(np.current?.title ?? "").font(.headline)
                    if let quality = np.sourceQuality { Text(quality) }
                    else if np.current?.kind == .audio { ProgressView("Reading audio format…") }
                    else { Text("No audio track selected.") }
                }.padding()
                .navigationTitle("Audio Quality")
                .toolbar { Button("Done") { showQuality = false } }
            }.presentationDetents([.medium])
    }

    private var scrubber: some View {
        VStack(spacing: 2) {
            Slider(
                value: Binding(get: { scrubbing ? scrubTime : np.time }, set: { scrubTime = $0 }),
                in: 0...max(np.duration, 1),
                onEditingChanged: { editing in
                    if editing {
                        scrubTime = np.time
                        scrubbing = true
                    } else {
                        np.seek(scrubTime)
                        scrubbing = false
                    }
                }
            )
            .tint(appAccent)
            HStack {
                Text(timeString(scrubbing ? scrubTime : np.time))
                Spacer()
                Text(timeString(np.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.gray)
        }
        .padding(.horizontal, 24)
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 32) {
                Button { np.previous() } label: { Image(systemName: "backward.fill").font(.title).frame(width: 48, height: 48) }
                Button { np.toggle() } label: {
                    Image(systemName: np.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 64))
                }
                Button { np.next() } label: { Image(systemName: "forward.fill").font(.title).frame(width: 48, height: 48) }
            }
            HStack(spacing: 36) {
                Button { np.cycleRepeat() } label: {
                    Image(systemName: np.repeatMode == .one ? "repeat.1" : "repeat")
                        .font(.title3).frame(width: 48, height: 44)
                        .foregroundColor(np.repeatMode == .off ? .gray : appAccent)
                }.accessibilityLabel("Repeat \(String(describing: np.repeatMode))")
                Button { np.toggleShuffle() } label: {
                    Image(systemName: "shuffle").font(.title3).frame(width: 48, height: 44)
                        .foregroundColor(np.shuffled ? appAccent : .gray)
                }.accessibilityLabel(np.shuffled ? "Shuffle on" : "Shuffle off")
            }.buttonStyle(InstantModeStyle())
        }
    }

    private func timeString(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "0:00" }
        let t = Int(s)
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }
}

struct InstantModeStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle()).transaction { $0.animation = nil; $0.disablesAnimations = true }
    }
}

private struct OutputPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        return picker
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

private struct SystemVolumeSlider: UIViewRepresentable {
    final class SliderOnlyView: MPVolumeView {
        override func routeButtonRect(forBounds bounds: CGRect) -> CGRect { .zero }
        override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect { bounds }
    }

    func makeUIView(context: Context) -> SliderOnlyView {
        let view = SliderOnlyView()
        view.tintColor = .white
        return view
    }
    func updateUIView(_ view: SliderOnlyView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SliderOnlyView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 160, height: proposal.height ?? 32)
    }
}

struct UpNextView: View {
    @EnvironmentObject var np: NowPlaying
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let current = np.current {
                    Section("Now Playing") {
                        row(current)
                        HStack {
                            Button { np.toggleShuffle() } label: {
                                Label("Shuffle", systemImage: "shuffle").foregroundColor(np.shuffled ? appAccent : .gray)
                            }
                            Spacer()
                            Button { np.cycleRepeat() } label: {
                                Label("Repeat \(String(describing: np.repeatMode))", systemImage: np.repeatMode == .one ? "repeat.1" : "repeat")
                                    .foregroundColor(np.repeatMode == .off ? .gray : appAccent)
                            }
                        }.buttonStyle(InstantModeStyle())
                    }
                }
                ForEach([true, false], id: \.self) { manual in
                    let entries = np.upcoming.filter { $0.manual == manual }
                    if !entries.isEmpty {
                        Section(manual ? "Manually Queued" : "Continue Playing") {
                            ForEach(entries) { entry in
                                Button { np.jump(to: entry.id) } label: { row(entry.track) }
                                    .buttonStyle(.plain)
                            }
                            .onDelete { offsets in np.removeUpcoming(Set(offsets.map { entries[$0].id })) }
                            .onMove { offsets, destination in np.moveUpcoming(entries, from: offsets, to: destination) }
                        }
                    }
                }
                if np.upcoming.isEmpty && np.repeatMode != .all { Text("Nothing queued").foregroundColor(.secondary) }
                if np.repeatMode == .all {
                    Section("Then Repeat") {
                        ForEach(np.queue.prefix(np.index + 1)) { entry in
                            Button { np.jump(to: entry.id) } label: { row(entry.track) }.buttonStyle(.plain)
                        }
                    }
                }
                if !np.upcoming.isEmpty {
                    Button("Clear Upcoming", role: .destructive) {
                        np.removeUpcoming(Set(np.upcoming.map(\.id)))
                    }
                }
            }
            .navigationTitle("Playing Queue")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func row(_ track: MediaTrack) -> some View {
        HStack {
            ArtView(item: track, size: 40, icon: "music.note")
            VStack(alignment: .leading) {
                Text(track.title).lineLimit(1)
                Text(track.artist).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
        }
    }
}
