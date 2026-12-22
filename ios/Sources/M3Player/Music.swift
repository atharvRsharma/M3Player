import SwiftUI
import MediaPlayer
import AVFoundation
import ImageIO
import PhotosUI
import UniformTypeIdentifiers

private let pickAccent = Color(red: 0, green: 0.667, blue: 1)   // same #00aaff as the selection border

// MARK: - Model (metadata only; nothing here creates a slot player)

struct MediaTrack: Identifiable, Codable, @unchecked Sendable {
    let id: UInt64                 // MPMediaEntityPersistentID
    var liveItem: MPMediaItem? = nil
    private enum CodingKeys: String, CodingKey {
        case id, title, artist, album, duration, order, url, kind
    }
    private static let resolvedItems = NSCache<NSNumber, MPMediaItem>()

    // Restored tracks already have playable URLs. Resolve the system object only for artwork or lyrics.
    var item: MPMediaItem? {
        if let liveItem { return liveItem }
        let key = NSNumber(value: id)
        if let cached = Self.resolvedItems.object(forKey: key) { return cached }
        return freshItem()
    }

    fileprivate func freshItem() -> MPMediaItem? {
        guard !url.isFileURL else { return nil }
        let key = NSNumber(value: id)
        let filter = MPMediaPropertyPredicate(value: key, forProperty: MPMediaItemPropertyPersistentID)
        guard let found = MPMediaQuery(filterPredicates: [filter]).items?.first else { return nil }
        Self.resolvedItems.setObject(found, forKey: key)
        return found
    }
    var title: String
    var artist: String
    var album: String
    let duration: TimeInterval
    var order: Int                 // disc * 10000 + track number
    var url: URL
    let kind: MediaKind            // .audio or .video
}

/// An album, a playlist, a TV season, an audiobook...
struct MediaGroup: Identifiable, Codable, @unchecked Sendable {
    let id: UInt64
    var title: String
    var subtitle: String
    var tracks: [MediaTrack]
    let latestAddition: Date?
    var releaseDate: Date?
    let representativeIndex: Int?
    var catalogKey: UInt64? = nil
    var art: MediaTrack? {
        if let representativeIndex, tracks.indices.contains(representativeIndex) { return tracks[representativeIndex] }
        return tracks.first
    }
}

struct GroupSection: Identifiable {
    let id: String
    let title: String?
    var groups: [MediaGroup]
}

/// Tags handed to a slot so it doesn't have to wait for asset metadata.
struct TrackInfo {
    let title: String
    let artist: String
    let lyrics: String
    let cover: UIImage?
}

enum CatalogSource: String, Hashable {
    case albums, songs, playlists, movies, tvShows, homeVideos, musicVideos, audiobooks

    var emptyTitle: String {
        switch self {
        case .albums, .songs, .playlists: return "No music on this iPhone yet"
        case .audiobooks:                 return "No audiobooks on this iPhone"
        default:                          return "No videos here"
        }
    }

    var emptyHint: String {
        switch self {
        case .albums, .songs, .playlists:
            return "Sync songs from iTunes / Finder (Music → Sync), then pull down to reload. Apple Music downloads are protected and can't play here."
        case .audiobooks:
            return "Only DRM-free audiobooks (m4b / mp3) can play here. Audible and iTunes Store books are protected."
        default:
            return "Only DRM-free videos can play here (your own mp4 / m4v / mov synced from a computer). iTunes Store purchases are protected."
        }
    }
}

enum GroupSort { case artistThenTitle, title }

private enum AlbumSort: String, CaseIterable {
    case recentlyAdded = "Recently Added"
    case artist = "Artist Name"
    case title = "Album Name"
    case release = "Release Date"

    var usesDates: Bool { self == .recentlyAdded || self == .release }

    func precedes(_ lhs: MediaGroup, _ rhs: MediaGroup, ascending: Bool) -> Bool {
        let comparison: ComparisonResult
        switch self {
        case .artist: comparison = lhs.subtitle.localizedStandardCompare(rhs.subtitle)
        case .title: comparison = lhs.title.localizedStandardCompare(rhs.title)
        case .recentlyAdded, .release:
            let left = self == .release ? lhs.releaseDate : lhs.latestAddition
            let right = self == .release ? rhs.releaseDate : rhs.latestAddition
            switch (left, right) {
            case let (l?, r?): comparison = l.compare(r)
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): comparison = .orderedSame
            }
        }
        if comparison != .orderedSame {
            return comparison == (ascending ? .orderedAscending : .orderedDescending)
        }
        let title = lhs.title.localizedStandardCompare(rhs.title)
        if title != .orderedSame { return title == .orderedAscending }
        let artist = lhs.subtitle.localizedStandardCompare(rhs.subtitle)
        if artist != .orderedSame { return artist == .orderedAscending }
        return lhs.id < rhs.id
    }
}

enum CatalogScan: Codable, @unchecked Sendable {
    case groups([MediaGroup])
    case flat([MediaTrack])
}

struct GroupRef: Hashable {
    let source: CatalogSource
    let id: UInt64
}

struct RecentCollection: Identifiable {
    let id: GroupRef
    let group: MediaGroup
}

/// How albums / playlists / seasons are laid out.
enum GroupStyle: String, CaseIterable, Identifiable {
    case list, grid, banner
    var id: String { rawValue }

    var title: String {
        switch self {
        case .list:   return "List"
        case .grid:   return "Grid"
        case .banner: return "Banner"
        }
    }

    var icon: String {
        switch self {
        case .list:   return "list.bullet"
        case .grid:   return "square.grid.2x2"
        case .banner: return "rectangle.grid.1x2"
        }
    }
}

// MARK: - The synced library (what iTunes / Finder put in the Music, TV and Audiobooks libraries)

@MainActor
final class MediaCatalog: ObservableObject {
    enum Access { case unknown, granted, denied }

    @Published private(set) var access: Access = .unknown
    @Published private(set) var groupsBySource: [CatalogSource: [MediaGroup]] = [:]
    @Published private(set) var tracksBySource: [CatalogSource: [MediaTrack]] = [:]
    @Published private(set) var loaded: Set<CatalogSource> = []
    @Published private(set) var picks: [UInt64] = []        // tap order = slot order
    @Published private(set) var selecting = false           // multi-select mode (to add several to Slots)

    private var loading: Set<CatalogSource> = []
    private var loadWaiters: [CatalogSource: [CheckedContinuation<Void, Never>]] = [:]
    private(set) var recentCollections: [RecentCollection] = []
    private var albumOrder: (sort: AlbumSort, ascending: Bool, groups: [MediaGroup])?
    private(set) var albumIDForTrack: [UInt64: UInt64] = [:]
    private(set) var albumsByArtist: [String: [MediaGroup]] = [:]
    private(set) var artistNames: [String] = []
    private var pickSet: Set<UInt64> = []
    private var byID: [UInt64: MediaTrack] = [:]
    private var accessTask: Task<Bool, Never>?
    private var watchingLibrary = false
    private var base: [CatalogSource: CatalogScan] = [:]
    private(set) var local = LocalCatalog.read()
    let folderAccess = AlbumFolderAccess()
    var scanningFolders = false
    var folderWaiters: [CheckedContinuation<Void, Never>] = []

