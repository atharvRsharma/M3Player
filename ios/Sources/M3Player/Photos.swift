import SwiftUI
import Photos
import AVFoundation
import AVKit

private let photoAccent = Color(red: 0, green: 0.667, blue: 1)

struct PhotoAlbum: Identifiable {
    let id: String
    let title: String
    let count: Int
    let synced: Bool               // came from iTunes / Finder photo sync
    let collection: PHAssetCollection
    let key: PHAsset?
}

@MainActor
final class PhotosCatalog: ObservableObject {
    enum Phase { case idle, denied, ready }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var albums: [PhotoAlbum] = []
    @Published private(set) var picks: [String] = []          // tap order = slot order
    @Published private(set) var selecting = false
    private var pickSet: Set<String> = []

    func start() async {
        if phase == .ready { return }
        var st = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if st == .notDetermined { st = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        guard st == .authorized || st == .limited else { phase = .denied; return }
        albums = PhotosCatalog.fetchAlbums()
        phase = .ready
    }

    func album(_ id: String) -> PhotoAlbum? { albums.first { $0.id == id } }
    func refreshAlbums() { albums = Self.fetchAlbums() }

    private static func fetchAlbums() -> [PhotoAlbum] {
        var out: [PhotoAlbum] = []
        func collect(_ type: PHAssetCollectionType, _ sub: PHAssetCollectionSubtype, synced: Bool) {
            let r = PHAssetCollection.fetchAssetCollections(with: type, subtype: sub, options: nil)
            r.enumerateObjects { c, _, _ in
                let assets = PHAsset.fetchAssets(in: c, options: nil)
                if assets.count > 0 {
                    out.append(PhotoAlbum(
                        id: c.localIdentifier, title: c.localizedTitle ?? "Untitled",
                        count: assets.count, synced: synced, collection: c, key: assets.firstObject))
                }
            }
        }
        collect(.album, .albumSyncedAlbum, synced: true)
        collect(.album, .albumSyncedEvent, synced: true)
        collect(.smartAlbum, .smartAlbumUserLibrary, synced: false)
        collect(.album, .albumRegular, synced: false)
        return out
    }

    // MARK: selection mode

    func setSelecting(_ on: Bool) {
        selecting = on
        if !on { clearPicks() }
    }

    func isPicked(_ id: String) -> Bool { pickSet.contains(id) }

    func toggle(_ a: PHAsset) {
        let id = a.localIdentifier
        if pickSet.remove(id) != nil {
            picks.removeAll { $0 == id }
        } else {
            pickSet.insert(id)
            picks.append(id)
        }
    }

    func clearPicks() {
        pickSet = []
        picks = []
    }

    // MARK: adding

    /// Photos become image slots (exported to a temp file); videos play straight from the library.
    func addPicked(to lib: Library) async {
        let ids = picks
        var found: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in
            found[a.localIdentifier] = a
        }
        var out: [(URL, MediaKind)] = []
        for id in ids {
            guard let a = found[id] else { continue }
            if let e = await PhotosCatalog.export(a) { out.append(e) }
        }
        setSelecting(false)
        lib.addFiles(out)
    }

    nonisolated static func export(_ a: PHAsset) async -> (URL, MediaKind)? {
        if a.mediaType == .video {
            let o = PHVideoRequestOptions()
            o.isNetworkAccessAllowed = true
            o.deliveryMode = .highQualityFormat
            let url: URL? = await withCheckedContinuation { c in
                PHImageManager.default().requestAVAsset(forVideo: a, options: o) { asset, _, _ in
                    c.resume(returning: (asset as? AVURLAsset)?.url)
                }
            }
            guard let url else { return nil }
            return (url, MediaKind.video)
        }
        let o = PHImageRequestOptions()
        o.isNetworkAccessAllowed = true
        o.version = .current
        o.deliveryMode = .highQualityFormat
        let data: Data? = await withCheckedContinuation { c in
            PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { d, _, _, _ in
                c.resume(returning: d)
            }
        }
        guard let data else { return nil }
        let name = PHAssetResource.assetResources(for: a).first?.originalFilename ?? "photo.jpg"
        let ext = (name as NSString).pathExtension.lowercased()
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "." + (ext.isEmpty ? "jpg" : ext))
        do { try data.write(to: file) } catch { return nil }
        return (file, MediaKind.image)
    }
}

extension Library {
    /// New slots land in the space you're looking at (top level, or the open group).
    func addFiles(_ list: [(URL, MediaKind)]) {
        fullscreenID = nil
        for (u, k) in list { append(MediaItem(url: u, kind: k)) }
    }
}

// MARK: - Photos tab

