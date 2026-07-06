import AVFoundation
import Foundation

final class LivePhotoMovieWriter {
    #if os(macOS)
    func remuxMP4ToMOV(mp4URL: URL, movURL: URL, ffmpeg: String) throws {
        _ = try Shell.run(ffmpeg, [
            "-y", "-v", "error",
            "-i", mp4URL.path,
            "-map", "0",
            "-c", "copy",
            movURL.path
        ])
    }

    func rewriteHEVCCompatibilityMetadata(mp4URL: URL, outputURL: URL, ffmpeg: String) throws {
        _ = try Shell.run(ffmpeg, [
            "-y", "-v", "error",
            "-i", mp4URL.path,
            "-map", "0",
            "-c", "copy",
            "-bsf:v", "hevc_metadata=video_full_range_flag=0:colour_primaries=12:transfer_characteristics=13:matrix_coefficients=1",
            outputURL.path
        ])
    }
    #endif


    func addLivePhotoMetadata(sourceURL: URL, destinationURL: URL, assetIdentifier: String, stillTimeUs: Int64?, includeAudio: Bool = true) throws {
        let asset = AVURLAsset(url: sourceURL)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw AppError.message("movie missing: \(sourceURL.path)")
        }
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }

        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .mov)
        writer.metadata = [contentIdentifierMetadata(assetIdentifier)]

        let reader = try AVAssetReader(asset: asset)
        var copyPairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []

        let orderedTracks = asset.tracks(withMediaType: .video) + (includeAudio ? asset.tracks(withMediaType: .audio) : [])
        for track in orderedTracks {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            guard reader.canAdd(output) else { continue }
            reader.add(output)

            let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil)
            input.expectsMediaDataInRealTime = false
            if track.mediaType == .video {
                input.transform = track.preferredTransform
            }
            guard writer.canAdd(input) else {
                throw AppError.message("cannot passthrough \(track.mediaType.rawValue) track")
            }
            writer.add(input)
            copyPairs.append((output, input))
        }

        guard !copyPairs.isEmpty else { throw AppError.message("movie has no audio/video tracks") }

        let stillAdaptor = stillImageTimeAdaptor()
        guard writer.canAdd(stillAdaptor.assetWriterInput) else {
            throw AppError.message("cannot add still-image-time metadata input")
        }
        writer.add(stillAdaptor.assetWriterInput)

        guard writer.startWriting() else { throw AppError.message(writer.error?.localizedDescription ?? "AVAssetWriter failed to start") }
        guard reader.startReading() else { throw AppError.message(reader.error?.localizedDescription ?? "AVAssetReader failed to start") }

        writer.startSession(atSourceTime: .zero)
        let stillTime = stillImageTime(for: asset, requestedUs: stillTimeUs)
        let metadataDuration = orderedTracks.first(where: { $0.mediaType == .video }).map {
            oneFrameDuration(for: $0, fallbackTimescale: max(stillTime.timescale, 600))
        } ?? CMTime(value: 1, timescale: max(stillTime.timescale, 600))
        stillAdaptor.append(AVTimedMetadataGroup(items: [stillImageTimeItem()], timeRange: CMTimeRange(start: stillTime, duration: metadataDuration)))
        stillAdaptor.assetWriterInput.markAsFinished()

        let group = DispatchGroup()
        for (output, input) in copyPairs {
            group.enter()
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "copy.\(input.mediaType.rawValue)")) {
                while input.isReadyForMoreMediaData {
                    if let sample = output.copyNextSampleBuffer() {
                        if !input.append(sample) {
                            reader.cancelReading()
                            break
                        }
                    } else {
                        input.markAsFinished()
                        group.leave()
                        break
                    }
                }
            }
        }

        group.wait()
        guard reader.status == .completed else {
            writer.cancelWriting()
            throw AppError.message(reader.error?.localizedDescription ?? "movie reader did not complete")
        }

        let sema = DispatchSemaphore(value: 0)
        writer.finishWriting { sema.signal() }
        sema.wait()
        guard writer.status == .completed else {
            throw AppError.message(writer.error?.localizedDescription ?? "movie writer did not complete")
        }
    }

    private func stillImageTime(for asset: AVAsset, requestedUs: Int64?) -> CMTime {
        let duration = asset.duration
        guard let requestedUs, requestedUs >= 0 else {
            return CMTimeMultiplyByFloat64(duration, multiplier: 0.5)
        }
        let requested = CMTime(value: requestedUs, timescale: 1_000_000)
        if requested < duration { return requested }
        return CMTimeMultiplyByFloat64(duration, multiplier: 0.5)
    }

    private func oneFrameDuration(for track: AVAssetTrack, fallbackTimescale: CMTimeScale) -> CMTime {
        if track.nominalFrameRate > 0 {
            return CMTime(value: 1, timescale: CMTimeScale(track.nominalFrameRate.rounded()))
        }
        return CMTime(value: 1, timescale: fallbackTimescale)
    }

    private func contentIdentifierMetadata(_ identifier: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = "com.apple.quicktime.content.identifier" as NSString
        item.value = identifier as NSString
        item.dataType = "com.apple.metadata.datatype.UTF-8"
        return item.copy() as! AVMetadataItem
    }

    private func stillImageTimeAdaptor() -> AVAssetWriterInputMetadataAdaptor {
        let spec: NSDictionary = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as NSString: "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as NSString: "com.apple.metadata.datatype.int8"
        ]
        var desc: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray,
            formatDescriptionOut: &desc
        )
        let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
        return AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
    }

    private func stillImageTimeItem() -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = "com.apple.quicktime.still-image-time" as NSString
        item.value = 0 as NSNumber
        item.dataType = "com.apple.metadata.datatype.int8"
        return item.copy() as! AVMetadataItem
    }
}