    init() {
        for (id, link) in local.folderLinks ?? [:] {
            guard let url = try? folderAccess.resolve(id, link: link) else { continue }
            for index in local.imported.indices where local.imported[index].external == true && local.imported[index].albumID == id {
                let path = local.imported[index].file
                local.imported[index].track.url = url.appendingPathComponent(path)
            }
        }
    }
    var metadataWrites: Set<UInt64> = []

    func edit(_ change: (inout LocalCatalog) throws -> Void) throws {
        var next = local
        try change(&next)
        try next.save()
        local = next
        for s in [CatalogSource.albums, .songs, .movies, .playlists] {
            if let scan = base[s] { publish(scan, for: s) }
        }
    }

    deinit {
        if watchingLibrary { MPMediaLibrary.default().endGeneratingLibraryChangeNotifications() }
    }

    // MARK: loading (lazy, one list at a time, nothing is turned into a slot)

    func ensureAccess() async -> Bool {
        if access == .granted { return true }
        if let t = accessTask { return await t.value }
        let t = Task { () -> Bool in
            var st = MPMediaLibrary.authorizationStatus()
            if st == .notDetermined { st = await MediaCatalog.requestAccess() }
            return st == .authorized
        }
        accessTask = t
        let ok = await t.value
        accessTask = nil
        access = ok ? .granted : .denied
        if ok && !watchingLibrary {
            MPMediaLibrary.default().beginGeneratingLibraryChangeNotifications()
            watchingLibrary = true
        }
        return ok
    }

    func load(_ s: CatalogSource) async {
        if loaded.contains(s) { return }
        await fetch(s)
    }

