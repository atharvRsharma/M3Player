import SwiftUI
import MediaPlayer
import ImageIO
import MusicKit

@MainActor
final class PlaylistPictures: ObservableObject {
    @Published private(set) var revisions: [UInt64: Int] = [:]
    private let images = NSCache<NSNumber, UIImage>()
    private static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PlaylistPictures", isDirectory: true)

    private static func file(_ id: UInt64) -> URL {
        directory.appendingPathComponent("\(id).jpg")
    }

    func hasPicture(_ id: UInt64) -> Bool {
        FileManager.default.fileExists(atPath: Self.file(id).path)
    }

    func picture(_ id: UInt64) async -> UIImage? {
        let key = NSNumber(value: id)
        if let cached = images.object(forKey: key) { return cached }
        let file = Self.file(id)
        let revision = revisions[id]
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            if let local = UIImage(contentsOfFile: file.path) { return local }
            let query = MPMediaQuery.playlists()
            query.addFilterPredicate(MPMediaPropertyPredicate(value: NSNumber(value: id), forProperty: MPMediaPlaylistPropertyPersistentID))
            guard let playlist = query.collections?.first as? MPMediaPlaylist else { return nil }
            if let name = playlist.name, MusicAuthorization.currentStatus == .authorized {
                var request = MusicLibraryRequest<MusicKit.Playlist>()
                request.filter(matching: \.name, equalTo: name)
                if let matches = try? await request.response().items {
                    let match = matches.first { $0.id.rawValue == String(id) } ?? (matches.count == 1 && !matches.hasNextBatch ? matches.first : nil)
                    if let url = match?.artwork?.url(width: 800, height: 800),
                       let bytes = url.isFileURL ? (try? Data(contentsOf: url)) : (try? await URLSession.shared.data(from: url).0),
                       let image = UIImage(data: bytes) { return image }
                }
            }
            let artwork = playlist.value(forProperty: MPMediaItemPropertyArtwork) as? MPMediaItemArtwork
            return artwork?.image(at: CGSize(width: 600, height: 600))
        }.value
        guard revision == revisions[id], !Task.isCancelled else { return nil }
        if let image { images.setObject(image, forKey: key) }
        return image
    }

    func set(_ data: Data, for id: UInt64) async throws {
        let jpeg = await Task.detached(priority: .userInitiated) { () -> Data? in
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceThumbnailMaxPixelSize: 1000,
                                            kCGImageSourceCreateThumbnailWithTransform: true]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return UIImage(cgImage: image).jpegData(compressionQuality: 0.9)
        }.value
        try Task.checkCancellation()
        guard let jpeg else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try jpeg.write(to: Self.file(id), options: .atomic)
        changed(id)
    }

    func reset(_ id: UInt64) throws {
        if hasPicture(id) { try FileManager.default.removeItem(at: Self.file(id)) }
        changed(id)
    }

    private func changed(_ id: UInt64) {
        images.removeObject(forKey: NSNumber(value: id))
        revisions[id, default: 0] += 1
    }
}
