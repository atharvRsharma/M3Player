import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

struct LocalCatalog: Codable {
    struct Imported: Codable {
        var track: MediaTrack
        let file: String
        var added: Date
        var folder: String? = nil
        var albumID: UInt64? = nil
        var albumFolder: String? = nil
        var scannedOrder: Int? = nil
        var external: Bool? = nil
        var modified: Date? = nil
        var bytes: Int? = nil
        var resolved: MediaTrack {
            if external == true { return track }
            var t = track
            t.url = (albumFolder == nil ? LocalCatalog.directory : LocalCatalog.albumDirectory).appendingPathComponent(file)
            return t
        }
    }
    struct Info: Codable {
        var title: String
        var artist: String
        var taggedFile: String? = nil
        var albumTags: [String: String]? = nil
    }
    var imported: [Imported] = []
    var playlists: [MediaGroup] = []
    var additions: [UInt64: [UInt64]] = [:]
    var info: [UInt64: Info] = [:]
    var singlesID = UInt64.random(in: 1 ... .max)
    var deletedAlbums: [UInt64: Set<UInt64>]?
    var deletedSongs: Set<UInt64>?
    mutating func deleteSongs(_ ids: Set<UInt64>, albums: [MediaGroup]) {
        var individualSongs = ids
        for album in albums where album.tracks.contains(where: { ids.contains($0.id) }) {
            if album.tracks.allSatisfy({ ids.contains($0.id) }) {
                deleteAlbum(album)
                individualSongs.subtract(album.tracks.map(\.id))
                continue
            }
            guard isCompilation(album) else { continue }
            setCompilation(true, album: album)
            let key = albumKey(album)
            guard var setting = compilations?[key] else { continue }
            var removedByDisc: [Int: Int] = [:]
            for (index, track) in album.tracks.enumerated() {
                let disc = track.order / 10000
                if ids.contains(track.id) {
                    removedByDisc[disc, default: 0] += 1
                    setting.orders.removeValue(forKey: track.id)
                } else if let removed = removedByDisc[disc] {
                    let number = track.order % 10000
                    setting.orders[track.id] = disc * 10000 + max(1, (number > 0 ? number : index + 1) - removed)
                }
            }
            compilations?[key] = setting
        }
        deletedSongs = (deletedSongs ?? []).union(individualSongs)
    }
    struct FolderLink: Codable {
        var bookmark: Data
        var path: String
    }
    var folderLinks: [UInt64: FolderLink]?
    mutating func deleteAlbum(_ group: MediaGroup) {
        let key = albumKey(group)
        if deletedAlbums == nil { deletedAlbums = [:] }
        deletedAlbums?[key] = Set(group.tracks.map(\.id))
    }
    struct Compilation: Codable {
        var enabled: Bool
        var title: String
        var artist: String
        var removed: Set<UInt64> = []
        var orders: [UInt64: Int] = [:]
    }
    // Optional so catalogs written before per-album settings still decode.
    var compilations: [UInt64: Compilation]?
    func albumKey(_ group: MediaGroup) -> UInt64 {
        if let key = group.catalogKey { return key }
        guard Self.isSingles(group) else { return group.id }
        if imported.contains(where: { $0.albumID == group.id && $0.albumFolder != nil }) { return group.id }
        return singlesID
    }
    func isCompilation(_ group: MediaGroup) -> Bool {
        let key = albumKey(group)
        return compilations?[key]?.enabled ?? (key == singlesID)
    }
    mutating func setCompilation(_ enabled: Bool, album: MediaGroup) {
        let key = albumKey(album)
        var setting = compilations?[key] ?? Compilation(enabled: enabled, title: album.title, artist: album.subtitle)
        setting.enabled = enabled
        setting.title = album.title
        setting.artist = album.subtitle
        if compilations == nil { compilations = [:] }
        compilations?[key] = setting
    }
    mutating func remove(_ trackID: UInt64, from album: MediaGroup) {
        guard isCompilation(album), let i = album.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        setCompilation(true, album: album)
        let key = albumKey(album)
        guard var setting = compilations?[key] else { return }
        setting.removed.insert(trackID)
        setting.orders.removeValue(forKey: trackID)
        let removedOrder = album.tracks[i].order
        var next = removedOrder % 10000 > 0 ? removedOrder : i + 1
        for t in album.tracks.dropFirst(i + 1) {
            setting.orders[t.id] = next
            next += 1
        }
        compilations?[key] = setting
    }
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LocalMedia")
    }
    static var manifest: URL { directory.appendingPathComponent("catalog.json") }
    static var albumDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Albums", isDirectory: true)
    }
    static func read() -> Self {
        (try? JSONDecoder().decode(Self.self, from: Data(contentsOf: manifest))) ?? Self()
    }
    func save() throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.manifest, options: .atomic)
    }
    func nextOrder(after existing: [MediaTrack]) -> Int {
        let last = existing.map(\.order).max() ?? 0
        let number = existing.map { $0.order % 10000 }.max() ?? 0
        return last / 10000 * 10000 + (number == 0 ? existing.count : number) + 1
    }
    static func isSingles(_ group: MediaGroup) -> Bool {
        group.title.lowercased() == "singles" && group.subtitle.lowercased() == "ash"
    }
    func decorated(_ t: MediaTrack) -> MediaTrack {
        guard let edit = info[t.id] else { return t }
        var copy = t
        copy.title = edit.title
        copy.artist = edit.artist
        if let album = edit.albumTags?["ALBUM"] { copy.album = album }
        if let file = edit.taggedFile { copy.url = Self.directory.appendingPathComponent(file) }
        return copy
    }
    func merging(_ scan: CatalogScan, source: CatalogSource) -> CatalogScan {
        let files = imported.map(\.resolved)
        switch scan {
        case .flat(let original):
            let extra = files.filter { source == .movies && $0.kind == .video || source == .songs && $0.kind == .audio }
            var orders: [UInt64: Int] = [:]
            if source == .songs, let compilations {
                for setting in compilations.values { orders.merge(setting.orders) { first, _ in first } }
            }
            var hidden: Set<UInt64> = source == .songs ? (deletedSongs ?? []) : []
            if source == .songs, let deletedAlbums {
                for ids in deletedAlbums.values { hidden.formUnion(ids) }
                for entry in imported where deletedAlbums[entry.albumID ?? singlesID] != nil { hidden.insert(entry.track.id) }
            }
            return .flat((original + extra).filter { !hidden.contains($0.id) }.map { t in
                var copy = decorated(t)
                copy.order = orders[t.id] ?? t.order
                return copy
            })
        case .groups(var groups):
            if source == .albums {
                let buckets = Dictionary(grouping: imported.filter { $0.track.kind == .audio }) { $0.albumID ?? singlesID }
                let known = Set(groups.map(albumKey))
                for key in buckets.keys.sorted() where !known.contains(key) {
                    let setting = compilations?[key]
                    let first = buckets[key]?.first
                    let folderAlbum = first?.albumFolder != nil
                    groups.append(MediaGroup(id: key, title: setting?.title ?? (folderAlbum ? first?.track.album ?? "" : "singles"), subtitle: setting?.artist ?? (folderAlbum ? first?.track.artist ?? "" : "ash"), tracks: [],
                        latestAddition: buckets[key]?.last?.added, releaseDate: nil, representativeIndex: 0))
                }
                groups.removeAll { deletedAlbums?[albumKey($0)] != nil }
                var emptiedByDeletion: Set<UInt64> = []
                for i in groups.indices {
                    let key = albumKey(groups[i])
                    groups[i].catalogKey = key
                    groups[i].tracks += (buckets[key] ?? []).map(\.resolved)
                    if let setting = compilations?[key] {
                        groups[i].tracks = groups[i].tracks.compactMap { t in
                            guard !setting.removed.contains(t.id) else { return nil }
                            var copy = t
                            copy.order = setting.orders[t.id] ?? t.order
                            return copy
                        }
                    }
                    if let deletedSongs, !groups[i].tracks.isEmpty {
                        groups[i].tracks.removeAll { deletedSongs.contains($0.id) }
                        if groups[i].tracks.isEmpty { emptiedByDeletion.insert(groups[i].id) }
                    }
                    if buckets[key]?.contains(where: { $0.albumFolder != nil }) == true {
                        groups[i].tracks.sort { $0.order < $1.order }
                    }
                    if let first = groups[i].tracks.first, let tags = info[first.id]?.albumTags {
                        if let title = tags["ALBUM"] { groups[i].title = title }
                        if let artist = tags["ALBUMARTIST"] { groups[i].subtitle = artist }
                        if let date = tags["DATE"] {
                            let day = date.count == 4 ? date + "-01-01" : date.count == 7 ? date + "-01" : date
                            groups[i].releaseDate = ISO8601DateFormatter().date(from: day + "T00:00:00Z") ?? groups[i].releaseDate
                        }
                    }
                }
                groups.removeAll { emptiedByDeletion.contains($0.id) }
            } else if source == .playlists {
                groups += playlists
                for i in groups.indices {
                    groups[i].tracks += (additions[groups[i].id] ?? []).compactMap { id in
                        if let t = files.first(where: { $0.id == id }) { return t }
                        return playlistSongs[id]
                    }.filter { t in !groups[i].tracks.contains(where: { $0.id == t.id }) }
                }
            }
            for i in groups.indices { groups[i].tracks = groups[i].tracks.map(decorated) }
            return .groups(groups)
        }
    }
    var playlistSongs: [UInt64: MediaTrack] = [:]
}

