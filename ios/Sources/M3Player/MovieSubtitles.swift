import SwiftUI
import UniformTypeIdentifiers

struct MovieSubtitles: View {
    let track: MediaTrack
    @Binding var cues: [SubCue]
    @Environment(\.dismiss) var dismiss
    @State private var query = ""
    @State private var language = "eng"
    @State private var movies: [Movie] = []
    @State private var subtitles: [Subtitle] = []
    @State private var picking = false
    @State private var message = ""
    @State private var working = false
    @State private var directURL = ""
    struct Movie: Identifiable, Decodable { let id, name: String; let releaseInfo: String? }
    struct Subtitle: Identifiable, Decodable {
        let url: URL
        var id: URL { url }
        let lang: String
        let subtitleFileName: String?
    }
    static func file(_ id: UInt64) -> URL { LocalCatalog.directory.appendingPathComponent("\(id).srt") }
    var body: some View {
        NavigationStack {
            Form {
                Button("Choose Local SRT") { picking = true }
                Section("Download from a link") {
                    TextField("HTTPS link to an SRT file", text: $directURL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    Button("Download SRT") { run {
                        guard let url = URL(string: directURL) else { throw URLError(.badURL) }
                        try install(await data(url))
                    } }.disabled(directURL.isEmpty)
                }
                Button("Turn External Subtitles Off") {
                    cues = []; dismiss()
                }
                Section("Find subtitles online") {
                    TextField("Movie title", text: $query)
                    Button("Search Movies") { run {
                        struct Results: Decodable { let metas: [Movie] }
                        let url = URL(string: "https://v3-cinemeta.strem.io/catalog/movie/top")!.appendingPathComponent("search=\(query).json")
                        movies = try JSONDecoder().decode(Results.self, from: await data(url)).metas
                        subtitles = []
                        if movies.isEmpty { message = "No movies found." }
                    } }
                    ForEach(movies) { movie in
                        Button("\(movie.name) \(movie.releaseInfo ?? "")") { run {
                            struct Results: Decodable { let subtitles: [Subtitle] }
                            let url = URL(string: "https://opensubtitles-v3.strem.io/subtitles/movie")!.appendingPathComponent(movie.id + ".json")
                            subtitles = try JSONDecoder().decode(Results.self, from: await data(url)).subtitles
                            if subtitles.isEmpty { message = "No subtitles found." }
                        } }
                    }
                }
                if !subtitles.isEmpty {
                    Section("Download a subtitle") {
                        let languages = Set(subtitles.map(\.lang)).sorted()
                        Picker("Language", selection: $language) {
                            Text("All").tag("")
                            ForEach(languages, id: \.self) { Text($0).tag($0) }
                        }.onAppear { if !languages.contains(language) { language = "" } }
                        ForEach(subtitles.filter { language.isEmpty || $0.lang == language }) { sub in
                            Button(sub.subtitleFileName ?? sub.url.lastPathComponent) { run { try install(await data(sub.url)) } }
                        }
                    }
                }
                if working { ProgressView() }
                if !message.isEmpty { Text(message) }
            }.disabled(working)
            .navigationTitle("Subtitles")
            .toolbar { Button("Done") { dismiss() } }
            .onAppear { query = track.title }
            .fileImporter(isPresented: $picking, allowedContentTypes: [UTType(filenameExtension: "srt") ?? .plainText]) { result in
                run {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    try install(Data(contentsOf: url))
                }
            }
        }
    }
    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        Task { @MainActor in
            working = true; message = ""
            defer { working = false }
            do { try await action() } catch { message = error.localizedDescription }
        }
    }
    private func data(_ url: URL) async throws -> Data {
        guard url.scheme == "https" else { throw URLError(.unsupportedURL) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        return data
    }
    private func install(_ data: Data) throws {
        let parsed = SRT.parse(data)
        guard !parsed.isEmpty else { throw ImportFailure.invalidSubtitle }
        try FileManager.default.createDirectory(at: LocalCatalog.directory, withIntermediateDirectories: true)
        try data.write(to: Self.file(track.id), options: .atomic)
        cues = parsed
        dismiss()
    }
}