    /// Start warming Albums while Slots is on screen; never prompt until the user opens Music.
    func warmAlbums() async {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return }
        await warmMusicLists()
    }

    func warmMusicLists() async {
        async let albums: Void = load(.albums)
        async let playlists: Void = load(.playlists)
        async let songs: Void = load(.songs)
        _ = await (albums, playlists, songs)
    }

    /// Pull-to-refresh, e.g. after a new sync.
    func reload(_ s: CatalogSource) async { await fetch(s, refresh: true) }

    private func fetch(_ s: CatalogSource, refresh: Bool = false) async {
        guard await ensureAccess() else {
            publish([CatalogSource.albums, .playlists, .tvShows, .audiobooks].contains(s) ? .groups([]) : .flat([]), for: s)
            return
        }
        if loading.contains(s) {
            await withCheckedContinuation { loadWaiters[s, default: []].append($0) }
            return
        }
        loading.insert(s)
        defer {
            loading.remove(s)
            loadWaiters.removeValue(forKey: s)?.forEach { $0.resume() }
        }
        let modified: Date?
        if s == .albums || s == .songs || s == .playlists {
            let revision = Task.detached { MPMediaLibrary.default().lastModifiedDate }
            if !refresh, let snapshot = await Task.detached(operation: { CatalogSnapshot.read(s) }).value {
                publish(snapshot.result, for: s)
                modified = await revision.value
                // A snapshot has no live MPMediaItems. Rebind albums in the background even
                // when only the artwork index changed (lastModifiedDate can stay the same).
                if snapshot.modified == modified && s != .albums { return }
            } else {
                modified = await revision.value
            }
        } else {
            modified = nil
        }
        let result = await Task.detached(priority: .userInitiated) { MediaCatalog.scan(s) }.value
        if s == .songs, case .flat(let before)? = base[s], case .flat(let after) = result {
            notifyRemovedTracks(Set(before.map(\.id)).subtracting(after.map(\.id)))
        }
        publish(result, for: s)
        if let modified {
            await Task.detached(priority: .utility) {
                CatalogSnapshot(modified: modified, result: result).save(s)
            }.value
        }
    }

    private func publish(_ result: CatalogScan, for s: CatalogSource) {
        base[s] = result
        switch local.merging(result, source: s) {
        case .groups(let g):
            if s == .albums {
                albumOrder = nil
                albumIDForTrack.removeAll(keepingCapacity: true)
                albumsByArtist.removeAll(keepingCapacity: true)
                var names: [String: String] = [:]
                for album in g {
                    // Include track artists as well as album artists for compilations.
                    var artists: Set<String> = [album.subtitle]
                    for track in album.tracks {
                        albumIDForTrack[track.id] = album.id
                        artists.insert(track.artist)
                    }
                    var seen: Set<String> = []
                    for artist in artists where !artist.isEmpty {
                        let key = artist.lowercased()
                        if seen.insert(key).inserted {
                            names[key] = artist
                            albumsByArtist[key, default: []].append(album)
                        }
                    }
                }
                artistNames = names.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }
            groupsBySource[s] = g
            if s == .albums || s == .playlists {
                recentCollections = [CatalogSource.albums, .playlists].flatMap { source in
                    (groupsBySource[source] ?? []).map { RecentCollection(id: GroupRef(source: source, id: $0.id), group: $0) }
                }.sorted { lhs, rhs in
                    let left = lhs.group.latestAddition ?? .distantPast
                    let right = rhs.group.latestAddition ?? .distantPast
                    if left != right { return left > right }
                    let name = lhs.group.title.localizedStandardCompare(rhs.group.title)
                    if name != .orderedSame { return name == .orderedAscending }
                    if lhs.id.source != rhs.id.source { return lhs.id.source == .albums }
                    return lhs.id.id < rhs.id.id
                }
            }
            for group in g {
                for track in group.tracks { byID[track.id] = track }
            }
        case .flat(let f):
            tracksBySource[s] = f
            for t in f { byID[t.id] = t }
        }
        loaded.insert(s)
    }

    func group(_ ref: GroupRef) -> MediaGroup? {
        groupsBySource[ref.source]?.first { $0.id == ref.id }
    }

    fileprivate func sortedAlbums(by sort: AlbumSort, ascending: Bool) -> [MediaGroup] {
        if let cached = albumOrder, cached.sort == sort, cached.ascending == ascending {
            return cached.groups
        }
        let sorted = (groupsBySource[.albums] ?? []).sorted { sort.precedes($0, $1, ascending: ascending) }
        albumOrder = (sort, ascending, sorted)
        return sorted
    }

    nonisolated static func requestAccess() async -> MPMediaLibraryAuthorizationStatus {
        await withCheckedContinuation { cont in
            MPMediaLibrary.requestAuthorization { cont.resume(returning: $0) }
        }
    }

    // MARK: scanning

    nonisolated static func scan(_ s: CatalogSource) -> CatalogScan {
        switch s {
        case .albums:
            return .groups(groups(
                MPMediaQuery.albums(),
                title: { $0.representativeItem?.albumTitle },
                sub: { $0.representativeItem?.albumArtist ?? $0.representativeItem?.artist },
                fallback: ("Unknown Album", "Unknown Artist"), keepOrder: false, sort: .artistThenTitle,
                includeAlbumDates: true))
        case .playlists:
            return .groups(groups(
                MPMediaQuery.playlists(),
                title: { ($0 as? MPMediaPlaylist)?.name },
                sub: { _ in nil },
                fallback: ("Untitled Playlist", ""), keepOrder: true, sort: .title))
        case .tvShows:
            return .groups(groups(
                typed(.tvShow, .album),
                title: { $0.representativeItem?.albumTitle ?? $0.representativeItem?.title },
                sub: { $0.representativeItem?.artist },
                fallback: ("Unknown Show", ""), keepOrder: false, sort: .title))
        case .audiobooks:
            return .groups(groups(
                MPMediaQuery.audiobooks(),
                title: { $0.representativeItem?.albumTitle ?? $0.representativeItem?.title },
                sub: { $0.representativeItem?.artist },
                fallback: ("Unknown Book", ""), keepOrder: false, sort: .title))
        case .songs:       return flat(MPMediaQuery.songs())
        case .movies:      return flat(typed(.movie, .title))
        case .homeVideos:  return flat(typed(.homeVideo, .title))
        case .musicVideos: return flat(typed(.musicVideo, .title))
        }
    }

    nonisolated static func typed(_ t: MPMediaType, _ g: MPMediaGrouping) -> MPMediaQuery {
        let q = MPMediaQuery()
        q.addFilterPredicate(MPMediaPropertyPredicate(
            value: NSNumber(value: t.rawValue),
            forProperty: MPMediaItemPropertyMediaType,
            comparisonType: .equalTo))
        q.groupingType = g
        return q
    }

    nonisolated static func track(_ it: MPMediaItem) -> MediaTrack? {
        guard let url = it.assetURL else { return nil }       // iCloud-only / DRM: not playable here
        let isVideo = (it.mediaType.rawValue & MPMediaType.anyVideo.rawValue) != 0
        return MediaTrack(
            id: it.persistentID, liveItem: it,
            title: it.title ?? url.deletingPathExtension().lastPathComponent,
            artist: it.artist ?? "",
            album: it.albumTitle ?? "",
            duration: it.playbackDuration,
            order: it.discNumber * 10000 + it.albumTrackNumber,
            url: url,
            kind: isVideo ? .video : .audio)
    }

    nonisolated static func flat(_ q: MPMediaQuery) -> CatalogScan {
        let list = (q.items ?? []).compactMap { track($0) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return .flat(list)
    }

    nonisolated static func groups(
        _ q: MPMediaQuery,
        title: (MPMediaItemCollection) -> String?,
        sub: (MPMediaItemCollection) -> String?,
        fallback: (String, String),
        keepOrder: Bool,
        sort: GroupSort,
        includeAlbumDates: Bool = false
    ) -> [MediaGroup] {
        var out: [MediaGroup] = []
        var playlistTracks: [UInt64: MediaTrack] = [:]
        for col in q.collections ?? [] {
            let playlist = col is MPMediaPlaylist
            var list = col.items.compactMap { item -> MediaTrack? in
                if playlist, let known = playlistTracks[item.persistentID] { return known }
                guard let playable = track(item) else { return nil }
                if playlist { playlistTracks[playable.id] = playable }
                return playable
            }
            if list.isEmpty && !playlist { continue }
            if !keepOrder {
                list.sort { a, b in
                    if a.order != b.order { return a.order < b.order }
                    return a.title.localizedStandardCompare(b.title) == .orderedAscending
                }
            }
            out.append(MediaGroup(
                id: col.persistentID,
                title: title(col) ?? fallback.0,
                subtitle: sub(col) ?? fallback.1,
                tracks: list,
                latestAddition: (includeAlbumDates || col is MPMediaPlaylist) ? list.lazy.compactMap { $0.liveItem?.dateAdded }.max() : nil,
                releaseDate: includeAlbumDates ? list.lazy.compactMap { $0.liveItem?.releaseDate }.min() : nil,
                representativeIndex: col.representativeItem.flatMap { representative in
                    list.firstIndex { $0.id == representative.persistentID }
                }))
        }
        out.sort { a, b in
            if sort == .artistThenTitle {
                let c = a.subtitle.localizedStandardCompare(b.subtitle)
                if c != .orderedSame { return c == .orderedAscending }
            }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
        return out
    }

    // MARK: selection mode (tap order is kept: it becomes the slot order)

    func setSelecting(_ on: Bool) {
        selecting = on
        if !on { clearPicks() }
    }

    func isPicked(_ id: UInt64) -> Bool { pickSet.contains(id) }

    func toggle(_ t: MediaTrack) {
        if pickSet.remove(t.id) != nil {
            picks.removeAll { $0 == t.id }
        } else {
            pickSet.insert(t.id)
            picks.append(t.id)
        }
    }

    func toggleGroup(_ g: MediaGroup) {
        let ids = g.tracks.map { $0.id }
        if ids.allSatisfy({ pickSet.contains($0) }) {
            let gone = Set(ids)
            pickSet.subtract(gone)
            picks.removeAll { gone.contains($0) }
        } else {
            for id in ids where !pickSet.contains(id) {
                pickSet.insert(id)
                picks.append(id)
            }
        }
    }

    /// 0 none, 1 some, 2 all
    func coverage(_ g: MediaGroup) -> Int {
        let n = g.tracks.filter { pickSet.contains($0.id) }.count
        return n == 0 ? 0 : (n == g.tracks.count ? 2 : 1)
    }

    func pickedTracks() -> [MediaTrack] { picks.compactMap { byID[$0] } }

    func clearPicks() {
        pickSet = []
        picks = []
    }
}

extension Library {
    func makeItem(_ t: MediaTrack) -> MediaItem {
        let cover: UIImage? = (t.kind == .audio)
            ? t.item?.artwork?.image(at: CGSize(width: 600, height: 600)) : nil
        let info = TrackInfo(
            title: t.title, artist: t.artist,
            lyrics: t.kind == .audio ? (t.item?.lyrics ?? "") : "",
            cover: cover)
        return MediaItem(url: t.url, kind: t.kind, info: info)
    }

    /// Slots (paused, like every other slot) go into the space you're looking at: the Slots top level, or the open group.
    func addTracks(_ tracks: [MediaTrack]) {
        fullscreenID = nil
        for t in tracks { append(makeItem(t)) }
    }

    /// The whole list becomes one group slot.
    func addTracksAsGroup(_ name: String, _ tracks: [MediaTrack]) {
        addGroup(name, tracks.map { makeItem($0) })
    }
}

// MARK: - A browsable tab (Music, Playlists, Videos, Audiobooks)

enum ListLayout { case all, groups, artists, flat }

struct TabMode: Identifiable {
    let name: String
    let source: CatalogSource
    let layout: ListLayout
    var id: String { name }
}

struct CatalogTab: View {
    let title: String
    let modes: [TabMode]
    @ObservedObject var catalog: MediaCatalog
    var musicPath: Binding<NavigationPath>?
    @State private var localPath = NavigationPath()
    @AppStorage("groupStyle") private var style: GroupStyle = .list
    @AppStorage("albumSort") private var albumSort: AlbumSort = .recentlyAdded
    @AppStorage("albumSortAscending") private var albumAscending = false
    @State private var idx = 0
    @State private var search = ""
    @EnvironmentObject var player: NowPlaying

    private var mode: TabMode { modes[min(idx, modes.count - 1)] }
    private var browsingAlbums: Bool { mode.source == .albums && mode.layout == .groups }

    var body: some View {
        NavigationStack(path: musicPath ?? $localPath) {
            VStack(spacing: 0) {
                if modes.first?.layout == .all {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(modes.indices, id: \.self) { i in
                                Button(modes[i].name) { idx = i }
                                    .buttonStyle(.bordered)
                                    .tint(i == idx ? appAccent : .gray)
                                    .accessibilityAddTraits(i == idx ? .isSelected : [])
                            }
                        }.padding(.horizontal)
                    }.padding(.vertical, 6)
                } else if modes.count > 1 {
                    Picker("", selection: $idx) {
                        ForEach(modes.indices, id: \.self) { i in Text(modes[i].name).tag(i) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                }
                content
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack {
                        if mode.layout == .groups { styleMenu }
                        if [.movies, .albums, .playlists].contains(mode.source) {
                            CatalogAddButton(source: mode.source, catalog: catalog)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if catalog.selecting { FinishMusicSelection(catalog: catalog) }
                    else { Button("Select") { catalog.setSelecting(true) } }
                }
            }
            .navigationDestination(for: GroupRef.self) { ref in
                 if let g = catalog.group(ref) { GroupDetail(group: g, catalog: catalog, isAlbum: ref.source == .albums, isPlaylist: ref.source == .playlists) }
            }
            .navigationDestination(for: MusicDestination.self) { destination in
                MusicDestinationView(destination: destination, catalog: catalog)
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: mode.layout == .all ? "Songs, artists, albums, playlists" : "Search \(mode.name)")
            .onChange(of: idx) { _ in search = "" }
        }
        .task(id: idx) {
            let selection = mode
            if selection.layout == .all { await catalog.warmMusicLists() }
            else { await catalog.load(selection.source) }
        }
    }

    private var styleMenu: some View {
        Menu {
            if browsingAlbums {
                Picker("Sort Albums By", selection: Binding(get: { albumSort }, set: { sort in
                    albumSort = sort
                    albumAscending = !sort.usesDates
                })) {
                    ForEach(AlbumSort.allCases, id: \.self) { sort in Text(sort.rawValue).tag(sort) }
                }
                Picker("Order", selection: $albumAscending) {
                    Text(albumSort.usesDates ? "Newest First" : "Z–A").tag(false)
                    Text(albumSort.usesDates ? "Oldest First" : "A–Z").tag(true)
                }
                Divider()
            }
            Picker("View as", selection: $style) {
                ForEach(GroupStyle.allCases) { s in
                    Label(s.title, systemImage: s.icon).tag(s)
                }
            }
        } label: {
            Image(systemName: browsingAlbums ? "arrow.up.arrow.down" : style.icon)
        }
        .accessibilityLabel(browsingAlbums ? "Album sorting and layout" : "View as")
    }

    // MARK: states

    @ViewBuilder private var content: some View {
        if catalog.access == .denied && isEmpty {
            PermissionDenied(what: "your media library")
        } else if mode.layout == .all && !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            LibrarySearchResults(query: search.trimmingCharacters(in: .whitespacesAndNewlines), catalog: catalog)
        } else if mode.layout == .all && !catalog.recentCollections.isEmpty {
            recentList
        } else if !catalog.loaded.contains(mode.source) || (mode.layout == .all && !catalog.loaded.contains(.playlists)) {
            VStack(spacing: 12) {
                ProgressView()
                Text("Reading your library…").font(.callout).foregroundColor(.gray)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "tray").font(.system(size: 40))
                Text(mode.source.emptyTitle).font(.headline)
                Text(mode.source.emptyHint).font(.callout).multilineTextAlignment(.center)
                Button("Reload") { Task { await refresh() } }.buttonStyle(.bordered)
            }
            .foregroundColor(.gray)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if mode.layout != .groups || style == .list {
            listView
        } else {
            cardsView
        }
    }

    private var isEmpty: Bool {
        switch mode.layout {
        case .all: return catalog.recentCollections.isEmpty
        case .groups, .artists: return catalog.groupsBySource[mode.source]?.isEmpty ?? true
        case .flat:             return catalog.tracksBySource[mode.source]?.isEmpty ?? true
        }
    }

    private func refresh() async {
        let selection = mode
        await catalog.reload(selection.source)
        if selection.layout == .all { await catalog.reload(.playlists) }
    }

    private var recentList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Recently Added").font(.title2.bold())
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
                    ForEach(filteredRecent) { entry in
                        GroupCard(group: entry.group, ref: entry.id, catalog: catalog, showKind: true)
                    }
                }
            }.padding(.horizontal).padding(.vertical, 8)
        }.refreshable { await refresh() }
    }

    private var filteredRecent: [RecentCollection] {
        guard !search.isEmpty else { return catalog.recentCollections }
        return catalog.recentCollections.filter {
            $0.group.title.localizedCaseInsensitiveContains(search) || $0.group.subtitle.localizedCaseInsensitiveContains(search)
        }
    }

    // MARK: list style

    private var listView: some View {
        List {
            switch mode.layout {
            case .all: EmptyView()
            case .flat:
                let tracks = filteredTracks
                if mode.source == .songs && !tracks.isEmpty && !catalog.selecting {
                    Button { player.start(tracks, at: 0, shuffle: true) } label: {
                        Label("Shuffle Songs", systemImage: "shuffle")
                    }
                }
                if mode.source == .movies {
                    let paths = Dictionary(uniqueKeysWithValues: catalog.local.imported.compactMap { entry in
                        entry.folder.map { (entry.track.id, $0) }
                    })
                    let folders = Dictionary(grouping: tracks) { paths[$0.id] ?? "" }
                    ForEach(folders.keys.sorted(), id: \.self) { folder in
                        Section(folder.isEmpty ? "Movies" : folder) { flatRows(folders[folder] ?? []) }
                    }
                } else {
                    flatRows(tracks)
                }
            case .artists:
                ForEach(sections) { section in
                    NavigationLink(value: MusicDestination.artist(section.id)) {
                        Label(section.title ?? "Unknown Artist", systemImage: "music.mic")
                    }
                }
            case .groups:
                ForEach(sections) { s in
                    if let t = s.title {
                        Section(t) { groupRows(s) }
                    } else {
                        groupRows(s)
                    }
                }
            }
        }
        .listStyle(.plain)
        .refreshable { await catalog.reload(mode.source) }
    }

    private func flatRows(_ tracks: [MediaTrack]) -> some View {
        ForEach(tracks.indices, id: \.self) { i in
            SongRow(index: i, context: tracks, catalog: catalog, showAlbum: true)
        }
    }

    @ViewBuilder private func groupRows(_ s: GroupSection) -> some View {
        ForEach(s.groups) { g in
            GroupRow(group: g, ref: GroupRef(source: mode.source, id: g.id), catalog: catalog)
        }
    }

    // MARK: grid / banner style

    private var cardsView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                ForEach(sections) { s in
                    Section {
                        if style == .grid {
                            LazyVGrid(
                                columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                                spacing: 16
                            ) {
                                ForEach(s.groups) { g in
                                    GroupCard(group: g, ref: GroupRef(source: mode.source, id: g.id), catalog: catalog)
                                }
                            }
                            .padding(.horizontal, 12)
                        } else {
                            ForEach(s.groups) { g in
                                BannerCard(group: g, ref: GroupRef(source: mode.source, id: g.id), catalog: catalog)
                                    .padding(.horizontal, 12)
                            }
                        }
                    } header: {
                        if let t = s.title {
                            Text(t)
                                .font(.headline)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.black)
                        }
                    }
                }
            }
            .padding(.bottom, 12)
        }
        .refreshable { await catalog.reload(mode.source) }
    }

    // MARK: filtering

    private var filteredGroups: [MediaGroup] {
        let all = browsingAlbums ? catalog.sortedAlbums(by: albumSort, ascending: albumAscending)
                                 : catalog.groupsBySource[mode.source] ?? []
        let q = search.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return all }
        return all.filter { g in
            g.title.localizedCaseInsensitiveContains(q) || g.subtitle.localizedCaseInsensitiveContains(q)
                || g.tracks.contains { $0.title.localizedCaseInsensitiveContains(q) }
        }
    }

    private var filteredTracks: [MediaTrack] {
        let all = catalog.tracksBySource[mode.source] ?? []
        let q = search.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return all }
        return all.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.artist.localizedCaseInsensitiveContains(q)
                || $0.album.localizedCaseInsensitiveContains(q)
        }
    }

    private var sections: [GroupSection] {
        let gs = filteredGroups
        if mode.layout == .artists {
            let byArtist = Dictionary(grouping: gs, by: \.subtitle)
            return byArtist.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { artist in
                GroupSection(id: artist, title: artist.isEmpty ? "Unknown Artist" : artist, groups: byArtist[artist] ?? [])
            }
        }
        return [GroupSection(id: "all", title: nil, groups: gs)]
    }
}

