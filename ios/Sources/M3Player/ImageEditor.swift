import SwiftUI
import Photos
import CoreImage
import ImageIO

private struct PhotoAdjustments: Equatable, Codable {
    var turns = 0
    var mirror = false
    var width = 1.0
    var height = 1.0
    var horizontal = 0.5
    var vertical = 0.5
    var exposure = 0.0
    var contrast = 1.0
    var saturation = 1.0

    func apply(to original: CIImage) -> CIImage {
        var image = original.oriented([.up, .right, .down, .left][turns])
        if mirror { image = image.oriented(.upMirrored) }
        let bounds = image.extent
        let w = max(1, floor(bounds.width * width)), h = max(1, floor(bounds.height * height))
        let rect = CGRect(x: floor(bounds.minX + (bounds.width - w) * horizontal),
                          y: floor(bounds.minY + (bounds.height - h) * (1 - vertical)),
                          width: w, height: h)
        return image.cropped(to: rect).transformed(by: .init(translationX: -rect.minX, y: -rect.minY))
            .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure])
            .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: contrast, kCIInputSaturationKey: saturation])
    }
}

struct ImageEditor: View {
    enum Source { case photo(PHAsset), file(URL) }
    enum Saved { case photo(String), file(URL) }
    let source: Source
    let onSaved: (Saved) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var settings = PhotoAdjustments()
    @State private var input: PHContentEditingInput?
    @State private var original: CIImage?
    @State private var small: CIImage?
    @State private var preview: UIImage?
    @State private var saving = false
    @State private var error = ""
    @State private var cropping = true
    private nonisolated static let context = CIContext()

    var body: some View {
        NavigationStack {
            VStack {
                if let preview { Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: .infinity) }
                else if error.isEmpty { ProgressView().frame(maxHeight: .infinity) }
                Picker("Tools", selection: $cropping) {
                    Text("Crop & Rotate").tag(true); Text("Adjust").tag(false)
                }.pickerStyle(.segmented)
                ScrollView {
                    if cropping {
                        HStack {
                            Button("Rotate") { settings.turns = (settings.turns + 1) % 4 }
                            Spacer()
                            Button("Flip") { settings.mirror.toggle() }
                            Spacer()
                            Button("Square") {
                                guard let original else { return }
                                let size = original.extent.size
                                let ratio = settings.turns.isMultiple(of: 2) ? size.width / size.height : size.height / size.width
                                settings.width = min(1, 1 / ratio); settings.height = min(1, ratio)
                            }
                        }
                        slider("Crop width", $settings.width, 0.05...1)
                        slider("Crop height", $settings.height, 0.05...1)
                        if settings.width < 1 { slider("Left / right", $settings.horizontal, 0...1) }
                        if settings.height < 1 { slider("Top / bottom", $settings.vertical, 0...1) }
                    } else {
                        slider("Exposure", $settings.exposure, -2...2)
                        slider("Contrast", $settings.contrast, 0.5...2)
                        slider("Saturation", $settings.saturation, 0...2)
                    }
                    Button("Reset Adjustments") { settings = PhotoAdjustments() }.padding(4)
                    if !error.isEmpty { Text(error).font(.footnote) }
                    if saving { ProgressView("Saving full-resolution image…") }
                }.frame(maxHeight: 225)
            }.padding().disabled(saving)
            .navigationTitle("Edit Image").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(canUpdate ? "Save" : "Save Copy") { Task { await save() } }
                        .disabled(saving || original == nil || settings == PhotoAdjustments())
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task { await load() }
        .task(id: PreviewKey(ready: small != nil, settings: settings)) {
            guard let small else { return }
            let edit = settings
            let result = await Task.detached(priority: .userInitiated) {
                let image = edit.apply(to: small)
                return Self.context.createCGImage(image, from: image.extent)
            }.value
            if !Task.isCancelled, let result { preview = UIImage(cgImage: result) }
        }
    }
    private struct PreviewKey: Equatable { let ready: Bool; let settings: PhotoAdjustments }
    private var canUpdate: Bool {
        guard case .photo(let asset) = source else { return false }
        return input != nil && asset.canPerform(.content) && !asset.mediaSubtypes.contains(.photoLive)
            && asset.playbackStyle == .image
    }
    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(name).font(.caption).frame(width: 85, alignment: .leading)
            Slider(value: value, in: range).accessibilityLabel(name)
        }
    }
    private func load() async {
        let image: CIImage?
        switch source {
        case .file(let url): image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
        case .photo(let asset):
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = true
            options.canHandleAdjustmentData = { _ in false }
            let result: PHContentEditingInput? = await withCheckedContinuation { done in
                asset.requestContentEditingInput(with: options) { input, _ in done.resume(returning: input) }
            }
            input = result
            if let result, let url = result.fullSizeImageURL {
                image = CIImage(contentsOf: url)?.oriented(forExifOrientation: result.fullSizeImageOrientation)
            } else {
                // Finder-synced assets can be readable without supplying an
                // editing input. Use their current rendition to make a copy.
                input = nil
                let request = PHImageRequestOptions()
                request.version = .current
                request.deliveryMode = .highQualityFormat
                request.isNetworkAccessAllowed = true
                image = await withCheckedContinuation { done in
                    PHImageManager.default().requestImageDataAndOrientation(for: asset, options: request) { data, _, orientation, _ in
                        done.resume(returning: data.flatMap { CIImage(data: $0)?.oriented(orientation) })
                    }
                }
            }
        }
        guard let image, !image.extent.isEmpty else { error = "Couldn’t load the full-resolution photo."; return }
        original = image
        let thumbnail = await Task.detached {
            let factor = min(1, 1000 / max(image.extent.width, image.extent.height))
            let scaled = image.transformed(by: .init(scaleX: factor, y: factor))
            return Self.context.createCGImage(scaled, from: scaled.extent)
        }.value
        if let thumbnail { small = CIImage(cgImage: thumbnail) }
        else { error = "Couldn’t render this image." }
    }
    @MainActor private func save() async {
        guard !saving, let original else { return }
        saving = true
        defer { saving = false }
        let output = canUpdate ? input.map { PHContentEditingOutput(contentEditingInput: $0) } : nil
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let url = output?.renderedContentURL ?? temporary
        let edit = settings
        do {
            try await Task.detached(priority: .userInitiated) {
                let image = edit.apply(to: original)
                try Self.context.writeJPEGRepresentation(of: image, to: url, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
            }.value
            switch source {
            case .file:
                let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Edited Images")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let copy = dir.appendingPathComponent(temporary.lastPathComponent)
                try FileManager.default.moveItem(at: temporary, to: copy)
                onSaved(.file(copy))
            case .photo(let asset):
                if let output {
                    output.adjustmentData = PHAdjustmentData(formatIdentifier: "com.atharvrsharma.m3player.photo",
                        formatVersion: "1", data: try JSONEncoder().encode(edit))
                    try await PHPhotoLibrary.shared().performChanges {
                        PHAssetChangeRequest(for: asset).contentEditingOutput = output
                    }
                    onSaved(.photo(asset.localIdentifier))
                } else {
                    var identifier: String?
                    try await PHPhotoLibrary.shared().performChanges {
                        let creation = PHAssetCreationRequest.forAsset()
                        creation.addResource(with: .photo, fileURL: url, options: nil)
                        creation.creationDate = asset.creationDate
                        creation.location = asset.location
                        identifier = creation.placeholderForCreatedAsset?.localIdentifier
                    }
                    if let identifier { onSaved(.photo(identifier)) }
                }
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
