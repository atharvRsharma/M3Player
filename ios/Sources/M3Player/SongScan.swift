import SwiftUI
import PhotosUI

struct SongSelection: Identifiable {
    let id = UUID()
    let tracks: [MediaTrack]
    init(_ tracks: [MediaTrack]) {
        var seen: Set<UInt64> = []
        self.tracks = tracks.filter { seen.insert($0.id).inserted }
    }
}

private struct SongMatch: Identifiable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let cover: URL?

    static func search(_ track: MediaTrack) async throws -> [Self] {
        struct Artist: Decodable { let name: String }
        struct Album: Decodable { let title: String; let cover_big: URL? }
        struct Hit: Decodable { let id: Int; let title: String; let artist: Artist; let album: Album }
        struct Page: Decodable { let data: [Hit] }
        let term = [track.title, track.artist].joined(separator: " ")
        if let page: Page = try? await coverRequest("https://api.deezer.com/search/track", ["q": term, "limit": "6"]), !page.data.isEmpty {
            return page.data.map { Self(id: "deezer:\($0.id)", title: $0.title, artist: $0.artist.name,
                                        album: $0.album.title, cover: $0.album.cover_big) }
        }
        try Task.checkCancellation()
        struct AppleHit: Decodable {
            let trackId: Int
            let trackName, artistName: String
            let collectionName, artworkUrl100: String?
        }
        struct ApplePage: Decodable { let results: [AppleHit] }
        let page: ApplePage = try await coverRequest("https://itunes.apple.com/search", ["term": term, "entity": "song", "limit": "6"])
        return page.results.map { hit in
            let image = hit.artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
            return Self(id: "itunes:\(hit.trackId)", title: hit.trackName, artist: hit.artistName,
                        album: hit.collectionName ?? "", cover: image.flatMap { URL(string: $0) })
        }
    }
}

struct SongScanView: View {
    let tracks: [MediaTrack]
    @ObservedObject var catalog: MediaCatalog
    var compilation: MediaGroup?
    @Environment(\.dismiss) private var dismiss
    @State private var names = false
    @State private var artists = false
    @State private var covers = true
    @State private var embed = true
    @State private var releaseScan = false
    @State private var results: [UInt64: [SongMatch]] = [:]
    @State private var chosen: [UInt64: String] = [:]
    @State private var sharedCover: Data?
    @State private var sharedURL: URL?
    @State private var photo: PhotosPickerItem?
    @State private var loadingPhoto = false
    @State private var searchTask: Task<Void, Never>?
    @State private var scanned = 0
    @State private var saving = false
    @State private var message = ""