struct PhotosTab: View {
    @ObservedObject var photos: PhotosCatalog

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Photos")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: String.self) { id in
                    if let a = photos.album(id) { AlbumGrid(album: a, photos: photos) }
                }
        }
        .task { await photos.start() }
    }

    @ViewBuilder private var content: some View {
        switch photos.phase {
        case .idle:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .denied:
            PermissionDenied(what: "your photos")
        case .ready:
            if photos.albums.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle").font(.system(size: 40))
                    Text("No photos here").font(.headline)
                    Text("Sync photo albums from iTunes / Finder (Photos → Sync) and they show up under Synced.")
                        .font(.callout).multilineTextAlignment(.center)
                }
                .foregroundColor(.gray)
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    let synced = photos.albums.filter { $0.synced }
                    let others = photos.albums.filter { !$0.synced }
                    if !synced.isEmpty {
                        Section("Synced from your computer") {
                            ForEach(synced) { a in albumRow(a) }
                        }
                    }
                    Section("On this iPhone") {
                        ForEach(others) { a in albumRow(a) }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func albumRow(_ a: PhotoAlbum) -> some View {
        NavigationLink(value: a.id) {
            HStack(spacing: 12) {
                if let k = a.key {
                    PhotoThumb(asset: k, side: 52)
                        .id(k.localIdentifier + "\(k.modificationDate?.timeIntervalSince1970 ?? 0)")
                } else {
                    Color(white: 0.15).frame(width: 52, height: 52).cornerRadius(4)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(a.title).lineLimit(1)
                    Text("\(a.count) item\(a.count == 1 ? "" : "s")").font(.caption).foregroundColor(.gray)
                }
            }
        }
    }
}

struct PhotoViewerRequest: Identifiable {
    let id = UUID()
    let assets: [PHAsset]
    let start: Int
}

struct AlbumGrid: View {
    let album: PhotoAlbum
    @ObservedObject var photos: PhotosCatalog
    @EnvironmentObject var lib: Library
    @State private var result: PHFetchResult<PHAsset>?
    @State private var viewer: PhotoViewerRequest?
    @AppStorage("photosNewestAtBottom") private var newestAtBottom = true

    var body: some View {
        GeometryReader { geo in
            let side = (geo.size.width - 4) / 3
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: 2), count: 3), spacing: 2) {
                        if let r = result {
                            ForEach(0..<r.count, id: \.self) { i in cell(r.object(at: i), i, side).id(i) }
                        }
                    }
                }
                .onAppear { if result == nil { loadPhotos(); position(proxy) } }
                .onChange(of: newestAtBottom) { _ in loadPhotos(); position(proxy) }
            }
        }
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Picker("Sort by photo date", selection: $newestAtBottom) {
                        Text("Newest at Bottom").tag(true)
                        Text("Newest at Top").tag(false)
                    }
                } label: { Label("Sort by photo date", systemImage: "arrow.up.arrow.down") }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(photos.selecting ? "Done" : "Select") { photos.setSelecting(!photos.selecting) }
            }
        }
        .fullScreenCover(item: $viewer) { req in
            PhotoViewer(assets: req.assets, start: req.start) {
                loadPhotos()
                photos.refreshAlbums()
            }.environmentObject(lib)
        }
    }

    private func loadPhotos() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: newestAtBottom)]
        result = PHAsset.fetchAssets(in: album.collection, options: options)
    }

    private func position(_ proxy: ScrollViewProxy) {
        guard let count = result?.count, count > 0 else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(newestAtBottom ? count - 1 : 0, anchor: newestAtBottom ? .bottom : .top)
        }
    }

    private func cell(_ a: PHAsset, _ i: Int, _ side: CGFloat) -> some View {
        Button {
            if photos.selecting { photos.toggle(a) } else { open(at: i) }   // browse: view it. select mode: tick it.
        } label: {
            ZStack(alignment: .bottomTrailing) {
                PhotoThumb(asset: a, side: side)
                    .id(a.localIdentifier + "\(a.modificationDate?.timeIntervalSince1970 ?? 0)")
                if a.mediaType == .video {
                    Text(durationText(a.duration))
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.black.opacity(0.6))
                        .foregroundColor(.white)
                        .cornerRadius(4)
                        .padding(4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
                if photos.selecting {
                    Image(systemName: photos.isPicked(a.localIdentifier) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundColor(photos.isPicked(a.localIdentifier) ? photoAccent : Color.white.opacity(0.8))
                        .shadow(radius: 2)
                        .padding(5)
                }
            }
            .frame(width: side, height: side)
        }
        .buttonStyle(.plain)
    }

    /// Hand the viewer a window of assets around the tapped one (a 50k-photo album can't all be pages).
    private func open(at i: Int) {
        guard let r = result else { return }
        let lo = max(0, i - 100)
        let hi = min(r.count, i + 100)
        let list = r.objects(at: IndexSet(integersIn: lo..<hi))
        viewer = PhotoViewerRequest(assets: list, start: i - lo)
    }

    private func durationText(_ s: TimeInterval) -> String {
        let t = Int(s)
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

struct PhotoThumb: View {
    let asset: PHAsset
    let side: CGFloat
    @State private var img: UIImage?
    @State private var req: PHImageRequestID?

    var body: some View {
        ZStack {
            Color(white: 0.15)
            if let img { Image(uiImage: img).resizable().scaledToFill() }
        }
        .frame(width: side, height: side)
        .clipped()
        .cornerRadius(side < 60 ? 4 : 0)
        .onAppear {
            guard img == nil else { return }
            let o = PHImageRequestOptions()
            o.deliveryMode = .opportunistic
            o.isNetworkAccessAllowed = true
            let px = CGSize(width: side * 3, height: side * 3)
            req = PHImageManager.default().requestImage(
                for: asset, targetSize: px, contentMode: .aspectFill, options: o
            ) { i, _ in
                if let i { img = i }
            }
        }
        .onDisappear {
            if let r = req { PHImageManager.default().cancelImageRequest(r) }
            req = nil
        }
    }
}

// MARK: - Full-screen viewer (swipe between photos, pinch to zoom, videos play)

struct PhotoViewer: View {
    @State private var assets: [PHAsset]
    let onEdit: () -> Void
    @State private var editing = false
    @State private var revision = 0
    @State private var index: Int
    @EnvironmentObject var lib: Library
    @Environment(\.dismiss) private var dismiss

    init(assets: [PHAsset], start: Int, onEdit: @escaping () -> Void) {
        _assets = State(initialValue: assets)
        self.onEdit = onEdit
        _index = State(initialValue: start)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $index) {
                ForEach(assets.indices, id: \.self) { i in
                    PhotoPage(asset: assets[i], close: { dismiss() })
                        .id("\(assets[i].localIdentifier):\(revision)").tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 28))
                            .foregroundColor(Color.white.opacity(0.85))
                    }
                    Spacer()
                    if assets[index].mediaType == .image {
                        Button { editing = true } label: { Label("Edit", systemImage: "slider.horizontal.3") }
                            .padding(8).background(.black.opacity(0.5), in: Capsule())
                    }
                    Button {
                        let a = assets[index]
                        Task {
                            if let e = await PhotosCatalog.export(a) {
                                lib.addFiles([e])
                                lib.announce("Added to \(lib.spaceName)")
                            }
                        }
                    } label: {
                        Label("Add to Slots", systemImage: "plus.square.on.square")
                            .font(.callout)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Color.black.opacity(0.5))
                            .clipShape(Capsule())
                            .foregroundColor(.white)
                    }
                }
                .padding()
                Spacer()
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $editing) {
            ImageEditor(source: .photo(assets[index])) { saved in
                if case .photo(let id) = saved, let updated = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject {
                    assets[index] = updated
                    revision += 1
                }
                onEdit()
            }
        }
    }
}

