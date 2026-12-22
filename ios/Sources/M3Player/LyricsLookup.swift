import Foundation

struct LyricText {
    let text: String
    let source: String
    var credit: URL?
    var contributor: String?
    var profile: URL?
}

enum LyricProvider: String, CaseIterable {
    case lrclib = "LRCLIB", plus = "LyricsPlus", unison = "Unison", red = "Lrc.Red"
    case netease = "Netease Cloud Music", qq = "QQ Music", kugou = "Kugou"
    case limusic = "Limusic", youtube = "YouTube Music"
}

/// Lookup is user initiated. Only song metadata is sent, never audio or a library identifier.
struct LyricsLookup {
    typealias JSON = [String: Any]
    let track: MediaTrack
    private var query: String { "\(track.title) \(track.artist)" }

    private func request(_ endpoint: String, _ params: [String: String] = [:],
                         form: Bool = false, body: JSON? = nil) async throws -> Data {
        var url = URLComponents(string: endpoint)!
        let items = params.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        if !items.isEmpty { url.queryItems = items }
        let encoded = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        url.percentEncodedQuery = form ? nil : encoded
        guard let address = url.url else { throw URLError(.badURL) }
        var req = URLRequest(url: address, timeoutInterval: 8)
        req.setValue("M3Player/1.0 (https://github.com/atharvRsharma/M3Player)", forHTTPHeaderField: "User-Agent")
        if address.host == "music.163.com" { req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer") }
        if form || body != nil {
            req.httpMethod = "POST"
            req.setValue(form ? "application/x-www-form-urlencoded" : "application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? encoded?.data(using: .utf8)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 { throw URLError(.resourceUnavailable) }
        guard http.statusCode == 200, data.count <= 2_000_000 else { throw URLError(.badServerResponse) }
        return data
    }

    private func json(_ endpoint: String, _ params: [String: String] = [:],
                      form: Bool = false, body: JSON? = nil) async throws -> JSON {
        let data = try await request(endpoint, params, form: form, body: body)
        guard let result = try JSONSerialization.jsonObject(with: data) as? JSON else { throw URLError(.cannotParseResponse) }
        return result
    }

    private func result(_ text: String?, _ source: LyricProvider) -> LyricText? {
        guard let text else { return nil }
        let plain = text.replacingOccurrences(of: #"\[(?:\d+:\d+(?:[.:]\d+)?|[a-zA-Z]+:[^\]]*)\]|<\d+:\d+(?:\.\d+)?>"#,
                                               with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty, !plain.lowercased().hasPrefix("<!doctype") else { return nil }
        return LyricText(text: plain, source: source.rawValue)
    }

    private func matches(_ seconds: Double?) -> Bool {
        guard let seconds, track.duration > 0 else { return true }
        return abs(seconds - track.duration) <= 5
    }

    func lookup(_ source: LyricProvider, videoID: String? = nil) async throws -> LyricText? {
        let duration = String(Int(track.duration.isFinite ? track.duration.rounded() : 0))
        switch source {
        case .lrclib:
            let data = try await json("https://lrclib.net/api/get", ["track_name": track.title, "artist_name": track.artist,
                                                                    "album_name": track.album, "duration": duration])
            return result(data["plainLyrics"] as? String, source) ?? result(data["syncedLyrics"] as? String, source)
        case .plus, .qq:
            var args = ["title": track.title, "artist": track.artist, "album": track.album, "duration": duration]
            if source == .qq { args["source"] = "qq" }
            let data = try await json("https://lyricsplus.binimum.org/v2/lyrics/get", args)
            let lines = data["lyrics"] as? [JSON]
            var hit = result(lines?.compactMap { $0["text"] as? String }.joined(separator: "\n"), source)
            if let via = (data["metadata"] as? JSON)?["source"] as? String, !via.isEmpty, let text = hit?.text {
                hit = LyricText(text: text, source: "LyricsPlus · \(via)")
            }
            return hit
        case .red:
            let search = try await json("https://lrc.red/search.json", ["q": query])
            guard let hit = (search["hits"] as? [JSON])?.first(where: { matches($0["duration"] as? Double) &&
                ($0["title"] as? String)?.localizedCaseInsensitiveCompare(track.title) == .orderedSame &&
                ($0["artist"] as? String)?.localizedCaseInsensitiveContains(track.artist) == true }),
                  let code = hit["isrc"] as? String, code.range(of: #"^[A-Za-z0-9]{12}$"#, options: .regularExpression) != nil else { return nil }
            let data = try await request("https://lrc.red/s/\(code).lrc")
            var hitText = result(String(data: data, encoding: .utf8), source)
            hitText?.credit = URL(string: "https://lrc.red/s/\(code)")
            return hitText
        case .unison:
            let answer = try await json("https://unison.betterlyrics.org/lyrics",
                                        ["song": track.title, "artist": track.artist, "album": track.album, "duration": duration])
            guard let data = answer["data"] as? JSON, let raw = data["lyrics"] as? String else { return nil }
            var hit = result(data["format"] as? String == "ttml" ? PlainTTML.lines(raw) : raw, source)
            if let id = data["videoId"] as? String { hit?.credit = URL(string: "https://unison.betterlyrics.org/song/")?.appendingPathComponent(id) }
            if let author = data["submitter"] as? JSON, let key = author["keyId"] as? String {
                hit?.contributor = author["displayName"] as? String
                hit?.profile = URL(string: "https://unison.betterlyrics.org/curator/")?.appendingPathComponent(key)
            }
            return hit
        case .netease:
            let search = try await json("https://music.163.com/api/search/get", ["s": query, "type": "1", "limit": "5"], form: true)
            let songs = (search["result"] as? JSON)?["songs"] as? [JSON]
            guard let song = songs?.first(where: { matches(($0["duration"] as? Double).map { $0 / 1000 }) &&
                ($0["name"] as? String)?.localizedCaseInsensitiveCompare(track.title) == .orderedSame }),
                  let id = song["id"] as? NSNumber else { return nil }
            let data = try await json("https://music.163.com/api/song/lyric", ["id": id.stringValue, "lv": "1"])
            return result((data["lrc"] as? JSON)?["lyric"] as? String, source)
        case .kugou:
            let search = try await json("https://songsearch.kugou.com/song_search_v2", ["keyword": query, "page": "1", "pagesize": "5"])
            let songs = (search["data"] as? JSON)?["lists"] as? [JSON]
            guard let song = songs?.first(where: { matches($0["Duration"] as? Double) &&
                ($0["SongName"] as? String)?.localizedCaseInsensitiveCompare(track.title) == .orderedSame }),
                  let hash = song["FileHash"] as? String else { return nil }
            let list = try await json("https://krcs.kugou.com/search", ["hash": hash, "ver": "1", "client": "mobi", "man": "yes"])
            guard let candidate = (list["candidates"] as? [JSON])?.first, let id = candidate["id"] as? String,
                  let key = candidate["accesskey"] as? String else { return nil }
            let data = try await json("https://lyrics.kugou.com/download", ["id": id, "accesskey": key, "fmt": "lrc", "ver": "1", "client": "pc"])
            guard let encoded = data["content"] as? String, let bytes = Data(base64Encoded: encoded) else { return nil }
            return result(String(data: bytes, encoding: .utf8), source)
        case .limusic:
            guard let videoID else { return nil }
            let data = try await json("https://lyrics.limusic.app/v1/lyrics/\(videoID)", ["title": track.title, "artist": track.artist])
            return result((data["lines"] as? [JSON])?.compactMap { $0["text"] as? String }.joined(separator: "\n"), source)
        case .youtube:
            guard let videoID else { return nil }
            let next = try await youtube("next", ["videoId": videoID])
            guard let browseID = dictionaries(next, key: "browseEndpoint").compactMap({ $0["browseId"] as? String })
                .first(where: { $0.hasPrefix("MPLY") }) else { return nil }
            let page = try await youtube("browse", ["browseId": browseID])
            let shelf = dictionaries(page, key: "musicDescriptionShelfRenderer").first
            let runs = (shelf?["description"] as? JSON)?["runs"] as? [JSON]
            return result(runs?.compactMap { $0["text"] as? String }.joined(), source)
        }
    }

    private func youtube(_ method: String, _ parameters: JSON) async throws -> JSON {
        var body = parameters
        body["context"] = ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20261209.01.00", "hl": "en"]]
        return try await json("https://music.youtube.com/youtubei/v1/\(method)", body: body)
    }

    func matchedVideoID() async throws -> String? {
        let page = try await youtube("search", ["query": query, "params": "EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D"])
        for row in dictionaries(page, key: "musicResponsiveListItemRenderer") {
            let text = dictionaries(row, key: "musicResponsiveListItemFlexColumnRenderer")
                .flatMap { ($0["text"] as? JSON)?["runs"] as? [JSON] ?? [] }
                .compactMap { $0["text"] as? String }
            let fixed = dictionaries(row, key: "musicResponsiveListItemFixedColumnRenderer")
            let length = fixed.compactMap { (($0["text"] as? JSON)?["runs"] as? [JSON])?.first?["text"] as? String }.first
            if let length {
                let parts = length.split(separator: ":").compactMap { Double($0) }
                if parts.count >= 2, !matches(parts.reduce(0) { $0 * 60 + $1 }) { continue }
            }
            guard text.contains(where: { $0.localizedCaseInsensitiveCompare(track.title) == .orderedSame }),
                  text.contains(where: { $0.localizedCaseInsensitiveCompare(track.artist) == .orderedSame }),
                  let id = (row["playlistItemData"] as? JSON)?["videoId"] as? String,
                  id.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil else { continue }
            return id
        }
        return nil
    }

    private func dictionaries(_ value: Any, key: String) -> [JSON] {
        if let object = value as? JSON {
            if let match = object[key] as? JSON { return [match] }
            return object.values.flatMap { dictionaries($0, key: key) }
        }
        return (value as? [Any])?.flatMap { dictionaries($0, key: key) } ?? []
    }
}

private final class PlainTTML: NSObject, XMLParserDelegate {
    private var paragraph: String?
    private var lines: [String] = []

    static func lines(_ xml: String) -> String? {
        let reader = PlainTTML()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        return parser.parse() ? reader.lines.joined(separator: "\n") : nil
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        if name == "p" { paragraph = "" }
        if name == "br" { paragraph?.append("\n") }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { paragraph?.append(string) }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "p", let paragraph { lines.append(paragraph); self.paragraph = nil }
    }
}