// MARK: - Group actions (Play / Shuffle / Add to Slots)

struct GroupMenuItems: View {
    let group: MediaGroup
    @EnvironmentObject var player: NowPlaying
    @EnvironmentObject var lib: Library

    var body: some View {
        Button { player.start(group.tracks, at: 0) } label: { Label("Play", systemImage: "play.fill") }
        Button { player.start(group.tracks, at: 0, shuffle: true) } label: { Label("Shuffle", systemImage: "shuffle") }
        QueueActions(tracks: group.tracks)
        Divider()
        Button {
            lib.addTracks(group.tracks)
            lib.announce("Added \(group.tracks.count) to \(lib.spaceName)")
        } label: {
            Label("Add to Slots", systemImage: "plus.square")
        }
        Button {
            lib.addTracksAsGroup(group.title, group.tracks)
            lib.announce("Added group “\(group.title)”")
        } label: {
            Label("Add to Slots as a group", systemImage: "rectangle.stack.badge.plus")
        }
    }
}

struct GroupMenu: View {
    let group: MediaGroup
    var body: some View {
        Menu {
            GroupMenuItems(group: group)
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
    }
}

private struct CollectionContextMenu: ViewModifier {
    let group: MediaGroup
    let ref: GroupRef
    @ObservedObject var catalog: MediaCatalog
    @EnvironmentObject var lib: Library
    @State private var scanning = false
    @State private var deleting = false

