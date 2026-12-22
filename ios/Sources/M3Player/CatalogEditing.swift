import SwiftUI
import UniformTypeIdentifiers
import PhotosUI
import AVFoundation

struct CatalogAddButton: View {
    let source: CatalogSource
    @ObservedObject var catalog: MediaCatalog
    var expanded = false
    var album: MediaGroup? = nil
    @State private var naming = false
    @State private var name = ""
    @State private var picking = false
    @State private var folder = false
    @State private var busy = false
    @EnvironmentObject var lib: Library

    var body: some View {
        Group {
            if source == .movies {
                Menu {
                    Button("Import Movie Files") { folder = false; picking = true }
                    Button("Import Movie Folder") { folder = true; picking = true }
                } label: { Label("Import Movies", systemImage: "plus") }
            } else if source == .albums && !expanded {
                Menu {
                    Button("Add Album…") { folder = true; picking = true }
                    Button("Rescan Albums Folder") {
                        Task {
                            busy = true
                            defer { busy = false }
                            do {
                                let count = try await catalog.scanAlbumFolders()
                                lib.announce(count == 0 ? "Album folders are up to date" : "Added \(count) songs")
                            } catch { lib.announce(error.localizedDescription) }
                        }
                    }
                } label: { Label("Add Albums", systemImage: "plus") }
            } else {
                Button {
                    if source == .playlists { name = ""; naming = true } else { picking = true }
                } label: {
                    let title = source == .playlists ? "Create Playlist" : "Add Songs to \(album?.title ?? "singles")"
                    if expanded { Label(title, systemImage: "plus.circle").frame(maxWidth: .infinity, alignment: .leading) }
                    else { Label(title, systemImage: "plus") }
                }
            }
        }
        .disabled(busy)
        .alert("Create Playlist", isPresented: $naming) {
            TextField("Playlist name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { return }
                do {
                    try catalog.edit { $0.playlists.append(.init(id: .random(in: 1 ... .max), title: title, subtitle: "", tracks: [], latestAddition: Date(), releaseDate: nil, representativeIndex: nil)) }
                } catch { lib.announce(error.localizedDescription) }
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: folder ? [.folder] : (source == .movies ? MovieFiles.pickerTypes : AudioFiles.pickerTypes), allowsMultipleSelection: source != .albums || expanded) { result in
            Task {
                busy = true
                defer { busy = false }
                do {
                    if source == .albums && !expanded {
                        guard let url = try result.get().first else { return }
                        let count = try await catalog.addAlbumFolder(url)
                        lib.announce("Album available · \(count) songs")
                        return
                    }
                    let tracks = try await catalog.importFiles(result.get(), movies: source == .movies, album: album)
                    lib.announce("Imported \(tracks.count)")
                } catch { lib.announce(error.localizedDescription) }
            }
        }
    }
}

struct PlaylistAddButton: View {
    let group: MediaGroup
    @ObservedObject var catalog: MediaCatalog
    @State private var showing = false
    @State private var search = ""
    @State private var selected: [MediaTrack] = []
    @EnvironmentObject var lib: Library
    var body: some View {
        Button { selected = []; search = ""; showing = true } label: {
            Label("Add Songs", systemImage: "plus.circle").frame(maxWidth: .infinity, alignment: .leading)
        }
            .sheet(isPresented: $showing) {
                NavigationStack {
                    List((catalog.tracksBySource[.songs] ?? []).filter {
                        search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.artist.localizedCaseInsensitiveContains(search)
                    }) { t in
                        let present = group.tracks.contains { $0.id == t.id }
                        Button {
                            if let i = selected.firstIndex(where: { $0.id == t.id }) { selected.remove(at: i) }
                            else { selected.append(t) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) { Text(t.title); Text(t.artist).font(.caption) }
                                Spacer()
                                if present || selected.contains(where: { $0.id == t.id }) { Image(systemName: "checkmark") }
                            }
                        }.disabled(present)
                    }
                    .navigationTitle("Add Songs").searchable(text: $search)
                    .toolbar {
                        Button("Cancel") { showing = false }
                        Button("Add \(selected.count)") {
                            do {
                                try catalog.edit { local in
                                    for t in selected {
                                        local.additions[group.id, default: []].append(t.id)
                                        if !t.url.isFileURL { local.playlistSongs[t.id] = t }
                                    }
                                }
                                showing = false
                            } catch { lib.announce(error.localizedDescription) }
                        }.disabled(selected.isEmpty)
                    }.task { await catalog.load(.songs) }
                }
            }
    }
}

