import SwiftUI

private struct ReleaseMatch: Identifiable {
    let id: String
    let source: String
    let fields: [String: String]
    let cover: URL?

    static func deezer(_ query: String) async throws -> [Self] {
        struct Artist: Decodable { let name: String }
        struct Hit: Decodable {
            let id: Int
            let title: String
            let artist: Artist?
            let cover_big: URL?
            let nb_tracks: Int?
            let record_type: String?
        }
        struct Page: Decodable { let data: [Hit] }
        let page: Page = try await coverRequest("https://api.deezer.com/search/album", ["q": query, "limit": "25"])
        return page.data.map { hit in
            let fields: [String: String?] = ["ALBUM": hit.title, "ALBUMARTIST": hit.artist?.name,
                "TRACKTOTAL": hit.nb_tracks.map { String($0) }, "RELEASETYPE": hit.record_type]
            return Self(id: "deezer:\(hit.id)", source: "Deezer", fields: fields.compactMapValues { $0 }, cover: hit.cover_big)
        }
    }

    static func archive(_ query: String) async throws -> [Self] {
        struct TextValue: Decodable {
            let text: String?
            init(from decoder: Decoder) throws {
                let value = try decoder.singleValueContainer()
                if let list = try? value.decode([String].self) { text = list.joined(separator: "; ") }
                else { text = try? value.decode(String.self) }
            }
        }
        struct Hit: Decodable {
            let identifier: String
            let title, creator, date, publisher, language, rights: TextValue?
        }
        struct Results: Decodable { let docs: [Hit] }
        struct Page: Decodable { let response: Results }
        let words = query.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }
        let expression = words.map { "(title:\"\($0)\" OR creator:\"\($0)\")" }.joined(separator: " AND ")
        let page: Page = try await coverRequest("https://archive.org/advancedsearch.php", [
            "q": "mediatype:audio AND \(expression)", "fl[]": "identifier,title,creator,date,publisher,language,rights",
            "rows": "20", "output": "json"])
        return page.response.docs.compactMap { hit in
            guard let title = hit.title?.text else { return nil }
            let fields: [String: String?] = ["ALBUM": title, "ALBUMARTIST": hit.creator?.text,
                "DATE": hit.date?.text.map { String($0.prefix(10)) }, "LABEL": hit.publisher?.text,
                "LANGUAGE": hit.language?.text, "COPYRIGHT": hit.rights?.text]
            return Self(id: "archive:\(hit.identifier)", source: "Internet Archive", fields: fields.compactMapValues { $0 },
                        cover: URL(string: "https://archive.org/services/img/")?.appendingPathComponent(hit.identifier))
        }
    }

    static func apple(_ query: String) async throws -> [Self] {
        struct Hit: Decodable {
            let collectionId: Int
            let collectionName, artistName, primaryGenreName, releaseDate, copyright, artworkUrl100: String?
            let trackCount: Int?
        }
        struct Page: Decodable { let results: [Hit] }
        let page: Page = try await coverRequest("https://itunes.apple.com/search", ["term": query, "entity": "album", "limit": "25"])
        return page.results.map { hit in
            let fields: [String: String?] = ["ALBUM": hit.collectionName, "ALBUMARTIST": hit.artistName,
                "GENRE": hit.primaryGenreName, "DATE": hit.releaseDate.map { String($0.prefix(10)) },
                "COPYRIGHT": hit.copyright, "TRACKTOTAL": hit.trackCount.map { String($0) }]
            let cover = hit.artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
            return Self(id: "itunes:\(hit.collectionId)", source: "iTunes", fields: fields.compactMapValues { $0 },
                        cover: cover.flatMap { URL(string: $0) })
        }
    }

    static func musicBrainz(_ query: String) async throws -> [Self] {
        struct Credit: Decodable { let name, joinphrase: String? }
        struct Named: Decodable { let name: String? }
        struct LabelInfo: Decodable {
            let label: Named?
            let catalogNumber: String?
            enum CodingKeys: String, CodingKey { case label, catalogNumber = "catalog-number" }
        }
        struct Medium: Decodable { let format: String? }
        struct Hit: Decodable {
            let id, title: String
            let date, country, barcode, status, disambiguation: String?
            let credits: [Credit]?
            let labels: [LabelInfo]?
            let media: [Medium]?
            let tags: [Named]?
            let trackCount: Int?
            enum CodingKeys: String, CodingKey {
                case id, title, date, country, barcode, status, disambiguation, media, tags
                case credits = "artist-credit", labels = "label-info", trackCount = "track-count"
            }
        }
        struct Page: Decodable { let releases: [Hit] }
        let page: Page = try await coverRequest("https://musicbrainz.org/ws/2/release/", ["query": query, "fmt": "json", "limit": "25"])
        return page.releases.map { hit in
            let fields: [String: String?] = ["ALBUM": hit.title, "ALBUMARTIST": hit.credits?.map { ($0.name ?? "") + ($0.joinphrase ?? "") }.joined(),
                "DATE": hit.date, "RELEASECOUNTRY": hit.country, "BARCODE": hit.barcode, "RELEASESTATUS": hit.status,
                "LABEL": hit.labels?.compactMap { $0.label?.name }.joined(separator: "; "),
                "CATALOGNUMBER": hit.labels?.compactMap { $0.catalogNumber }.joined(separator: "; "),
                "MEDIA": hit.media?.first?.format, "GENRE": hit.tags?.first?.name,
                "TRACKTOTAL": hit.trackCount.map { String($0) }, "COMMENT": hit.disambiguation, "MUSICBRAINZ_ALBUMID": hit.id]
            return Self(id: hit.id, source: "MusicBrainz", fields: fields.compactMapValues { $0 }.filter { !$0.value.isEmpty },
                        cover: URL(string: "https://coverartarchive.org/release/\(hit.id)/front-500"))
        }
    }
}