struct PhotoPage: View {
    let asset: PHAsset
    let close: () -> Void
    @GestureState private var downward: CGFloat = 0
    @State private var img: UIImage?
    @State private var avPlayer: AVPlayer?
    @State private var scale: CGFloat = 1

    var body: some View {
        ZStack {
            Color.black
            if asset.mediaType == .video {
                if let p = avPlayer { SystemVideoPlayer(player: p) } else { ProgressView() }
            } else if let img {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { scale = max(1, min($0, 5)) }
                            .onEnded { _ in if scale < 1.05 { withAnimation { scale = 1 } } }
                    )
                    .onTapGesture(count: 2) { withAnimation { scale = scale > 1 ? 1 : 2.5 } }
            } else {
                ProgressView()
            }
        }
        .offset(y: downward)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 16)
            .updating($downward) { drag, offset, _ in
                if asset.mediaType == .image, scale <= 1.01,
                   drag.translation.height > abs(drag.translation.width) * 1.5 {
                    offset = drag.translation.height
                }
            }.onEnded { drag in
                let y = drag.translation.height
                if asset.mediaType == .image, scale <= 1.01, y > abs(drag.translation.width) * 1.5,
                   y > 95 || (y > 35 && drag.predictedEndTranslation.height > 170) { close() }
            })
        .onAppear { load() }
        .onDisappear {
            if let avPlayer { SystemVideoPlayer.Coordinator.leavePhotoPage(avPlayer) }
            scale = 1
        }
    }

    private func load() {
        if asset.mediaType == .video {
            guard avPlayer == nil else { return }
            let o = PHVideoRequestOptions()
            o.isNetworkAccessAllowed = true
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: o) { item, _ in
                if let item { DispatchQueue.main.async { avPlayer = AVPlayer(playerItem: item) } }
            }
            return
        }
        guard img == nil else { return }
        let o = PHImageRequestOptions()
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = true
        PHImageManager.default().requestImage(
            for: asset, targetSize: CGSize(width: 1800, height: 1800), contentMode: .aspectFit, options: o
        ) { i, _ in
            if let i { img = i }
        }
    }
}
