import Foundation

struct CatalogSnapshot: Codable {
    let modified: Date
    let result: CatalogScan

    private static func url(_ source: CatalogSource) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("music-\(source.rawValue)-v2.plist")
    }

    static func read(_ source: CatalogSource) -> Self? {
        if let data = try? Data(contentsOf: url(source)),
           let snapshot = try? PropertyListDecoder().decode(Self.self, from: data) { return snapshot }
        struct LegacyAlbums: Decodable { let modified: Date; let albums: [MediaGroup] }
        let previous = url(source).deletingLastPathComponent().appendingPathComponent("music-albums-v1.plist")
        guard source == .albums, let data = try? Data(contentsOf: previous),
              let old = try? PropertyListDecoder().decode(LegacyAlbums.self, from: data) else { return nil }
        return Self(modified: old.modified, result: .groups(old.albums))
    }

    func save(_ source: CatalogSource) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: Self.url(source), options: .atomic)
    }
}