    func body(content: Content) -> some View {
        content.contextMenu {
            GroupMenuItems(group: group)
            if ref.source == .albums {
                Divider()
                Button("Scan Album Metadata…") { scanning = true }
                Button("Delete from Library…", role: .destructive) { deleting = true }
            }
        }
        .sheet(isPresented: $scanning) { AlbumScanView(album: group, catalog: catalog) }
        .confirmationDialog("Delete \(group.title) from M3Player?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete from Library", role: .destructive) {
                do { try catalog.deleteFromLibrary(group) }
                catch { lib.announce(error.localizedDescription) }
            }
        } message: { Text("Source files, playlists and Slots are kept.") }
    }
}

private func groupSubtitle(_ g: MediaGroup) -> String {
    let n = g.tracks.count
    let count = g.tracks.first?.kind == .video
        ? "\(n) video\(n == 1 ? "" : "s")" : "\(n) track\(n == 1 ? "" : "s")"
    return [g.subtitle, count].filter { !$0.isEmpty }.joined(separator: " · ")
}

private func groupIcon(_ g: MediaGroup) -> String {
    g.tracks.first?.kind == .video ? "film" : "music.note"
}

struct GroupRow: View {
    let group: MediaGroup
    let ref: GroupRef
    @ObservedObject var catalog: MediaCatalog

    var body: some View {
        HStack(spacing: 10) {
            if catalog.selecting {
                Button { catalog.toggleGroup(group) } label: { SelectDot(state: catalog.coverage(group)) }
                    .buttonStyle(.borderless)
            }
            NavigationLink(value: ref) {
                HStack(spacing: 12) {
                    CollectionCover(group: group, album: ref.source == .albums, playlist: ref.source == .playlists, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.title).lineLimit(1)
                        Text(groupSubtitle(group))
                            .font(.caption).foregroundColor(.gray).lineLimit(1)
                    }
                }
            }
            if !catalog.selecting { GroupMenu(group: group) }
        }
        .modifier(CollectionContextMenu(group: group, ref: ref, catalog: catalog))
    }
}

struct GroupCard: View {
    let group: MediaGroup
    let ref: GroupRef
    @ObservedObject var catalog: MediaCatalog
    var showKind = false

    private var label: some View {
        VStack(alignment: .leading, spacing: 6) {
            CollectionCover(group: group, album: ref.source == .albums, playlist: ref.source == .playlists)
                .overlay(alignment: .topLeading) {
                    if catalog.selecting {
                        SelectDot(state: catalog.coverage(group)).padding(6).shadow(radius: 2)
                    }
                }
            Text(group.title).font(.subheadline).lineLimit(1).foregroundColor(.white)
            Text((showKind ? (ref.source == .playlists ? "Playlist · " : "Album · ") : "") + groupSubtitle(group))
                .font(.caption).foregroundColor(.gray).lineLimit(1)
        }
    }

    var body: some View {
        Group {
            if catalog.selecting {
                Button { catalog.toggleGroup(group) } label: { label }
            } else {
                NavigationLink(value: ref) { label }
            }
        }
        .buttonStyle(.plain)
        .modifier(CollectionContextMenu(group: group, ref: ref, catalog: catalog))
    }
}

