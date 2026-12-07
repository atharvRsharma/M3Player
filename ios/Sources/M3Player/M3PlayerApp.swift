import SwiftUI
import AVFoundation

@main
struct M3PlayerApp: App {
    init() {
        // .playback keeps sound on with the silent switch on, like a normal player
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