struct AlbumScanView: View {
    let album: MediaGroup
    @ObservedObject var catalog: MediaCatalog
    static let fieldNames = ReleaseScanView.fieldNames
    var body: some View {
        if catalog.local.isCompilation(album) {
            SongScanView(tracks: album.tracks, catalog: catalog, compilation: album)
        } else {
            ReleaseScanView(album: album, catalog: catalog)
        }
    }
}

struct ReleaseScanView: View {
    static let fieldNames = [
        "ALBUM": "Album title", "ALBUMARTIST": "Album artist", "GENRE": "Genre",
        "DATE": "Release date", "RELEASECOUNTRY": "Release country", "COPYRIGHT": "Copyright",
        "LABEL": "Record label", "CATALOGNUMBER": "Catalog number", "BARCODE": "Barcode",
        "TRACKTOTAL": "Track count", "RELEASESTATUS": "Release status", "MEDIA": "Release format",
        "COMMENT": "Edition notes", "MUSICBRAINZ_ALBUMID": "MusicBrainz release ID",
        "LANGUAGE": "Language", "RELEASETYPE": "Release type"
    ]
    let album: MediaGroup
    @ObservedObject var catalog: MediaCatalog
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var matches: [ReleaseMatch] = []
    @State private var selectedRelease: String?
    @State private var fields: [String: String] = [:]
    @State private var covers: [CoverResult] = []
    @State private var cover: URL?
    @State private var coverTrack: MediaTrack?
    @State private var scanning = false
    @State private var saving = false
    @State private var embed = true
    @State private var soundCloud = false
    @State private var message = ""
    @State private var saved = 0