struct BannerCard: View {
    let group: MediaGroup
    let ref: GroupRef
    @ObservedObject var catalog: MediaCatalog

    private var label: some View {
        CollectionCover(group: group, album: ref.source == .albums, playlist: ref.source == .playlists, aspect: 2.1)
            .overlay(
                LinearGradient(colors: [.clear, Color.black.opacity(0.78)], startPoint: .center, endPoint: .bottom)
            )
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.title).font(.title3.bold()).lineLimit(1)
                    Text(groupSubtitle(group)).font(.caption).lineLimit(1).opacity(0.8)
                }
                .foregroundColor(.white)
                .padding(12)
            }
            .overlay(alignment: .topTrailing) {
                if catalog.selecting {
                    SelectDot(state: catalog.coverage(group)).padding(10).shadow(radius: 2)
                }
            }
            .cornerRadius(12)
    }

    var body: some View {
        Group {
            if catalog.selecting {
                Button { catalog.toggleGroup(group) } label: { label }
            } else {
                NavigationLink(value: ref) { label }
            }
        }
        .buttonStyle(.plain)
        .modifier(CollectionContextMenu(group: group, ref: ref, catalog: catalog))
    }
}

private struct FinishMusicSelection: View {
    @ObservedObject var catalog: MediaCatalog
    var body: some View {
        Button { catalog.setSelecting(false) } label: {
            Label("Done selecting", systemImage: "checkmark.circle.fill").labelStyle(.iconOnly)
        }
    }
}

struct GroupDetail: View {
    let group: MediaGroup
    @ObservedObject var catalog: MediaCatalog
    let isAlbum: Bool
    var isPlaylist = false
    @EnvironmentObject private var pictures: PlaylistPictures
    @State private var pickingPicture = false
    @State private var selectedPicture: PhotosPickerItem?
    @State private var pictureError = false
    @State private var scanningAlbum = false
    @State private var deletingAlbum = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var player: NowPlaying
    @EnvironmentObject var lib: Library

