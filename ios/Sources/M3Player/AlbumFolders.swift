import Foundation
import AVFoundation
import MediaTags

// AVPlayer, VLC and Slots can read the file long after the picker is dismissed.
final class AlbumFolderAccess {
    private var opened: [UInt64: URL] = [:]
    private(set) var staleLinks: Set<UInt64> = []
    func resolve(_ id: UInt64, link: LocalCatalog.FolderLink) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: link.bookmark, options: [],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        if opened[id] != url { retain(url, for: id) }
        if stale { staleLinks.insert(id) } else { staleLinks.remove(id) }
        return url
    }
    func retain(_ url: URL, for id: UInt64) {
        guard url.startAccessingSecurityScopedResource() else { return }
        opened.updateValue(url, forKey: id)?.stopAccessingSecurityScopedResource()
    }
    func release(_ id: UInt64) {
        staleLinks.remove(id)
        opened.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
    }
    deinit { for url in opened.values { url.stopAccessingSecurityScopedResource() } }
}

private func folderPath(_ url: URL) -> String {
    url.standardizedFileURL.resolvingSymlinksInPath().path
}

private func readAlbum(_ folder: URL, id: UInt64, external: Bool, previous: [LocalCatalog.Imported]) async throws -> [LocalCatalog.Imported] {
    let fm = FileManager.default
    var enumerationError: Error?
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
    guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
          let walker = fm.enumerator(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles], errorHandler: { _, error in
              enumerationError = error
              return false
          }) else { throw CocoaError(.fileReadNoSuchFile) }
    let files = (walker.allObjects as? [URL] ?? []).filter(AudioFiles.accepts).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    if let enumerationError { throw enumerationError }
    let parents = Set(files.map { $0.deletingLastPathComponent().path }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    let old = Dictionary(previous.map { ($0.file, $0) }, uniquingKeysWith: { first, _ in first })
    var result: [LocalCatalog.Imported] = []
    var positions: [String: Int] = [:]
    for url in files {
        let parent = url.deletingLastPathComponent().path
        positions[parent, default: 0] += 1
        let relative = url.pathComponents.dropFirst(folder.pathComponents.count).joined(separator: "/")
        let path = external ? relative : folder.lastPathComponent + "/" + relative
        let values = try url.resourceValues(forKeys: keys)
        guard values.isRegularFile == true else { continue }
        if var entry = old[path], entry.scannedOrder != nil, entry.bytes != nil,
           entry.bytes == values.fileSize, entry.modified == values.contentModificationDate {
            entry.track.url = url
            entry.albumFolder = folder.lastPathComponent
            result.append(entry)
            continue
        }
        let asset = AVURLAsset(url: url)
        let flac = AudioFiles.usesVLC(url)
        if !flac, try await !asset.load(.isPlayable) { continue }
        let probe = flac ? MovieFiles.inspect(url) : nil
        var disc: Int32 = 0, number: Int32 = 0
        m3_album_position(url.path, &disc, &number)
        let discNumber = disc > 0 ? Int(disc) : (parents.firstIndex(of: parent) ?? 0) + 1
        let trackNumber = number > 0 ? Int(number) : min(9999, positions[parent] ?? 1)
        let order = discNumber * 10000 + trackNumber
        let tags = (try? await asset.load(.commonMetadata)) ?? []
        let title = try? await tags.first { $0.commonKey == .commonKeyTitle }?.load(.stringValue)
        let artist = try? await tags.first { $0.commonKey == .commonKeyArtist }?.load(.stringValue)
        let album = try? await tags.first { $0.commonKey == .commonKeyAlbumName }?.load(.stringValue)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let track = MediaTrack(id: old[path]?.track.id ?? .random(in: 1 ... .max),
                               title: title ?? probe?.title ?? url.deletingPathExtension().lastPathComponent,
                               artist: artist ?? probe?.artist ?? "", album: album ?? probe?.album ?? folder.lastPathComponent,
                               duration: duration.isFinite && duration > 0 ? duration : probe?.duration ?? 0,
                               order: order, url: url, kind: .audio)
        result.append(.init(track: track, file: path, added: old[path]?.added ?? Date(), albumID: id,
                            albumFolder: folder.lastPathComponent, scannedOrder: order, external: external,
                            modified: values.contentModificationDate, bytes: values.fileSize))
    }
    return result
}

extension Notification.Name { static let libraryTracksRemoved = Notification.Name("libraryTracksRemoved") }

extension MediaCatalog {
    func notifyRemovedTracks(_ ids: Set<UInt64>) {
        if !ids.isEmpty { NotificationCenter.default.post(name: .libraryTracksRemoved, object: ids) }
    }

    func deleteFromLibrary(_ group: MediaGroup) throws {
        try edit { $0.deleteAlbum(group) }
        notifyRemovedTracks(Set(group.tracks.map(\.id)))
    }

    private func acquireScan() async {
        if scanningFolders { await withCheckedContinuation { folderWaiters.append($0) } }
        else { scanningFolders = true }
    }
    private func releaseScan() {
        if folderWaiters.isEmpty { scanningFolders = false }
        else { folderWaiters.removeFirst().resume() }
    }