    private func match(_ track: MediaTrack) -> SongMatch? {
        results[track.id]?.first { $0.id == chosen[track.id] }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let compilation {
                    Section {
                        Text("Song matching keeps the compilation “\(compilation.title)” and its album artist “\(compilation.subtitle)”.")
                        Button("Edit shared album fields instead…") { releaseScan = true }
                    }
                }
                Section("Apply only these fields") {
                    Toggle("Song titles", isOn: $names)
                    Toggle("Song artists", isOn: $artists)
                    Toggle("Cover artwork", isOn: $covers)
                    if covers {
                        PhotosPicker("Choose one cover for all \(tracks.count) songs", selection: $photo, matching: .images)
                        if let sharedCover, let image = UIImage(data: sharedCover) {
                            Image(uiImage: image).resizable().scaledToFit().frame(height: 80)
                        } else if let sharedURL {
                            AsyncImage(url: sharedURL) { image in image.resizable().scaledToFit() }
                                placeholder: { ProgressView() }.frame(height: 80)
                        }
                        if sharedCover != nil || sharedURL != nil {
                            Button("Use individual matched covers instead") { photo = nil; sharedCover = nil; sharedURL = nil }
                        }
                    }
                    Toggle("Embed changes in media files", isOn: $embed)
                }
                Section("Match each song") {
                    if let searchTask {
                        Button("Stop search · \(scanned)/\(tracks.count)") { searchTask.cancel() }
                    } else {
                        Button("Find song matches") { startSearch() }
                    }
                    Text("Only a unique exact title and artist match is preselected. Review other matches or leave the song unchanged.")
                        .font(.caption)
                }
                ForEach(tracks) { track in
                    VStack(alignment: .leading) {
                        Text(track.title)
                        Text(track.artist).font(.caption).foregroundColor(.secondary)
                        if let hits = results[track.id] {
                            if hits.isEmpty { Text("No matches").font(.caption) }
                            else {
                                Picker("Match", selection: Binding(get: { chosen[track.id] ?? "" }, set: { chosen[track.id] = $0 })) {
                                    Text("Keep existing").tag("")
                                    ForEach(hits) { hit in Text("\(hit.title) · \(hit.artist) · \(hit.album)").tag(hit.id) }
                                }
                                if covers, let url = match(track)?.cover {
                                    Button("Use this cover for all \(tracks.count) songs") {
                                        photo = nil
                                        sharedCover = nil
                                        sharedURL = url
                                    }.font(.caption)
                                }
                            }
                        }
                    }
                }
                Section {
                    Button("Apply to songs") { Task { await apply() } }
                        .disabled(searchTask != nil || loadingPhoto || !(covers && (sharedCover != nil || sharedURL != nil) || (names || artists || covers) && chosen.values.contains(where: { !$0.isEmpty })))
                    if !message.isEmpty { Text(message) }
                }
            }
            .disabled(saving)
            .navigationTitle(compilation == nil ? "\(tracks.count) Selected Songs" : "Compilation Songs")
            .toolbar { Button("Done") { dismiss() }.disabled(saving) }
            .interactiveDismissDisabled(saving)
            .onDisappear { searchTask?.cancel() }
            .sheet(isPresented: $releaseScan) {
                if let compilation { ReleaseScanView(album: compilation, catalog: catalog) }
            }
            .task(id: photo) {
                guard let photo else { loadingPhoto = false; return }
                loadingPhoto = true
                sharedCover = nil
                sharedURL = nil
                defer { if !Task.isCancelled { loadingPhoto = false } }
                do {
                    guard let data = try await photo.loadTransferable(type: Data.self),
                          let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.9) else { throw URLError(.cannotDecodeContentData) }
                    if !Task.isCancelled { sharedCover = jpeg }
                } catch { if !Task.isCancelled { message = error.localizedDescription } }
            }
        }
    }

    @MainActor private func startSearch() {
        guard searchTask == nil else { return }
        searchTask = Task {
            defer { searchTask = nil }
            scanned = 0
            var failures = 0
            for track in tracks {
                if Task.isCancelled { break }
                if results[track.id] == nil {
                    do {
                        let hits = try await SongMatch.search(track)
                        try Task.checkCancellation()
                        results[track.id] = hits
                        let exact = hits.filter {
                            $0.title.localizedCaseInsensitiveCompare(track.title) == .orderedSame &&
                            $0.artist.localizedCaseInsensitiveCompare(track.artist) == .orderedSame
                        }
                        if exact.count == 1 { chosen[track.id] = exact[0].id }
                    } catch { if Task.isCancelled { break }; failures += 1 }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                scanned += 1
            }
            message = failures == 0 ? "Reviewed \(scanned) of \(tracks.count) songs." : "\(failures) lookups failed. Tap Find song matches to retry."
        }
    }

    @MainActor private func apply() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        var saved = 0
        var common = covers ? sharedCover : nil
        if covers, let sharedURL {
            do { common = try await downloadCover(sharedURL) }
            catch { message = "Couldn’t load the shared cover: \(error.localizedDescription)"; return }
        }
        for original in tracks {
            let track = catalog.local.decorated(original)
            let hit = match(track)
            let title = names ? hit?.title ?? track.title : track.title
            let artist = artists ? hit?.artist ?? track.artist : track.artist
            do {
                var jpeg = common
                if covers, jpeg == nil, let url = hit?.cover {
                    jpeg = try await downloadCover(url)
                }
                guard jpeg != nil || title != track.title || artist != track.artist else { continue }
                try await catalog.saveMetadata(track: track, title: title, artist: artist, newCover: jpeg, embed: embed)
                saved += 1
                message = "Saved \(saved) songs…"
            } catch {
                message = "Saved \(saved). Stopped at “\(track.title)”: \(error.localizedDescription)"
                return
            }
        }
        message = "Updated \(saved) of \(tracks.count) songs."
    }

    private func downloadCover(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.9) else { throw URLError(.cannotDecodeContentData) }
        return jpeg
    }
}