    var body: some View {
        List {
            VStack(spacing: 12) {
                if isAlbum || isPlaylist {
                    VStack(spacing: 10) {
                        CollectionCover(group: group, album: isAlbum, playlist: isPlaylist, fitEntireCover: true)
                            .frame(maxWidth: 320).padding(.horizontal, 24)
                        groupHeading
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                } else {
                    HStack(spacing: 14) {
                        ArtView(item: group.art, size: 88, icon: groupIcon(group))
                        groupHeading
                        Spacer()
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { albumActions }
                    VStack(spacing: 10) { albumActions }
                }
            }
            .listRowSeparator(.hidden)

            let multipleDiscs = isAlbum && group.tracks.contains { $0.order / 10000 > 1 }
            ForEach(group.tracks.indices, id: \.self) { i in
                let disc = max(1, group.tracks[i].order / 10000)
                if multipleDiscs && (i == 0 || max(1, group.tracks[i - 1].order / 10000) != disc) {
                    Label("Disc \(disc)", systemImage: "opticaldisc")
                        .font(.caption.weight(.semibold)).foregroundColor(.secondary)
                        .listRowSeparator(.hidden)
                }
                SongRow(index: i, context: group.tracks, catalog: catalog, showAlbum: false, numbered: isAlbum,
                        compilation: isAlbum && catalog.local.isCompilation(group) ? group : nil)
            }
            if isPlaylist { PlaylistAddButton(group: group, catalog: catalog) }
            else if isAlbum && catalog.local.isCompilation(group) { CatalogAddButton(source: .albums, catalog: catalog, expanded: true, album: group) }
            if isAlbum { AlbumFooter(group: group) }
        }
        .listStyle(.plain)
        .navigationTitle(group.title)
        .sheet(isPresented: $scanningAlbum) { AlbumScanView(album: group, catalog: catalog) }
        .confirmationDialog("Delete \(group.title) from M3Player?", isPresented: $deletingAlbum, titleVisibility: .visible) {
            Button("Delete from Library", role: .destructive) {
                do {
                    try catalog.deleteFromLibrary(group)
                    dismiss()
                } catch { lib.announce(error.localizedDescription) }
            }
        } message: {
            Text("Removes the album and its songs from library browsing, including after a rescan. Source files, playlists and Slots are kept.")
        }
        .photosPicker(isPresented: $pickingPicture, selection: $selectedPicture, matching: .images)
        .task(id: selectedPicture) {
            guard let selectedPicture else { return }
            do {
                guard let data = try await selectedPicture.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadCorruptFile) }
                try await pictures.set(data, for: group.id)
            } catch {
                if !Task.isCancelled { pictureError = true }
            }
            if !Task.isCancelled { self.selectedPicture = nil }
        }
        .alert("Couldn't update playlist picture", isPresented: $pictureError) { Button("OK") {} }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if catalog.selecting {
                    Button(catalog.coverage(group) == 2 ? "Deselect All" : "Select All") { catalog.toggleGroup(group) }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if catalog.selecting { FinishMusicSelection(catalog: catalog) }
                else { moreMenu }
            }
        }
    }

    private var groupHeading: some View {
        VStack(alignment: isAlbum ? .center : .leading, spacing: 4) {
            Text(group.title).font(isAlbum ? .title2.bold() : .headline)
            if !group.subtitle.isEmpty {
                Text(group.subtitle).font(.subheadline).foregroundColor(.gray)
            }
        }
    }

    @ViewBuilder private var albumActions: some View {
        Button { player.start(group.tracks, at: 0) } label: {
            Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(appAccent)
        Button { player.start(group.tracks, at: 0, shuffle: true) } label: {
            Label("Shuffle", systemImage: "shuffle")
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(appAccent)
    }

    private var moreMenu: some View {
        Menu {
            if isAlbum {
                Button("Scan Album Metadata…") { scanningAlbum = true }
                Button("Delete from Library…", role: .destructive) { deletingAlbum = true }
                Toggle("Compilation Mode", isOn: Binding(get: { catalog.local.isCompilation(group) }, set: { enabled in
                    do { try catalog.edit { $0.setCompilation(enabled, album: group) } }
                    catch { lib.announce(error.localizedDescription) }
                }))
            }
            if isPlaylist {
                Button { pickingPicture = true } label: { Label("Change Playlist Picture", systemImage: "photo") }
                if pictures.hasPicture(group.id) {
                    Button("Use Default Picture") {
                        selectedPicture = nil
                        do { try pictures.reset(group.id) } catch { pictureError = true }
                    }
                }
                Divider()
            }
            Button("Select Tracks") { catalog.setSelecting(true) }
            Divider()
            QueueActions(tracks: group.tracks)
            Divider()
            Button {
                lib.addTracks(group.tracks)
                lib.announce("Added \(group.tracks.count) to \(lib.spaceName)")
            } label: {
                Label("Add all to Slots", systemImage: "plus.square")
            }
            Button {
                lib.addTracksAsGroup(group.title, group.tracks)
                lib.announce("Added group “\(group.title)”")
            } label: {
                Label("Add as a group", systemImage: "rectangle.stack.badge.plus")
            }
        } label: {
            Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }
    }
}

private struct AlbumFooter: View {
    let group: MediaGroup
    @State private var genre = ""

    var body: some View {
        let seconds = group.tracks.reduce(0.0) { sum, track in
            sum + (track.duration.isFinite && track.duration > 0 ? track.duration : 0)
        }
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds >= 60 ? [.hours, .minutes] : [.seconds]
        let duration = Duration.seconds(seconds).formatted(.units(allowed: units, width: .wide))
        VStack(alignment: .leading, spacing: 4) {
            Text("\(group.tracks.count) \(group.tracks.count == 1 ? "song" : "songs"), \(duration)")
            if let release = group.releaseDate { Text("Released \(release.formatted(date: .long, time: .omitted))") }
            if !genre.isEmpty { Text(genre) }
        }
        .font(.footnote).foregroundColor(.secondary)
        .padding(.vertical, 8).listRowSeparator(.hidden)
        .task(id: group.art?.id) {
            let track = group.art
            let value = await Task.detached { track?.item?.genre ?? "" }.value
            if !Task.isCancelled { genre = value }
        }
    }
}

struct SongRow: View {
    let index: Int
    let context: [MediaTrack]          // the list this row is in = the play queue
    private var track: MediaTrack { context[index] }
    @ObservedObject var catalog: MediaCatalog
    let showAlbum: Bool
    var numbered = false
    var compilation: MediaGroup? = nil
    @EnvironmentObject var player: NowPlaying
    @EnvironmentObject var lib: Library

    private var isCurrent: Bool { player.current?.id == track.id }
    @State private var info = false
    @State private var confirmingRemoval = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 12) {
                if catalog.selecting { SelectDot(state: catalog.isPicked(track.id) ? 2 : 0) }
                if numbered {
                    Text("\(track.order % 10000 > 0 ? track.order % 10000 : index + 1)").font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary).frame(minWidth: 30, alignment: .trailing)
                }
                if track.kind == .video { ArtView(item: track, size: 44, icon: "film") }
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).lineLimit(1).foregroundColor(isCurrent ? pickAccent : .white)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundColor(.gray).lineLimit(1)
                    }
                }
                Spacer()
                Text(timeString(track.duration)).font(.caption.monospacedDigit()).foregroundColor(.gray)
            }
            .contentShape(Rectangle())
            .onTapGesture { tap() }      // browse: play it. select mode: tick it.

            if !catalog.selecting {
                Menu {
                    songActions
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
            }
        }
        .contextMenu { songActions }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if track.kind == .audio && !catalog.selecting {
                Button { player.enqueue([track], next: true) } label: { Label("Play Next", systemImage: "text.insert") }.tint(.yellow)
                Button { player.enqueue([track], next: false) } label: { Label("Play Last", systemImage: "text.append") }.tint(.purple)
            }
        }
        .confirmationDialog("Remove this song from the compilation?", isPresented: $confirmingRemoval) {
            Button("Remove from Compilation", role: .destructive) {
                if let compilation, let album = catalog.group(.init(source: .albums, id: compilation.id)) {
                    do {
                        try catalog.edit { $0.remove(track.id, from: album) }
                        catalog.notifyRemovedTracks([track.id])
                    }
                    catch { lib.announce(error.localizedDescription) }
                }
            }
        } message: { Text("Later tracks will be renumbered. The file and its playlist entries are kept.") }
        .sheet(isPresented: $info) { MediaInfoView(track: track, catalog: catalog) }
    }

    @ViewBuilder private var songActions: some View {
        Button { play() } label: { Label("Play", systemImage: "play.fill") }
        Button("Info / Metadata") { info = true }
        if track.kind == .audio { SongNavigationActions(track: track) }
        QueueActions(tracks: [track])
        Button {
            catalog.setSelecting(true)
            catalog.toggle(track)
        } label: { Label(catalog.isPicked(track.id) ? "Deselect Song" : "Select Song", systemImage: "checkmark.circle") }
        Button {
            lib.addTracks([track])
            lib.announce("Added to \(lib.spaceName)")
        } label: { Label("Add to Slots", systemImage: "plus.square") }
        if compilation != nil {
            Button("Remove from Compilation", role: .destructive) { confirmingRemoval = true }
        }
    }

    private func tap() {
        if catalog.selecting { catalog.toggle(track) } else { play() }
    }

    private func play() {
        player.start(context, at: index)
    }

    private var subtitle: String {
        if !showAlbum { return track.artist }
        return [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func timeString(_ s: TimeInterval) -> String {
        guard s.isFinite, s > 0 else { return "" }
        let t = Int(s)
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }
}

struct QueueActions: View {
    let tracks: [MediaTrack]
    @EnvironmentObject var player: NowPlaying
    @EnvironmentObject var lib: Library

    var body: some View {
        Button { add(next: true) } label: { Label("Play Next", systemImage: "text.insert") }
        Button { add(next: false) } label: { Label("Play Last", systemImage: "text.append") }
    }

    private func add(next: Bool) {
        let starting = player.current == nil
        player.enqueue(tracks, next: next)
        lib.announce(starting ? "Playback started" : (next ? "Playing next" : "Added to end of queue"))
    }
}

struct PermissionDenied: View {
    let what: String
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.slash").font(.system(size: 40))
            Text("M3Player can't see \(what)").font(.headline)
            Text("Turn it on for M3Player in Settings.").font(.callout).multilineTextAlignment(.center)
            Button("Open Settings") {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
            .buttonStyle(.bordered)
        }
        .foregroundColor(.gray)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SelectDot: View {
    let state: Int      // 0 none, 1 some, 2 all
    var body: some View {
        Image(systemName: state == 2 ? "checkmark.circle.fill" : (state == 1 ? "minus.circle.fill" : "circle"))
            .font(.title3)
            .foregroundColor(state == 0 ? .gray : pickAccent)
    }
}

// MARK: - Artwork (loaded when a row scrolls into view, cached)

enum ArtCache {
    static let shared = NSCache<NSString, UIImage>()
    static func playbackCover(_ track: MediaTrack) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let side: CGFloat = 960
        let overrides = MediaInfoView.cover(track.id)
        if FileManager.default.fileExists(atPath: overrides.path),
           let source = CGImageSourceCreateWithURL(overrides as CFURL, nil),
           let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: side
           ] as CFDictionary) {
            return UIImage(cgImage: thumbnail)
        }
        // A compilation's individual songs can have different embedded pictures.
        if let embedded = await embeddedCover(track, side: side) { return embedded }
        guard !Task.isCancelled else { return nil }
        return await load(track, side: side, retry: false)
    }

    private static let directory: URL = {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("AlbumCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static func saved(_ key: String) async -> UIImage? {
        let url = directory.appendingPathComponent(key)
        guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              Date().timeIntervalSince(date) < 7 * 86400 else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    static func save(_ image: UIImage, key: String) async {
        try? image.jpegData(compressionQuality: 0.9)?.write(to: directory.appendingPathComponent(key), options: .atomic)
    }

    static func embeddedCover(_ track: MediaTrack, side: CGFloat) async -> UIImage? {
        let asset = AVURLAsset(url: track.url)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: side,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        func decode(_ metadata: [AVMetadataItem]) async -> UIImage? {
            for tag in metadata where tag.commonKey == .commonKeyArtwork || tag.identifier == .iTunesMetadataCoverArt || tag.identifier == .id3MetadataAttachedPicture {
                if Task.isCancelled { return nil }
                if let data = try? await tag.load(.dataValue),
                   let source = CGImageSourceCreateWithData(data as CFData, nil),
                   let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    return UIImage(cgImage: image)
                }
            }
            return nil
        }
        if let common = try? await asset.load(.commonMetadata), let image = await decode(common) { return image }
        if let metadata = try? await asset.load(.metadata), let image = await decode(metadata) { return image }
        guard track.kind == .video, !Task.isCancelled else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: side, height: side)
        let time = CMTime(seconds: min(1, track.duration / 2), preferredTimescale: 600)
        guard let frame = try? await generator.image(at: time) else { return nil }
        return UIImage(cgImage: frame.image)
    }

    static func load(_ track: MediaTrack, side: CGFloat, retry: Bool) async -> UIImage? {
        let size = CGSize(width: side, height: side)
        func image(_ item: MPMediaItem?) -> UIImage? {
            guard let art = item?.artwork else { return nil }
            let native = art.bounds.size
            guard native.width > 0, native.height > 0 else { return art.image(at: size) }
            let scale = min(1, side / max(native.width, native.height))
            if let requested = art.image(at: CGSize(width: native.width * scale, height: native.height * scale)) { return requested }
            return art.image(at: native)?.preparingThumbnail(of: size)
        }
        if !retry, let cover = image(track.item) { return cover }
        // Items returned by the initial album scan can predate iOS populating their artwork.
        guard let fresh = track.freshItem() else { return nil }
        if let cover = image(fresh) { return cover }
        guard fresh.albumPersistentID != 0, !Task.isCancelled else { return nil }
        let filter = MPMediaPropertyPredicate(value: NSNumber(value: fresh.albumPersistentID),
                                              forProperty: MPMediaItemPropertyAlbumPersistentID)
        for sibling in MPMediaQuery(filterPredicates: [filter]).items ?? [] {
            if Task.isCancelled { return nil }
            if sibling.persistentID != track.id, let cover = image(sibling) { return cover }
        }
        return nil
    }
}