    var body: some View {
        NavigationStack {
            Form {
                Section("Search for releases") {
                    TextField("Album and artist", text: $query)
                    Button("Scan") { Task { await scan() } }.disabled(scanning || query.isEmpty)
                    if scanning { ProgressView() }
                }
                if !matches.isEmpty {
                    Section("Choose a release to fill the fields") {
                        ForEach(matches) { match in
                            Button {
                                fields = match.fields
                                cover = match.cover
                                coverTrack = nil
                                selectedRelease = match.id
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(match.fields["ALBUM"] ?? "Untitled")
                                    Text(["ALBUMARTIST", "DATE", "RELEASECOUNTRY", "LABEL", "CATALOGNUMBER", "MEDIA"]
                                        .compactMap { match.fields[$0] }.joined(separator: " · ")).font(.caption)
                                    HStack {
                                        Text(match.source)
                                        if selectedRelease == match.id { Image(systemName: "checkmark.circle.fill") }
                                    }.font(.caption2)
                                }
                            }
                        }
                    }
                    Section("Fields to apply to every song") {
                        ForEach(Set(matches.flatMap { $0.fields.keys }).sorted(), id: \.self) { key in
                            Picker(Self.fieldNames[key] ?? key, selection: Binding(get: { fields[key] ?? "" }, set: { fields[key] = $0.isEmpty ? nil : $0 })) {
                                Text("Keep existing").tag("")
                                ForEach(Set(matches.compactMap { $0.fields[key] }).sorted(), id: \.self) { Text($0).tag($0) }
                            }
                        }
                    }
                }
                Section("Cover for every song") {
                    Button("Keep existing covers") { cover = nil; coverTrack = nil }
                    Menu("Use a song’s current cover") {
                        ForEach(album.tracks) { track in
                            Button(track.title) { coverTrack = track; cover = nil }
                        }
                    }
                    if let coverTrack {
                        HStack { ArtView(item: coverTrack, size: 72); Text(coverTrack.title) }
                    }
                    Button("Find on SoundCloud") { soundCloud = true }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 88))]) {
                        ForEach(covers) { item in
                            Button { cover = item.url; coverTrack = nil } label: {
                                VStack {
                                    AsyncImage(url: item.url) { image in image.resizable().scaledToFit() }
                                        placeholder: { Image(systemName: "photo") }.frame(height: 72)
                                    Text(item.title).lineLimit(2)
                                    Text(item.source)
                                    if cover == item.url { Image(systemName: "checkmark.circle.fill") }
                                }.font(.caption)
                            }.buttonStyle(.borderless)
                        }
                    }
                }
                Section {
                    Toggle("Embed changes in media files", isOn: $embed)
                    Text(embed ? "Synced songs are saved as tagged local copies. Song titles and individual performers are preserved." : "Changes are stored only in M3Player.")
                        .font(.caption)
                    Button("Apply to \(album.tracks.count) Songs") { Task { await apply() } }
                        .disabled(scanning || album.tracks.isEmpty || (fields.isEmpty && cover == nil && coverTrack == nil))
                    if saving { ProgressView(value: Double(saved), total: Double(max(1, album.tracks.count))) }
                    if !message.isEmpty { Text(message) }
                }
            }
            .disabled(saving)
            .navigationTitle("Scan Album Metadata")
            .toolbar { Button("Done") { dismiss() }.disabled(saving) }
            .interactiveDismissDisabled(saving)
            .task {
                query = [album.title, album.subtitle].joined(separator: " ")
                await scan()
            }
            .sheet(isPresented: $soundCloud) {
                SoundCloudCovers(query: query) { item in
                    if !covers.contains(where: { $0.url == item.url }) { covers.insert(item, at: 0) }
                    cover = item.url
                    coverTrack = nil
                }
            }
        }
    }

    @MainActor private func scan() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        let term = query
        let defaultQuery = [album.title, album.subtitle].joined(separator: " ")
        func quoted(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let releaseQuery = ["release:\"\(quoted(album.title))\"",
                            album.subtitle.isEmpty ? nil : "artist:\"\(quoted(album.subtitle))\""]
            .compactMap { $0 }.joined(separator: " AND ")
        async let apple = try? ReleaseMatch.apple(term)
        async let brainz = try? ReleaseMatch.musicBrainz(term == defaultQuery ? releaseQuery : term)
        async let deezer = try? ReleaseMatch.deezer(term)
        async let archive = try? ReleaseMatch.archive(term)
        let (a, b, d, ia) = await (apple, brainz, deezer, archive)
        guard !Task.isCancelled else { return }
        let batches = [a ?? [], b ?? [], d ?? [], ia ?? []]
        matches = (0..<(batches.map(\.count).max() ?? 0)).flatMap { index in
            batches.compactMap { $0.indices.contains(index) ? $0[index] : nil }
        }
        var seen: Set<URL> = []
        let artwork = matches.compactMap { hit -> CoverResult? in
            guard let url = hit.cover else { return nil }
            return .init(url: url, title: hit.fields["ALBUM"] ?? term, source: hit.source)
        }
        covers = artwork.filter { seen.insert($0.url).inserted }
        fields = [:]; cover = nil; coverTrack = nil; selectedRelease = nil
        message = matches.isEmpty ? "No release metadata returned. Try a different album title or artist." : ""
    }

    @MainActor private func apply() async {
        guard !saving else { return }
        saving = true; saved = 0; message = ""
        defer { saving = false }
        do {
            var jpeg: Data?
            if let coverTrack {
                var image = UIImage(contentsOfFile: MediaInfoView.cover(coverTrack.id).path)
                if image == nil { image = await ArtCache.embeddedCover(coverTrack, side: 1600) }
                if image == nil { image = await ArtCache.load(coverTrack, side: 1600, retry: false) }
                guard let bytes = image?.jpegData(compressionQuality: 0.9) else { throw URLError(.cannotDecodeContentData) }
                jpeg = bytes
            } else if let cover {
                let (data, response) = try await URLSession.shared.data(from: cover)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let bytes = UIImage(data: data)?.jpegData(compressionQuality: 0.9) else { throw URLError(.cannotDecodeContentData) }
                jpeg = bytes
            }
            for original in album.tracks {
                let track = catalog.local.decorated(original)
                try await catalog.saveMetadata(track: track, title: track.title, artist: track.artist,
                                               newCover: jpeg, embed: embed, albumTags: fields)
                saved += 1
            }
            message = "Applied to all \(saved) songs."
        } catch {
            message = "Saved \(saved) of \(album.tracks.count). \(error.localizedDescription)"
        }
    }
}
