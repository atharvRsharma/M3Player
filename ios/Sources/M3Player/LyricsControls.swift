import SwiftUI

struct LyricsControls: View {
    let track: MediaTrack
    @ObservedObject var store: LyricsStore
    @State private var reading = false
    @State private var searching = false

    var body: some View {
        let hit = store.selected[track.id]
        Button { reading = true } label: {
            Label("Lyrics", systemImage: "quote.bubble")
                .labelStyle(.iconOnly)
                .foregroundColor(hit == nil ? .gray : .white)
        }
        .task(id: track.id) { await store.loadEmbedded(track) }
        .sheet(isPresented: $reading) {
            NavigationStack {
                ScrollView {
                    if let hit {
                        VStack(alignment: .leading, spacing: 20) {
                            Text(hit.text)
                            if let link = hit.credit { Link("Lyrics from \(hit.source)", destination: link) }
                            else { Text(hit.source).foregroundColor(.secondary) }
                            if let name = hit.contributor, let link = hit.profile { Link(name, destination: link) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                    } else { Text("No lyrics available for this track.").foregroundColor(.secondary).padding() }
                }
                .navigationTitle("Lyrics")
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button { searching = true } label: { Label("Find lyrics online", systemImage: "magnifyingglass") }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { reading = false } }
                }
                .sheet(isPresented: $searching) { LyricSources(track: track, store: store) }
            }
        }
    }
}

final class LyricsStore: ObservableObject {
    @Published var selected: [UInt64: LyricText] = [:]

    @MainActor func loadEmbedded(_ track: MediaTrack) async {
        guard selected[track.id] == nil else { return }
        let text = await Task.detached { track.item?.lyrics?.trimmingCharacters(in: .whitespacesAndNewlines) }.value
        if !Task.isCancelled, selected[track.id] == nil, let text, !text.isEmpty {
            selected[track.id] = LyricText(text: text, source: "Embedded lyrics")
        }
    }
}

private struct LyricSources: View {
    let track: MediaTrack
    @ObservedObject var store: LyricsStore
    @Environment(\.dismiss) private var dismiss
    @State private var hits: [LyricProvider: LyricText] = [:]
    @State private var messages: [LyricProvider: String] = [:]
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            List(LyricProvider.allCases, id: \.self) { source in
                Button {
                    if let hit = hits[source] { store.selected[track.id] = hit; dismiss() }
                } label: {
                    HStack {
                        Text(source.rawValue)
                        Spacer()
                        if hits[source] != nil { Image(systemName: "checkmark.circle") }
                        else if let message = messages[source] { Text(message).font(.caption) }
                        else { ProgressView() }
                    }
                }
                .disabled(hits[source] == nil)
            }
            .navigationTitle("Find Lyrics")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Retry") { attempt += 1 } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task(id: attempt) { await search() }
    }

    @MainActor private func search() async {
        hits = [:]
        messages = [:]
        let lookup = LyricsLookup(track: track)
        let video = Task { try await lookup.matchedVideoID() }
        defer { video.cancel() }
        await withTaskCancellationHandler {
            await withTaskGroup(of: (LyricProvider?, LyricText?, String).self) { group in
                group.addTask {
                    try? await Task.sleep(for: .seconds(15))
                    return (nil, nil, "Timed out")
                }
                for source in LyricProvider.allCases {
                    group.addTask {
                        do {
                            let id = source == .youtube || source == .limusic ? try await video.value : nil
                            let hit = try await lookup.lookup(source, videoID: id)
                            return (source, hit, "Not found")
                        } catch let error as URLError where error.code == .resourceUnavailable {
                            return (source, nil, "Not found")
                        } catch let error as URLError where error.code == .timedOut {
                            return (source, nil, "Timed out")
                        } catch { return (source, nil, "Unavailable") }
                    }
                }
                for await (source, hit, message) in group {
                    guard !Task.isCancelled else { return }
                    guard let source else {
                        for pending in LyricProvider.allCases where messages[pending] == nil {
                            messages[pending] = "Timed out"
                        }
                        video.cancel()
                        group.cancelAll()
                        return
                    }
                    hits[source] = hit
                    messages[source] = message
                    if store.selected[track.id] == nil, let hit { store.selected[track.id] = hit }
                    if messages.count == LyricProvider.allCases.count { group.cancelAll(); return }
                }
            }
        } onCancel: { video.cancel() }
    }
}