/// Fixed square when `size` is given; otherwise fills the width it's offered at the given aspect (width / height).
private struct CollectionCover: View {
    let group: MediaGroup
    let album: Bool
    var playlist = false
    var size: CGFloat?
    var aspect: CGFloat = 1
    var fitEntireCover = false
    @EnvironmentObject private var pictures: PlaylistPictures
    @State private var picture: UIImage?

    var body: some View {
        Group {
            if playlist, let picture {
                Color(white: 0.15).aspectRatio(aspect, contentMode: .fit)
                    .frame(width: size, height: size)
                    .overlay { Image(uiImage: picture).resizable().aspectRatio(contentMode: fitEntireCover ? .fit : .fill) }
                    .clipped().cornerRadius(6)
            } else {
                ArtView(item: album ? group.tracks.first : group.art, size: size, aspect: aspect,
                        icon: groupIcon(group), fitEntireCover: fitEntireCover, preferFileArtwork: album)
            }
        }
        .task(id: playlist ? "\(group.id):\(pictures.revisions[group.id, default: 0])" : nil) {
            guard playlist else { return }
            let loaded = await pictures.picture(group.id)
            if !Task.isCancelled { picture = loaded }
        }
    }
}

struct ArtView: View {
    let item: MediaTrack?
    var size: CGFloat? = nil
    var aspect: CGFloat = 1
    var icon: String = "music.note"
    var fitEntireCover = false
    var preferFileArtwork = false
    @State private var img: UIImage?
    @State private var retryVersion = 0
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let s = size {
                Color(white: 0.15).frame(width: s, height: s)
            } else {
                Color(white: 0.15).aspectRatio(aspect, contentMode: .fit)
            }
        }
        .overlay {
            if let img {
                Image(uiImage: img).resizable().aspectRatio(contentMode: fitEntireCover ? .fit : .fill)
            } else {
                Image(systemName: icon).foregroundColor(.gray)
            }
        }
        .clipped()
        .cornerRadius(6)
        .onReceive(NotificationCenter.default.publisher(for: .mediaCoverChanged)) { note in
            if let id = note.object as? UInt64, id == item?.id { retryVersion += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .MPMediaLibraryDidChange)) { _ in
            if img == nil { retryVersion += 1 }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active && img == nil { retryVersion += 1 }
        }
        .task(id: ArtworkRequest(id: item?.id, liveItem: item?.liveItem.map(ObjectIdentifier.init), revision: retryVersion)) { await load() }
    }

    private struct ArtworkRequest: Equatable {
        let id: UInt64?
        let liveItem: ObjectIdentifier?
        let revision: Int
    }

    @MainActor private func load() async {
        guard let item else { img = nil; return }
        if let custom = UIImage(contentsOfFile: MediaInfoView.cover(item.id).path) { img = custom; return }
        let side = (size ?? 300) * 3
        let prefix = preferFileArtwork ? "first-track-" : ""
        let name = "\(prefix)\(item.id)-\(Int(side))\(fitEntireCover ? "-fit" : "").jpg"
        let key = name as NSString
        if let hit = ArtCache.shared.object(forKey: key) { img = hit; return }
        img = nil
        if let saved = await ArtCache.saved(name), !Task.isCancelled {
            ArtCache.shared.setObject(saved, forKey: key)
            img = saved
            return
        }
        for delay in [0, 400, 1500, 5000, 15000] {
            if delay > 0 {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            // MediaPlayer may return the library-wide album image even for track one.
            if preferFileArtwork && (delay == 0 || delay == 1500),
               let embedded = await ArtCache.embeddedCover(item, side: side), !Task.isCancelled {
                img = embedded
                ArtCache.shared.setObject(embedded, forKey: key)
                await ArtCache.save(embedded, key: name)
                return
            }
            if img != nil { continue }
            var image = await ArtCache.load(item, side: side, retry: delay > 0)
            if image == nil, !preferFileArtwork, delay == 0, !Task.isCancelled {
                image = await ArtCache.embeddedCover(item, side: side)
            }
            if let image {
                guard !Task.isCancelled else { return }
                img = image
                // Never cache a library fallback as the first track's embedded picture.
                if preferFileArtwork { continue }
                ArtCache.shared.setObject(image, forKey: key)
                await ArtCache.save(image, key: name)
                return
            }
        }
    }
}
