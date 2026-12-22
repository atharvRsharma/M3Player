import AVFoundation
import AudioToolbox

/// Describe the encoded track. The hardware output format can differ from the source.
func audioSourceQuality(_ asset: AVAsset) async -> String {
    let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
    for track in tracks {
        let formats = (try? await track.load(.formatDescriptions)) ?? []
        for format in formats {
            if let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                return describe(stream)
            }
        }
        // Some synced assets only publish the encoded format on their first actual sample.
        if let reader = try? AVAssetReader(asset: asset) {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            if reader.canAdd(output) {
                reader.add(output)
                defer { reader.cancelReading() }
                if reader.startReading(), let sample = output.copyNextSampleBuffer(),
                   let format = CMSampleBufferGetFormatDescription(sample),
                   let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                    return describe(stream)
                }
            }
        }
    }
    var details: [String] = []
    if let url = (asset as? AVURLAsset)?.url, !url.pathExtension.isEmpty {
        details.append("\(url.pathExtension.uppercased()) file")
    }
    if let track = tracks.first, let rate = try? await track.load(.estimatedDataRate), rate.isFinite, rate > 0 {
        details.append("≈ \(Int(rate / 1000)) kbps")
    }
    return details.isEmpty ? "iOS didn’t report the encoded format for this track." : details.joined(separator: " · ")
}

private func describe(_ stream: AudioStreamBasicDescription) -> String {
    let codec: String
    let lossless: Bool
    switch stream.mFormatID {
    case kAudioFormatAppleLossless: codec = "ALAC"; lossless = true
    case kAudioFormatFLAC: codec = "FLAC"; lossless = true
    case kAudioFormatLinearPCM: codec = "PCM"; lossless = true
    case kAudioFormatMPEGLayer3: codec = "MP3"; lossless = false
    case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2:
        codec = "AAC"; lossless = false
    default:
        let bytes = withUnsafeBytes(of: stream.mFormatID.bigEndian) { Array($0) }
        codec = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "Encoded audio"
        lossless = false
    }

    var details = [codec]
    var depth = stream.mBitsPerChannel
    if depth == 0, stream.mFormatID == kAudioFormatAppleLossless {
        switch stream.mFormatFlags {
        case kAppleLosslessFormatFlag_16BitSourceData: depth = 16
        case kAppleLosslessFormatFlag_20BitSourceData: depth = 20
        case kAppleLosslessFormatFlag_24BitSourceData: depth = 24
        case kAppleLosslessFormatFlag_32BitSourceData: depth = 32
        default: break
        }
    }
    if lossless {
        details.insert(stream.mSampleRate > 48_000 ? "Hi-Res Lossless" : "Lossless", at: 0)
        if depth > 0 { details.append("\(depth)-bit") }
    }
    if stream.mSampleRate > 0 {
        details.append(String(format: "%g kHz", stream.mSampleRate / 1000))
    }
    return "Source: " + details.joined(separator: " · ")
}
