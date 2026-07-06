import AVFoundation
import Foundation

struct VerificationResult {
    var imageIdentifier: String?
    var movieIdentifier: String?
    var hasStillImageTime: Bool
}

struct Verifier {
    func verify(imageURL: URL, movieURL: URL) throws -> VerificationResult {
        let imageData = try Data(contentsOf: imageURL)
        let imageIdentifier = JPEGAppleMetadata().readContentIdentifier(from: imageData)

        let asset = AVURLAsset(url: movieURL)
        let movieIdentifier = asset.metadata(forFormat: .quickTimeMetadata).first { item in
            (item.key as? String) == "com.apple.quicktime.content.identifier"
        }?.stringValue

        var hasStill = (try movieHasStillImageTime(asset)) || movieHasStillImageTimeMarker(movieURL)
        #if os(macOS)
        if !hasStill { hasStill = movieHasStillImageTimeByExifTool(movieURL) }
        #endif
        return VerificationResult(imageIdentifier: imageIdentifier, movieIdentifier: movieIdentifier, hasStillImageTime: hasStill)
    }

    private func movieHasStillImageTime(_ asset: AVAsset) throws -> Bool {
        guard let metadataTrack = asset.tracks(withMediaType: .metadata).first else { return false }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: metadataTrack, outputSettings: nil)
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        defer { reader.cancelReading() }

        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0,
                  let group = AVTimedMetadataGroup(sampleBuffer: sample) else {
                continue
            }
            if group.items.contains(where: {
                ($0.key as? String) == "com.apple.quicktime.still-image-time" &&
                $0.keySpace == .quickTimeMetadata
            }) {
                return true
            }
        }
        return false
    }

    #if os(macOS)
    private func movieHasStillImageTimeByExifTool(_ url: URL) -> Bool {
        guard let exiftool = Shell.which("exiftool"),
              let output = try? Shell.run(exiftool, ["-ee", "-s", "-StillImageTime", url.path]) else {
            return false
        }
        return output.contains("StillImageTime")
    }
    #endif

    private func movieHasStillImageTimeMarker(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return data.range(of: Data("com.apple.quicktime.still-image-time".utf8)) != nil
    }
}