struct MediaInfoView: View {
    let track: MediaTrack
    @ObservedObject var catalog: MediaCatalog
    @Environment(\.dismiss) var dismiss
    @State private var title = ""
    @State private var artist = ""
    @State private var query = ""
    @State private var selected: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var results: [CoverResult] = []
    @State private var searchID: UUID?
    @State private var searching = false
    @State private var source = "All"
    @State private var soundCloud = false
    @State private var chosenCover: URL?
    @State private var loadingCover = false
    @State private var loadingPhoto = false
    @State private var saving = false
    @State private var offerLocalSave = false
    @State private var message = ""
    @State private var tags: [String] = []
    nonisolated static func cover(_ id: UInt64) -> URL { LocalCatalog.directory.appendingPathComponent("cover-\(id).jpg") }
    var body: some View {
        NavigationStack {
            Form {
                Section("Metadata") {
                    TextField("Title", text: $title)
                    TextField(track.kind == .video ? "Director" : "Artist", text: $artist)
                    if !track.album.isEmpty { LabeledContent("Album", value: track.album) }
                    if let fields = catalog.local.info[track.id]?.albumTags {
                        ForEach(fields.keys.filter { $0 != "ALBUM" }.sorted(), id: \.self) { key in
                            LabeledContent(AlbumScanView.fieldNames[key] ?? key, value: fields[key] ?? "")
                        }
                    }
                    if track.order % 10000 > 0 { LabeledContent("Track", value: "\(track.order % 10000)") }
                    if track.url.isFileURL {
                        ShareLink(item: track.url) { Label("Share Media File", systemImage: "square.and.arrow.up") }
                    }
                    ForEach(tags, id: \.self) { Text($0).font(.caption) }
                }
                Section("Artwork") {
                    if let image { Image(uiImage: image).resizable().scaledToFit().frame(height: 140) }
                    else { ArtView(item: track, size: 140) }
                    PhotosPicker("Choose Photo", selection: $selected, matching: .images)
                    TextField("Artwork search", text: $query)
                        .submitLabel(.search).onSubmit { searchID = UUID() }
                    Button("Search Artwork") { searchID = UUID() }
                    if track.kind == .audio {
                        Button("Find Cover on SoundCloud") { soundCloud = true }
                    }
                    if searching { ProgressView("Searching catalogs…") }
                    if !results.isEmpty {
                        Picker("Source", selection: $source) {
                            Text("All").tag("All")
                            ForEach(Set(results.map(\.source)).sorted(), id: \.self) { Text($0).tag($0) }
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 80))]) {
                            ForEach(results.filter { source == "All" || $0.source == source }) { result in
                                Button { chosenCover = result.url } label: {
                                    VStack {
                                        AsyncImage(url: result.url) { phase in
                                            if let image = phase.image { image.resizable().scaledToFit() }
                                            else if phase.error != nil { Image(systemName: "photo") }
                                            else { ProgressView() }
                                        }.frame(height: 70)
                                        Text(result.title).lineLimit(2)
                                        Text(result.source).foregroundColor(.secondary)
                                    }.font(.caption)
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                    if loadingCover { ProgressView("Loading selected cover…") }
                }
                if !message.isEmpty { Text(message) }
                if saving { ProgressView("Saving metadata…") }
                if offerLocalSave { Button("Save in M3Player only") { save(embed: false) } }
                if !track.url.isFileURL {
                    Text("Saving embeds edits in a local copy. The synced Music library original stays unchanged.")
                        .font(.footnote)
                }
            }.navigationTitle("Info / Metadata")
            .disabled(saving)
            .interactiveDismissDisabled(saving)
            .toolbar {
                Button("Cancel") { dismiss() }.disabled(saving)
                Button("Save") { save(embed: true) }
                    .disabled(saving || loadingCover || loadingPhoto || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .task {
                let t = catalog.local.decorated(track)
                title = t.title; artist = t.artist; query = [title, artist].joined(separator: " ")
                let asset = AVURLAsset(url: t.url)
                for tag in (try? await asset.load(.commonMetadata)) ?? [] {
                    if tag.commonKey != .commonKeyArtwork, let key = tag.commonKey?.rawValue,
                       let value = try? await tag.load(.stringValue), !value.isEmpty {
                        let label = "\(key): \(value)"
                        if !tags.contains(label) { tags.append(label) }
                    }
                }
            }
            .task(id: selected) {
                loadingPhoto = selected != nil
                if let selected {
                    defer { if !Task.isCancelled { loadingPhoto = false } }
                    chosenCover = nil
                    do {
                        let data = try await selected.loadTransferable(type: Data.self)
                        if !Task.isCancelled { image = data.flatMap { UIImage(data: $0) } }
                    }
                    catch { message = error.localizedDescription }
                }
            }
            .task(id: searchID) { if searchID != nil { await search() } }
            .task(id: chosenCover) {
                guard let chosenCover else { loadingCover = false; return }
                selected = nil
                loadingCover = true
                defer { if !Task.isCancelled { loadingCover = false } }
                do {
                    let (data, response) = try await URLSession.shared.data(from: chosenCover)
                    guard (response as? HTTPURLResponse)?.statusCode == 200, let cover = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                    if !Task.isCancelled { image = cover; message = "" }
                } catch {
                    if !Task.isCancelled { message = "This cover could not be loaded."; self.chosenCover = nil }
                }
            }
            .sheet(isPresented: $soundCloud) {
                SoundCloudCovers(query: query) { result in
                    if !results.contains(where: { $0.url == result.url }) { results.insert(result, at: 0) }
                    source = result.source
                    chosenCover = result.url
                }
            }
        }
    }
    private func save(embed: Bool) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                let jpeg = image?.jpegData(compressionQuality: 0.9)
                if image != nil && jpeg == nil { throw CocoaError(.fileWriteUnknown) }
                try await catalog.saveMetadata(track: track, title: title, artist: artist, newCover: jpeg, embed: embed)
                dismiss()
            } catch {
                message = error.localizedDescription
                offerLocalSave = embed
            }
        }
    }

    private func search() async {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        results = []; source = "All"; message = ""; searching = !term.isEmpty
        guard !term.isEmpty else { return }
        let catalogs: [CoverCatalog] = track.kind == .video ? [.appleMovies] : [.appleAlbums, .appleSongs, .deezerAlbums, .deezerTracks, .musicBrainz]
        var seen: Set<URL> = []
        var successful = 0
        await withTaskGroup(of: [CoverResult]?.self) { group in
            for catalog in catalogs { group.addTask { try? await catalog.search(term) } }
            for await batch in group {
                guard !Task.isCancelled, let batch else { continue }
                successful += 1
                results += batch.filter { seen.insert($0.url).inserted }
            }
        }
        guard !Task.isCancelled else { return }
        searching = false
        if results.isEmpty { message = successful == 0 ? "Artwork services are unavailable." : "No matching artwork found." }
    }
}

extension Notification.Name { static let mediaCoverChanged = Notification.Name("mediaCoverChanged") }
