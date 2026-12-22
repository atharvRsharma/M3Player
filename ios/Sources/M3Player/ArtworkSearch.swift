import Foundation
import SwiftUI
import WebKit

struct CoverResult: Identifiable {
    let url: URL
    let title: String
    let source: String
    var id: URL { url }
}

enum CoverCatalog: String, CaseIterable {
    case appleAlbums = "iTunes albums", appleSongs = "iTunes songs", appleMovies = "iTunes movies"
    case deezerAlbums = "Deezer albums", deezerTracks = "Deezer tracks", musicBrainz = "MusicBrainz"

    func search(_ query: String) async throws -> [CoverResult] {
        switch self {
        case .appleAlbums, .appleSongs, .appleMovies:
            struct Hit: Decodable { let artworkUrl100, collectionName, trackName: String? }
            struct Response: Decodable { let results: [Hit] }
            let entity = self == .appleAlbums ? "album" : (self == .appleMovies ? "movie" : "song")
            let response: Response = try await coverRequest("https://itunes.apple.com/search", ["term": query, "entity": entity, "limit": "40"])
            return response.results.compactMap {
                guard let art = $0.artworkUrl100, let url = URL(string: art.replacingOccurrences(of: "100x100bb", with: "600x600bb")) else { return nil }
                return CoverResult(url: url, title: $0.collectionName ?? $0.trackName ?? query, source: rawValue)
            }
        case .deezerAlbums, .deezerTracks:
            struct Album: Decodable { let title: String?; let cover_big: URL? }
            struct Hit: Decodable { let title: String?; let cover_big: URL?; let album: Album? }
            struct Response: Decodable { let data: [Hit] }
            let path = self == .deezerAlbums ? "album" : "track"
            let response: Response = try await coverRequest("https://api.deezer.com/search/\(path)", ["q": query, "limit": "35"])
            return response.data.compactMap {
                guard let url = $0.cover_big ?? $0.album?.cover_big else { return nil }
                return CoverResult(url: url, title: $0.album?.title ?? $0.title ?? query, source: rawValue)
            }
        case .musicBrainz:
            struct Release: Decodable { let id, title: String }
            struct Response: Decodable { let releases: [Release] }
            let response: Response = try await coverRequest("https://musicbrainz.org/ws/2/release/", ["query": query, "fmt": "json", "limit": "20"])
            return response.releases.compactMap {
                guard let url = URL(string: "https://coverartarchive.org/release/\($0.id)/front-500") else { return nil }
                return CoverResult(url: url, title: $0.title, source: rawValue)
            }
        }
    }
}

func coverRequest<T: Decodable>(_ endpoint: String, _ parameters: [String: String]) async throws -> T {
    var components = URLComponents(string: endpoint)!
    components.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
    guard let url = components.url else { throw URLError(.badURL) }
    var request = URLRequest(url: url, timeoutInterval: 15)
    request.setValue("M3Player/1.0 (iOS artwork search)", forHTTPHeaderField: "User-Agent")
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
    return try JSONDecoder().decode(T.self, from: data)
}

// SoundCloud's search UI works without bundling a private API credential.
// Resolve the user's chosen track or set through the public oEmbed endpoint.
struct SoundCloudCovers: View {
    let query: String
    let choose: (CoverResult) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var current: URL?
    @State private var error = ""
    @State private var loading = false
    var body: some View {
        NavigationStack {
            VStack {
                Text("Open a track or playlist, then choose Use Cover.").font(.footnote)
                SoundCloudBrowser(query: query, current: $current)
                if !error.isEmpty { Text(error).font(.caption) }
                Button(loading ? "Looking up cover…" : "Use Cover") {
                    guard let current else { return }
                    Task {
                        loading = true
                        defer { loading = false }
                        do {
                            struct Embed: Decodable { let thumbnail_url: URL?; let title: String? }
                            let embed: Embed = try await coverRequest("https://soundcloud.com/oembed", ["url": current.absoluteString, "format": "json"])
                            guard let url = embed.thumbnail_url else { throw URLError(.resourceUnavailable) }
                            choose(.init(url: url, title: embed.title ?? query, source: "SoundCloud"))
                            dismiss()
                        } catch { self.error = "No artwork found on this page. Open an individual track or playlist." }
                    }
                }.disabled(loading || current == nil).padding(.bottom)
            }.navigationTitle("SoundCloud Artwork").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { dismiss() } }
        }
    }
}

private struct SoundCloudBrowser: UIViewRepresentable {
    let query: String
    @Binding var current: URL?
    final class Coordinator {
        var observation: NSKeyValueObservation?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let browser = WKWebView()
        context.coordinator.observation = browser.observe(\.url, options: [.new]) { browser, _ in
            let url = browser.url
            DispatchQueue.main.async {
                let host = url?.host?.lowercased() ?? ""
                current = host == "soundcloud.com" || host.hasSuffix(".soundcloud.com") ? url : nil
            }
        }
        var components = URLComponents(string: "https://soundcloud.com/search/sounds")!
        components.queryItems = [.init(name: "q", value: query)]
        let pasted = URL(string: query)
        let host = pasted?.host?.lowercased() ?? ""
        let direct = pasted?.scheme == "https" && (host == "soundcloud.com" || host.hasSuffix(".soundcloud.com"))
        if let url = direct ? pasted : components.url { browser.load(URLRequest(url: url)) }
        return browser
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
