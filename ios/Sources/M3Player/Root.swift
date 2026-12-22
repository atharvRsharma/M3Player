import SwiftUI
import MediaPlayer
import UniformTypeIdentifiers

let appAccent = Color(red: 0, green: 0.667, blue: 1)

enum AppTab: String, CaseIterable, Identifiable, Hashable {
    case slots, music, videos, audiobooks, photos
    var id: String { rawValue }

    var title: String {
        switch self {
        case .slots:      return "Slots"
        case .music:      return "Music"
        case .videos:     return "Videos"
        case .audiobooks: return "Audiobooks"
        case .photos:     return "Photos"
        }
    }

    var symbol: String {
        switch self {
        case .slots:      return "square.grid.2x2.fill"
        case .music:      return "music.note"
        case .videos:     return "film"
        case .audiobooks: return "headphones"
        case .photos:     return "photo.on.rectangle"
        }
    }
}

/// Persistent bottom tab bar (like Apple Music) with a mini player above it, the slots grid as the first tab,
/// and fullscreen over everything.
struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var lib = Library()
    @StateObject private var catalog = MediaCatalog()
    @StateObject private var playlistPictures = PlaylistPictures()
    @StateObject private var photos = PhotosCatalog()
    @StateObject private var player = NowPlaying()
    @State private var editSelection: SongSelection?
    @State private var deleteSelection: SongSelection?
    @State private var tab: AppTab = .slots
    @State private var musicPath = NavigationPath()
    @State private var visited: Set<AppTab> = [.slots]     // tabs are built on first visit, then kept alive

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                ZStack {
                    ForEach(AppTab.allCases) { t in
                        if visited.contains(t) {
                            tabContent(t)
                                .opacity(tab == t ? 1 : 0)
                                .allowsHitTesting(tab == t)
                                .accessibilityHidden(tab != t)
                        }
                    }
                }
                MiniPlayer()
                addBar
                tabBar
            }

            if let t = lib.toast {
                VStack {
                    Spacer()
                    Text(t)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Color(white: 0.2))
                        .clipShape(Capsule())
                        .foregroundColor(.white)
                    Spacer().frame(height: 170)
                }
                .allowsHitTesting(false)
            }

            if lib.fullscreenItem != nil {
                FullscreenPager(lib: lib)
                    .transition(.opacity)
            }
        }
        .environmentObject(lib)
        .environmentObject(catalog)
        .onOpenURL { url in
            guard url.isFileURL, MovieFiles.accepts(url) else {
                lib.add([url]); return
            }
            Task {
                do {
                    let tracks = try await catalog.importFiles([url], movies: true)
                    visited.insert(.videos); tab = .videos
                    lib.fullscreenID = nil
                    player.start(tracks, at: 0)
                    player.expanded = true
                } catch { lib.announce(error.localizedDescription) }
            }
        }
        .environmentObject(playlistPictures)
        .environmentObject(player)
        .task { await catalog.warmAlbums() }
        .onReceive(NotificationCenter.default.publisher(for: .MPMediaLibraryDidChange)) { _ in
            if catalog.loaded.contains(.songs) { Task { await catalog.reload(.songs) } }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            do { _ = try await catalog.scanAlbumFolders() }
            catch { lib.announce(error.localizedDescription) }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(lib.fullscreenID != nil)
        .animation(.easeInOut(duration: 0.15), value: lib.fullscreenID != nil)
        .fullScreenCover(isPresented: $player.expanded) {
            NowPlayingView()
                .environmentObject(catalog)
                .environmentObject(player)
                .environmentObject(lib)
        }
        .sheet(item: $editSelection) { selection in
            SongScanView(tracks: selection.tracks, catalog: catalog)
        }
        .confirmationDialog("Delete \(deleteSelection?.tracks.count ?? 0) selected songs from M3Player?",
                            isPresented: Binding(get: { deleteSelection != nil }, set: { if !$0 { deleteSelection = nil } }),
                            titleVisibility: .visible, presenting: deleteSelection) { selection in
            Button("Delete from Library", role: .destructive) {
                let ids = Set(selection.tracks.map(\.id))
                let albums = catalog.groupsBySource[.albums] ?? []
                do {
                    try catalog.edit { $0.deleteSongs(ids, albums: albums) }
                    catalog.notifyRemovedTracks(ids)
                    catalog.setSelecting(false)
                } catch { lib.announce(error.localizedDescription) }
            }
        } message: { _ in Text("Original files, playlists and Slots are kept.") }
        .environment(\.openMusicDestination, openMusic)
    }

    private func openMusic(_ destination: MusicDestination) {
        visited.insert(.music)
        if tab != .music { musicPath = NavigationPath() }
        tab = .music
        musicPath.append(destination)
        player.expanded = false
    }

    // MARK: tabs

    @ViewBuilder private func tabContent(_ t: AppTab) -> some View {
        switch t {
        case .slots:
            ContentView(lib: lib)
        case .music:
            CatalogTab(title: "Music", modes: [
                TabMode(name: "All", source: .albums, layout: .all),
                TabMode(name: "Artists", source: .albums, layout: .artists),
                TabMode(name: "Albums", source: .albums, layout: .groups),
                TabMode(name: "Playlists", source: .playlists, layout: .groups),
                TabMode(name: "Songs", source: .songs, layout: .flat),
            ], catalog: catalog, musicPath: $musicPath)
        case .videos:
            CatalogTab(title: "Videos", modes: [
                TabMode(name: "Movies", source: .movies, layout: .flat),
                TabMode(name: "TV Shows", source: .tvShows, layout: .groups),
                TabMode(name: "Home", source: .homeVideos, layout: .flat),
                TabMode(name: "Music Videos", source: .musicVideos, layout: .flat),
            ], catalog: catalog)
        case .audiobooks:
            CatalogTab(title: "Audiobooks", modes: [
                TabMode(name: "Audiobooks", source: .audiobooks, layout: .groups),
            ], catalog: catalog)
        case .photos:
            PhotosTab(photos: photos)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases) { t in
                Button {
                    visited.insert(t)
                    tab = t
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.symbol)
                            .font(.system(size: 20))
                            .overlay(alignment: .topTrailing) {
                                if t == .slots && !lib.allItems.isEmpty {
                                    Text("\(lib.allItems.count)")
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(appAccent)
                                        .clipShape(Capsule())
                                        .foregroundColor(.black)
                                        .offset(x: 10, y: -5)
                                }
                            }
                        Text(t.title).font(.system(size: 10))
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundColor(tab == t ? appAccent : .gray)
                }
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 2)
        .background(Color(white: 0.1).ignoresSafeArea(edges: .bottom))
    }

    // MARK: adding from the library tabs (selection mode)

    private var pickCount: Int {
        switch tab {
        case .slots:  return 0
        case .photos: return photos.picks.count
        default:      return catalog.picks.count
        }
    }

    @ViewBuilder private var addBar: some View {
        if pickCount > 0 {
            HStack(spacing: 10) {
                Button {
                    if tab == .photos { photos.clearPicks() } else { catalog.clearPicks() }
                } label: {
                    Text("Clear")
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .background(Color(white: 0.2))
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
                Button {
                    addPicked()
                } label: {
                    Text("Add \(pickCount) to \(lib.spaceName)")
                        .bold()
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(appAccent)
                        .foregroundColor(.black)
                        .cornerRadius(10)
                }
                if tab != .photos {
                    Menu {
                        if tab == .music && catalog.pickedTracks().allSatisfy({ $0.kind == .audio }) {
                            Button("Edit Artwork or Song Metadata…") { editSelection = SongSelection(catalog.pickedTracks()) }
                            Button("Delete Selected Songs…", role: .destructive) { deleteSelection = SongSelection(catalog.pickedTracks()) }
                            Divider()
                        }
                        QueueActions(tracks: catalog.pickedTracks())
                    } label: {
                        Label("Actions for selected tracks", systemImage: "ellipsis.circle")
                            .labelStyle(.iconOnly).padding(10)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color(white: 0.1))
        }
    }

    private func addPicked() {
        let n = pickCount
        if tab == .photos {
            Task {
                await photos.addPicked(to: lib)
                lib.announce("Added \(n) to \(lib.spaceName)")
            }
        } else {
            lib.addTracks(catalog.pickedTracks())
            catalog.setSelecting(false)
            lib.announce("Added \(n) to \(lib.spaceName)")
        }
    }
}
