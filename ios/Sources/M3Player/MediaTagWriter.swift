import AVFoundation
import MediaTags

enum MediaTagError: LocalizedError {
    case unsupported, busy
    var errorDescription: String? {
        switch self {
        case .unsupported: return "This media format could not store the requested tags. The original file was kept."
        case .busy: return "Another edit to this track is still saving."
        }
    }
}

enum MediaTagWriter {
    // File providers own linked albums. Coordinate replacement with the provider
    // and stage beside its destination so replacement stays on the same volume.
    static func replaceLinkedFile(at url: URL, with source: URL, backup: URL? = nil) throws {
        let fm = FileManager.default
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { destination in
            do {
                if let backup { try fm.copyItem(at: destination, to: backup) }
                let sibling = destination.deletingLastPathComponent().appendingPathComponent(".m3-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: sibling) }
                try fm.copyItem(at: source, to: sibling)
                _ = try fm.replaceItemAt(destination, withItemAt: sibling)
            } catch { writeError = error }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }

    static func prepare(_ track: MediaTrack, title: String, artist: String, jpeg: Data?, in folder: URL, albumTags: [String: String]) async throws -> URL {
        let fm = FileManager.default
        let output: URL
        if track.url.isFileURL {
            output = folder.appendingPathComponent("media").appendingPathExtension(track.url.pathExtension)
            try fm.copyItem(at: track.url, to: output)
        } else {
            let asset = AVURLAsset(url: track.url)
            let movie = track.kind == .video
            let type: AVFileType = movie ? .mp4 : .m4a
            output = folder.appendingPathComponent(movie ? "media.mp4" : "media.m4a")
            let presets = movie ? [AVAssetExportPresetPassthrough] : [AVAssetExportPresetPassthrough, AVAssetExportPresetAppleM4A]
            var failure: Error? = MediaTagError.unsupported
            for preset in presets {
                guard let session = AVAssetExportSession(asset: asset, presetName: preset),
                      session.supportedFileTypes.contains(type) else { continue }
                if fm.fileExists(atPath: output.path) { try fm.removeItem(at: output) }
                session.outputURL = output
                session.outputFileType = type
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    session.exportAsynchronously { done.resume() }
                }
                if session.status == .completed { failure = nil; break }
                failure = session.error ?? MediaTagError.unsupported
            }
            if let failure { throw failure }
        }
        let bytes = jpeg ?? Data()
        guard let length = UInt32(exactly: bytes.count) else { throw MediaTagError.unsupported }
        let keys = albumTags.keys.sorted()
        let values = keys.compactMap { albumTags[$0] }
        guard !values.contains(where: { $0.contains("\n") || $0.contains("\0") }) else { throw MediaTagError.unsupported }
        let written = bytes.withUnsafeBytes { buffer in
            m3_write_tags(output.path, title, artist, track.kind == .video,
                          buffer.bindMemory(to: UInt8.self).baseAddress, length, keys.joined(separator: "\n"), values.joined(separator: "\n"))
        }
        guard written else { throw MediaTagError.unsupported }
        return output
    }
}

extension MediaCatalog {
    func saveMetadata(track original: MediaTrack, title: String, artist: String, newCover: Data?, embed: Bool, albumTags: [String: String] = [:]) async throws {
        let track = local.decorated(original)
        guard metadataWrites.insert(track.id).inserted else { throw MediaTagError.busy }
        defer { metadataWrites.remove(track.id) }
        let fm = FileManager.default
        let directory = LocalCatalog.directory
        let staging = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let cover = MediaInfoView.cover(track.id)
        let jpeg = newCover ?? (try? Data(contentsOf: cover))
        var taggedName = local.info[track.id]?.taggedFile
        let linkedURL = local.imported.first { $0.external == true && $0.track.id == track.id }?.resolved.url
        var replacements: [(URL, URL)] = []
        if embed {
            let result = try await Task.detached(priority: .userInitiated) {
                try await MediaTagWriter.prepare(track, title: title, artist: artist, jpeg: jpeg, in: staging, albumTags: albumTags)
            }.value
            let managed = track.url.isFileURL && (track.url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path ||
                track.url.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(LocalCatalog.albumDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/"))
            let dest = linkedURL ?? (managed ? track.url : directory.appendingPathComponent("edited-\(track.id).\(result.pathExtension)"))
            if linkedURL != nil { taggedName = nil }
            else if !managed { taggedName = dest.lastPathComponent }
            replacements.append((result, dest))
        }
        if let newCover {
            let staged = staging.appendingPathComponent("cover.jpg")
            try newCover.write(to: staged)
            replacements.append((staged, cover))
        }
        // Hard-link the previous versions: rollback doesn't require a second
        // full movie copy, and active players can finish reading the old inode.
        var installed: [(URL, URL?)] = []
        do {
            for (source, dest) in replacements {
                var backup: URL?
                if dest == linkedURL {
                    let previous = staging.appendingPathComponent(UUID().uuidString)
                    try MediaTagWriter.replaceLinkedFile(at: dest, with: source, backup: previous)
                    backup = previous
                } else if fm.fileExists(atPath: dest.path) {
                    let link = staging.appendingPathComponent(UUID().uuidString)
                    try fm.linkItem(at: dest, to: link)
                    backup = link
                    _ = try fm.replaceItemAt(dest, withItemAt: source)
                } else { try fm.moveItem(at: source, to: dest) }
                installed.append((dest, backup))
            }
            try edit { catalog in
                let tags = (catalog.info[track.id]?.albumTags ?? [:]).merging(albumTags) { _, new in new }
                catalog.info[track.id] = .init(title: title, artist: artist, taggedFile: taggedName, albumTags: tags)
            }
        } catch {
            for (dest, backup) in installed.reversed() {
                if let backup, dest == linkedURL { try MediaTagWriter.replaceLinkedFile(at: dest, with: backup) }
                else if let backup { _ = try fm.replaceItemAt(dest, withItemAt: backup) }
                else { try fm.removeItem(at: dest) }
            }
            throw error
        }
        NotificationCenter.default.post(name: .mediaCoverChanged, object: track.id,
                                        userInfo: ["track": local.decorated(track)])
    }
}