    func addAlbumFolder(_ url: URL) async throws -> Int {
        await acquireScan()
        defer { releaseScan() }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let path = folderPath(url)
        let root = folderPath(LocalCatalog.albumDirectory)
        guard path != root, !root.hasPrefix(path + "/") else { throw CocoaError(.fileReadInvalidFileName) }
        if path.hasPrefix(root + "/") {
            // A selected disc directory already belongs to the enclosing watched album.
            guard let component = path.dropFirst(root.count + 1).split(separator: "/").first else { throw ImportFailure.noMedia }
            return try await reconcileAlbum(LocalCatalog.albumDirectory.appendingPathComponent(String(component)), selected: true)
        }
        let id = local.folderLinks?.first { id, link in
            link.path == path || (try? folderAccess.resolve(id, link: link)).map(folderPath) == path
        }?.key ?? .random(in: 1 ... .max)
        let link = LocalCatalog.FolderLink(bookmark: try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil), path: path)
        let count = try await reconcileAlbum(url, externalID: id, selected: true, link: link)
        folderAccess.retain(url, for: id)
        return count
    }

    private func reconcileAlbum(_ url: URL, externalID: UInt64? = nil, selected: Bool = false,
                                link: LocalCatalog.FolderLink? = nil) async throws -> Int {
        let previous = local.imported.filter {
            guard $0.albumFolder != nil else { return false }
            if let externalID { return $0.external == true && $0.albumID == externalID }
            return $0.external != true && $0.albumFolder == url.lastPathComponent
        }
        let id = externalID ?? previous.first?.albumID ?? .random(in: 1 ... .max)
        var entries = try await Task.detached(priority: .utility) {
            try await readAlbum(url, id: id, external: externalID != nil, previous: previous)
        }.value
        let oldIDs = Set(previous.map(\.track.id))
        let newIDs = Set(entries.map(\.track.id))
        let removed = oldIDs.subtracting(newIDs)
        let added = newIDs.subtracting(oldIDs)
        // Older versions recorded a multi-album deletion against each song ID.
        // Reusing those IDs preserves artwork and playlist links, so restore their
        // visibility as part of the same commit that restores the folder.
        let previousMembers = oldIDs.subtracting(local.compilations?[id]?.removed ?? [])
        let previouslyEmptied = !previousMembers.isEmpty && previousMembers.isSubset(of: local.deletedSongs ?? [])
        let restoring = selected && (local.deletedAlbums?[id] != nil || previouslyEmptied)
        if restoring {
            let now = Date()
            for index in entries.indices { entries[index].added = now }
        }
        let changed = previous.count != entries.count || zip(previous, entries).contains { a, b in
            a.track.id != b.track.id || a.track.url != b.track.url || a.modified != b.modified || a.bytes != b.bytes || a.scannedOrder != b.scannedOrder
        }
        if changed || (selected && !entries.isEmpty) {
            try edit { catalog in
                catalog.imported.removeAll { oldIDs.contains($0.track.id) }
                catalog.imported += entries
                if selected || entries.isEmpty { catalog.deletedAlbums?.removeValue(forKey: id) }
                if restoring { catalog.deletedSongs?.subtract(newIDs) }
                if let link, !entries.isEmpty {
                    if catalog.folderLinks == nil { catalog.folderLinks = [:] }
                    catalog.folderLinks?[id] = link
                }
            }
            notifyRemovedTracks(removed)
        }
        if selected && entries.isEmpty { throw ImportFailure.noMedia }
        return selected ? entries.count : added.count
    }

    func scanAlbumFolders() async throws -> Int {
        await acquireScan()
        defer { releaseScan() }
        let fm = FileManager.default
        let root = LocalCatalog.albumDirectory
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey], options: .skipsHiddenFiles)
        let folders = try children.filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
        let names = Set(folders.map(\.lastPathComponent))
        let gone = local.imported.filter { $0.external != true && $0.albumFolder.map { !names.contains($0) } == true }
        if !gone.isEmpty {
            let ids = Set(gone.map(\.track.id))
            try edit { catalog in
                catalog.imported.removeAll { ids.contains($0.track.id) }
                for id in Set(gone.compactMap(\.albumID)) { catalog.deletedAlbums?.removeValue(forKey: id) }
            }
            notifyRemovedTracks(ids)
        }
        var count = 0
        var failure: Error?
        for folder in folders.sorted(by: {
            let a = try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate
            let b = try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate
            return (a ?? .distantPast) < (b ?? .distantPast)
        }) {
            do { count += try await reconcileAlbum(folder) } catch { failure = error }
        }
        for (id, link) in local.folderLinks ?? [:] {
            var resolved: URL?
            do {
                let url = try folderAccess.resolve(id, link: link)
                resolved = url
                if folderAccess.staleLinks.contains(id) || link.path != folderPath(url) {
                    let data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                    try edit { $0.folderLinks?[id] = .init(bookmark: data, path: folderPath(url)) }
                }
                count += try await reconcileAlbum(url, externalID: id)
            } catch {
                let ns = error as NSError
                let missing = ns.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(ns.code)
                if missing && !(resolved.map { fm.fileExists(atPath: $0.path) } ?? false) {
                    let gone = local.imported.filter { $0.external == true && $0.albumID == id }
                    try edit { catalog in
                        catalog.imported.removeAll { $0.external == true && $0.albumID == id }
                        catalog.folderLinks?.removeValue(forKey: id)
                        catalog.deletedAlbums?.removeValue(forKey: id)
                    }
                    folderAccess.release(id)
                    notifyRemovedTracks(Set(gone.map(\.track.id)))
                } else { failure = error }
            }
        }
        if let failure { throw failure }
        return count
    }
}