enum ImportFailure: LocalizedError {
    case noMedia, invalidSubtitle, compilationDisabled
    var errorDescription: String? {
        switch self {
        case .noMedia: return "No playable media of the requested type was found."
        case .invalidSubtitle: return "The download did not contain readable SRT subtitles."
        case .compilationDisabled: return "Enable Compilation Mode on this album before importing songs."
        }
    }
}

extension MediaCatalog {
    func importFiles(_ urls: [URL], movies: Bool, album: MediaGroup? = nil) async throws -> [MediaTrack] {
        if !movies { await reload(.albums) }
        let target = album ?? groupsBySource[.albums]?.first(where: LocalCatalog.isSingles)
            ?? MediaGroup(id: local.singlesID, title: "singles", subtitle: "ash", tracks: [], latestAddition: nil, releaseDate: nil, representativeIndex: nil)
        if !movies && !local.isCompilation(target) { throw ImportFailure.compilationDisabled }
        let targetKey = local.albumKey(target)
        var added: [MediaTrack] = []
        for root in urls {
            let access = root.startAccessingSecurityScopedResource()
            defer { if access { root.stopAccessingSecurityScopedResource() } }
            let batch = try await Task.detached(priority: .userInitiated) { () async throws -> [LocalCatalog.Imported] in
                let fm = FileManager.default
                try fm.createDirectory(at: LocalCatalog.directory, withIntermediateDirectories: true)
                let folder = try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                let urls = folder ? (fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?.allObjects as? [URL] ?? []).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending } : [root]
                var entries: [LocalCatalog.Imported] = []
                do {
                    for url in urls {
                        guard movies ? MovieFiles.accepts(url) : AudioFiles.accepts(url) else { continue }
                        let name = UUID().uuidString + "." + url.pathExtension
                        let dest = LocalCatalog.directory.appendingPathComponent(name)
                        var keep = false
                        defer { if !keep { try? fm.removeItem(at: dest) } }
                        var coordinationError: NSError?
                        var copyError: Error?
                        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
                            do { try fm.copyItem(at: source, to: dest) } catch { copyError = error }
                        }
                        if let error = coordinationError ?? copyError { throw error }
                        let asset = AVURLAsset(url: dest)
                        let extended = movies ? MovieFiles.usesVLC(url) : AudioFiles.usesVLC(url)
                        if !extended, try await !asset.load(.isPlayable) {
                            if folder { continue }; throw ImportFailure.noMedia
                        }
                        let probe = extended ? MovieFiles.inspect(dest) : nil
                        let tags = extended ? [] : (try? await asset.load(.commonMetadata)) ?? []
                        var title = probe?.title
                        if title == nil { title = try await tags.first { $0.commonKey == .commonKeyTitle }?.load(.stringValue) }
                        let author = tags.first { $0.commonKey == .commonKeyArtist }
                        let director = movies && !extended ? try? await asset.load(.metadata).first { $0.identifier == .quickTimeMetadataDirector } : nil
                        let taggedArtist = try await (director ?? author)?.load(.stringValue)
                        let artist = taggedArtist ?? (movies ? nil : probe?.artist)
                        let duration = extended ? (probe?.duration ?? 0) : (try? await asset.load(.duration).seconds) ?? 0
                        let track = MediaTrack(id: .random(in: 1 ... .max), title: title ?? url.deletingPathExtension().lastPathComponent,
                            artist: artist ?? "", album: movies ? "" : target.title, duration: duration.isFinite ? duration : 0,
                            order: 0, url: dest, kind: movies ? .video : .audio)
                        let directory = url.deletingLastPathComponent()
                        let folderName = folder ? directory.pathComponents.dropFirst(root.pathComponents.count - 1).joined(separator: "/") : nil
                        entries.append(.init(track: track, file: name, added: Date(), folder: folderName, albumID: movies ? nil : targetKey))
                        keep = true
                    }
                    return entries
                } catch {
                    for entry in entries { try? fm.removeItem(at: entry.resolved.url) }
                    throw error
                }
            }.value
            var entries = batch
            let existing = groupsBySource[.albums]?.first { local.albumKey($0) == targetKey }?.tracks ?? []
            var number = local.nextOrder(after: existing)
            for i in entries.indices where !movies {
                entries[i].track.order = number
                number += 1
            }
            do { try edit {
                if !movies {
                    guard $0.isCompilation(target) else { throw ImportFailure.compilationDisabled }
                    $0.setCompilation(true, album: target)
                }
                $0.imported += entries
            } }
            catch {
                for entry in entries { try? FileManager.default.removeItem(at: entry.resolved.url) }
                throw error
            }
            added += entries.map(\.resolved)
        }
        guard !added.isEmpty else { throw ImportFailure.noMedia }
        return added
    }
}
