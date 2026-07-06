import Foundation

enum ConverterError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self { case .message(let m): return m }
    }
}

struct ConvertOutcome {
    enum Kind { case live, still, video }
    var kind: Kind
    var isUltraHDR: Bool
}

/// iOS 端的进程内转换器：只做无损直通，失败即报错，绝不有损重编码。
struct LivePhotoConverter {
    let album: String
    // 醒图等相机不写 EXIF 时间；仅当没有任何常见 EXIF 时间时，用文件修改时间回填。
    var fileTimeFallback: Bool = true

    func convert(_ input: URL) throws -> ConvertOutcome {
        if classify(input) == .video {
            try PhotosImporter(albumTitle: album).importVideo(videoURL: input)
            return ConvertOutcome(kind: .video, isUltraHDR: false)
        }
        return try convertImage(input)
    }

    private func convertImage(_ input: URL) throws -> ConvertOutcome {
        let parser = MotionPhotoParser()
        let parts: MotionPhotoParts
        do {
            parts = try parser.parse(input)
        } catch MotionPhotoParseError.notMotionPhoto {
            // 普通静态照片：直接导入（非回退，是正常静态路径）。
            // 若缺 EXIF 时间且开启回填，写一份带时间的副本到临时目录再导入，不动原文件。
            let importURL = try applyFileTimeFallbackIfNeeded(input: input)
            try PhotosImporter(albumTitle: album).importPhoto(imageURL: importURL)
            return ConvertOutcome(kind: .still, isUltraHDR: false)
        }
        // 判定为动态照片：无损封装成 Live Photo。
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("mp2lp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let assetIdentifier = UUID().uuidString.uppercased()
        let stem = input.deletingPathExtension().lastPathComponent
        let ext = input.pathExtension.isEmpty ? "jpg" : input.pathExtension.lowercased()
        let imageURL = work.appendingPathComponent(stem).appendingPathExtension(ext)
        let rawMP4 = work.appendingPathComponent(stem).appendingPathExtension("mp4")
        let finalMOV = work.appendingPathComponent(stem).appendingPathExtension("mov")
        let videoOnlyMOV = work.appendingPathComponent(stem + "-vo").appendingPathExtension("mov")

        let rewritten = try AndroidXMPRewriter().removeMotionPhotoClaims(from: parts.stillData)
        var stillWithTime = rewritten.data
        if fileTimeFallback {
            let mtime = try fileModificationDate(of: input)
            let timeResult = try ImageEXIFDateTimeWriter().ensureEXIFDateTime(stillWithTime, fileExtension: input.pathExtension, fallbackDate: mtime)
            stillWithTime = timeResult.data
        }
        let tagged = try JPEGAppleMetadata().addContentIdentifier(assetIdentifier, to: stillWithTime)
        guard tagged.scanPreserved else { throw ConverterError.message("JPEG scan 数据校验失败") }
        try tagged.data.write(to: imageURL, options: .atomic)
        try parts.videoData.write(to: rawMP4, options: .atomic)

        let writer = LivePhotoMovieWriter()
        // 直接把原始 MP4 用 AVFoundation 样本直通封装成带 Live Photo 元数据的 MOV（无重编码）。
        try writer.addLivePhotoMetadata(sourceURL: rawMP4, destinationURL: finalMOV,
                                        assetIdentifier: assetIdentifier, stillTimeUs: parts.presentationTimeUs)

        let verification = try Verifier().verify(imageURL: imageURL, movieURL: finalMOV)
        guard verification.imageIdentifier == assetIdentifier,
              verification.movieIdentifier == assetIdentifier,
              verification.hasStillImageTime else {
            throw ConverterError.message("Live Photo 元数据校验未通过")
        }

        let importer = PhotosImporter(albumTitle: album)
        do {
            try importer.importLivePhoto(imageURL: imageURL, movieURL: finalMOV)
        } catch {
            // 无损兜底：去掉音轨后再试一次（仍是样本直通、不重编码）。
            try writer.addLivePhotoMetadata(sourceURL: rawMP4, destinationURL: videoOnlyMOV,
                                            assetIdentifier: assetIdentifier, stillTimeUs: parts.presentationTimeUs,
                                            includeAudio: false)
            do {
                try importer.importLivePhoto(imageURL: imageURL, movieURL: videoOnlyMOV)
            } catch {
                // 绝不有损重编码：直接报错，让用户核查该文件。
                throw ConverterError.message("Photos 拒绝了无损 Live Photo（不做有损重编码）：\(error)")
            }
        }
        return ConvertOutcome(kind: .live, isUltraHDR: parts.isUltraHDR)
    }

    private func applyFileTimeFallbackIfNeeded(input: URL) throws -> URL {
        guard fileTimeFallback else { return input }
        let data = try Data(contentsOf: input, options: [.mappedIfSafe])
        let mtime = try fileModificationDate(of: input)
        let result = try ImageEXIFDateTimeWriter().ensureEXIFDateTime(data, fileExtension: input.pathExtension, fallbackDate: mtime)
        guard result.wrote else { return input }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mp2lp-time-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let out = tmp.appendingPathComponent(input.lastPathComponent)
        try result.data.write(to: out, options: .atomic)
        return out
    }

    private func fileModificationDate(of url: URL) throws -> Date {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if let mtime = attrs[.modificationDate] as? Date { return mtime }
        throw ConverterError.message("无法读取文件修改时间: \(url.lastPathComponent)")
    }
}
