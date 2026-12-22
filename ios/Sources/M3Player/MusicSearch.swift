import SwiftUI

enum MusicDestination: Hashable {
    case albumContaining(UInt64)
    case artist(String)
}

private struct OpenMusicDestinationKey: EnvironmentKey {
    static let defaultValue: (MusicDestination) -> Void = { _ in }
}

extension EnvironmentValues {
    var openMusicDestination: (MusicDestination) -> Void {
        get { self[OpenMusicDestinationKey.self] }
        set { self[OpenMusicDestinationKey.self] = newValue }
    }
}

struct SongNavigationActions: View {
    let track: MediaTrack
    @Environment(\.openMusicDestination) private var open

    var body: some View {
        Button { open(.albumContaining(track.id)) } label: { Label("Go to Album", systemImage: "square.stack") }
        Button { open(.artist(track.artist)) } label: { Label("Go to Artist", systemImage: "music.mic") }
            .disabled(track.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

struct MusicDestinationView: View {
    let destination: MusicDestination
    @ObservedObject var catalog: MediaCatalog

    var body: some View {
        Group {
            if !catalog.loaded.contains(.albums) {
                ProgressView("Reading albums…")
            } else {
                switch destination {
                case .albumContaining(let id):
                    if let albumID = catalog.albumIDForTrack[id], let album = catalog.group(GroupRef(source: .albums, id: albumID)) {
                        GroupDetail(group: album, catalog: catalog, isAlbum: true)
                    } else { Text("This song has no album in your synced library.") }
                case .artist(let artist):
                    let albums = catalog.albumsByArtist[artist.lowercased()] ?? []
                    List {
                        if albums.isEmpty { Text("No synced albums for this artist.") }
                        ForEach(albums) { group in
                            GroupRow(group: group, ref: GroupRef(source: .albums, id: group.id), catalog: catalog)
                        }
                    }.navigationTitle(artist)
                }
            }
        }.task { await catalog.load(.albums) }
    }
}

struct LibrarySearchResults: View {
    let query: String
    @ObservedObject var catalog: MediaCatalog

    var body: some View {
        let songs = (catalog.tracksBySource[.songs] ?? []).filter {
            matches($0.title) || matches($0.artist) || matches($0.album)
        }
        let artists = catalog.artistNames.filter(matches)
        let albums = (catalog.groupsBySource[.albums] ?? []).filter { matches($0.title) || matches($0.subtitle) }
        let playlists = (catalog.groupsBySource[.playlists] ?? []).filter { matches($0.title) }
        List {
            if !songs.isEmpty {
                Section("Songs") {
                    ForEach(songs.indices, id: \.self) { index in
                        SongRow(index: index, context: songs, catalog: catalog, showAlbum: true)
                    }
                }
            }
            if !artists.isEmpty {
                Section("Artists") {
                    ForEach(artists, id: \.self) { name in
                        NavigationLink(value: MusicDestination.artist(name)) {
                            Label(name, systemImage: "music.mic")
                        }
                    }
                }
            }
            groups("Albums", albums, .albums)
            groups("Playlists", playlists, .playlists)
            if !catalog.loaded.isSuperset(of: [.albums, .playlists, .songs]) {
                ProgressView("Searching library…")
            } else if songs.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty {
                Text("No results for “\(query)”").foregroundColor(.secondary)
            }
        }.listStyle(.plain)
    }

    private func matches(_ text: String) -> Bool { text.localizedStandardContains(query) }

    @ViewBuilder private func groups(_ title: String, _ groups: [MediaGroup], _ source: CatalogSource) -> some View {
        if !groups.isEmpty {
            Section(title) {
                ForEach(groups) { group in
                    GroupRow(group: group, ref: GroupRef(source: source, id: group.id), catalog: catalog)
                }
            }
        }
    }
}
