import SwiftUI
import AVFoundation

struct MoviePlayerScreen: View {
    let track: MediaTrack
    @ObservedObject var catalog: MediaCatalog
    @EnvironmentObject private var np: NowPlaying
    @EnvironmentObject private var lib: Library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var controls = true
    @State private var fillScreen = false
    @State private var options = false
    @State private var interaction = 0
    @State private var dragging = false
    @State private var position = 0.0
    @State private var panel: Panel?
    @State private var cues: [SubCue] = []
    @State private var audio: AVMediaSelectionGroup?
    @State private var subtitles: AVMediaSelectionGroup?

    private enum Panel: String, Identifiable {
        case tracks, info, queue
        var id: Self { self }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { screen in
                Group {
                    if let playback = np.container {
                        ContainerVideoView(playback: playback)
                    } else {
                        PlayerLayerView(player: np.player, allowsPiP: true)
                    }
                }
                .frame(width: screen.size.width, height: screen.size.height)
                .scaleEffect(videoScale(in: screen.size))
            }.ignoresSafeArea().clipped()
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded {
                controls.toggle()
                interaction += 1
            })
            if let caption = cues.first(where: { $0.start <= np.time && np.time < $0.end }) {
                VStack {
                    Spacer()
                    Text(caption.text).font(.headline).multilineTextAlignment(.center)
                        .padding(4).background(.black.opacity(0.75))
                }.padding(.horizontal).padding(.bottom, controls ? 115 : 12).allowsHitTesting(false)
            }
            if np.movieFailed { Text("Couldn’t decode this movie.").allowsHitTesting(false) }
            if controls {
                VStack(spacing: 0) {
                    HStack {
                        icon("chevron.down", "Minimize movie") { dismiss() }
                        Text(track.title).font(.headline).lineLimit(1)
                        Spacer()
                        icon(fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                             fillScreen ? "Fit video" : "Fill screen") { fillScreen.toggle() }
                        icon("ellipsis.circle", "Movie options") { options = true }
                    }.padding(.horizontal).background(.black.opacity(0.65))
                    Spacer()
                    HStack(spacing: 30) {
                        icon("gobackward.10", "Back ten seconds") { skip(-10) }
                        icon(np.isPlaying ? "pause.fill" : "play.fill", np.isPlaying ? "Pause" : "Play") {
                            np.toggle()
                        }
                        icon("goforward.10", "Forward ten seconds") { skip(10) }
                    }.font(.title).padding(6).background(.black.opacity(0.55), in: Capsule())
                    Spacer()
                    VStack(spacing: 2) {
                        HStack {
                            Text(clock(dragging ? position : np.time))
                            Slider(value: Binding(get: {
                                min(max(0, dragging ? position : np.time), max(1, np.duration))
                            }, set: { position = $0 }), in: 0...max(1, np.duration), onEditingChanged: { editing in
                                if editing { position = np.time } else { np.seek(position) }
                                dragging = editing
                                interaction += 1
                            }).disabled(np.duration <= 0).accessibilityLabel("Movie position")
                            Text(clock(np.duration))
                        }.font(.caption.monospacedDigit())
                        HStack {
                            Button { panel = .tracks } label: {
                                Label("Audio & Subtitles", systemImage: "captions.bubble")
                            }
                            Spacer()
                            icon("backward.end.fill", "Previous") { np.previous() }
                            icon("forward.end.fill", "Next") { np.next() }
                        }
                    }.padding(.horizontal).padding(.vertical, 6).background(.black.opacity(0.7))
                }
            }
        }
        .foregroundColor(.white).tint(.orange)
        .statusBarHidden(!controls)
        .onChange(of: np.isPlaying) { playing in
            if !playing { controls = true }
            interaction += 1
        }
        .onChange(of: panel) { _ in interaction += 1 }
        .onChange(of: options) { _ in interaction += 1 }
        .confirmationDialog("Movie options", isPresented: $options) {
            Button("Info / Metadata") { panel = .info }
            Button("Up Next") { panel = .queue }
            Button("Add to Slots") {
                lib.addTracks([track]); lib.announce("Added to \(lib.spaceName)")
            }
        }
        .task(id: interaction) {
            guard controls, np.isPlaying, !dragging, panel == nil, !options, !voiceOver else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            controls = false
        }
        .task {
            if np.container == nil, let asset = np.player.currentItem?.asset {
                audio = try? await asset.loadMediaSelectionGroup(for: .audible)
                subtitles = try? await asset.loadMediaSelectionGroup(for: .legible)
            }
            if !UserDefaults.standard.bool(forKey: externalDisabledKey) { loadSavedSubtitles() }
        }
        .sheet(item: $panel) { sheet in
            switch sheet {
            case .info: MediaInfoView(track: track, catalog: catalog)
            case .queue: UpNextView().environmentObject(np)
            case .tracks: tracksPanel
            }
        }
    }

    @State private var findingSubtitles = false
    private var externalDisabledKey: String { "movie.externalSubtitlesOff.\(track.id)" }
    private var tracksPanel: some View {
        NavigationStack {
            List {
                Section("In this movie") {
                    if let playback = np.container {
                        ContainerTrackMenus(playback: playback) { useExternal([]) }
                    } else {
                        nativeMenu("Audio Tracks", group: audio, captions: false)
                        nativeMenu("Embedded Subtitles", group: subtitles, captions: true)
                    }
                }
                Section("External subtitles") {
                    if FileManager.default.fileExists(atPath: MovieSubtitles.file(track.id).path) {
                        Button(cues.isEmpty ? "Use Saved SRT" : "Turn Saved SRT Off") {
                            if cues.isEmpty { loadSavedSubtitles() } else { useExternal([]) }
                        }
                    }
                    Button("Find, Download or Import Subtitles") { findingSubtitles = true }
                }
            }.navigationTitle("Audio & Subtitles").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { panel = nil } }
            .sheet(isPresented: $findingSubtitles) {
                MovieSubtitles(track: track, cues: Binding(get: { cues }, set: useExternal))
            }
        }.presentationDetents([.medium, .large])
    }

    private func useExternal(_ new: [SubCue]) {
        cues = new
        UserDefaults.standard.set(new.isEmpty, forKey: externalDisabledKey)
        guard !new.isEmpty else { return }
        np.container?.engine.currentVideoSubTitleIndex = -1
        if let subtitles { np.player.currentItem?.select(nil, in: subtitles) }
    }
    private func loadSavedSubtitles() {
        if let data = try? Data(contentsOf: MovieSubtitles.file(track.id)) { useExternal(SRT.parse(data)) }
    }
    private func nativeMenu(_ title: String, group: AVMediaSelectionGroup?, captions: Bool) -> some View {
        Menu(title) {
            if let group, let item = np.player.currentItem {
                if captions { Button("Off") { useExternal([]); item.select(nil, in: group) } }
                ForEach(group.options, id: \.self) { option in
                    Button {
                        if captions { useExternal([]) }
                        item.select(option, in: group)
                    } label: {
                        if item.currentMediaSelection.selectedMediaOption(in: group) == option {
                            Label(option.displayName, systemImage: "checkmark")
                        } else { Text(option.displayName) }
                    }
                }
            }
        }.disabled(group?.options.isEmpty != false)
    }
    private func icon(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button { interaction += 1; action() } label: {
            Image(systemName: symbol).frame(width: 44, height: 44)
        }.accessibilityLabel(title)
    }
    private func skip(_ seconds: Double) {
        np.seek(max(0, min(np.time + seconds, np.duration)))
    }
    private func videoScale(in screen: CGSize) -> CGFloat {
        let size = np.container?.engine.videoSize ?? np.player.currentItem?.presentationSize ?? .zero
        guard fillScreen, size.width > 0, size.height > 0, screen.width > 0, screen.height > 0 else { return 1 }
        let x = screen.width / size.width
        let y = screen.height / size.height
        return max(x, y) / min(x, y)
    }
    private func clock(_ value: Double) -> String {
        let n = value.isFinite ? Int(max(0, value)) : 0
        return n >= 3600 ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
                         : String(format: "%d:%02d", n / 60, n % 60)
    }
}
