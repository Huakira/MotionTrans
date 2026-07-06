import Foundation

struct MotionTransRunner {
    static func main() {
        // stdout 连管道时默认块缓冲，会让 [progress] 等进度行憋到结束才刷出（进度条看着像假的）。
        // 改成行缓冲，每输出一行立即刷新，GUI 才能实时读到进度。
        setvbuf(stdout, nil, _IOLBF, 0)
        do {
            switch try CLI.parse(CommandLine.arguments) {
            case .help:
                print(CLI.help)
            case .verify(let config):
                try runVerify(config)
            case .convert(let config):
                try runConvert(config)
            }
        } catch {
            fputs("error: \(error)\n", stderr)
            Foundation.exit(1)
        }
    }

    private static func runConvert(_ config: Config) throws {
        let logger = Logger(verbose: config.verbose)
        let fm = FileManager.default
        for input in config.inputs where !fm.fileExists(atPath: input.path) {
            throw AppError.message("input does not exist: \(input.path)")
        }

        let activeOutput: URL
        let temporaryOutput: URL?
        if config.exportPair {
            try fm.createDirectory(at: config.output, withIntermediateDirectories: true)
            for input in config.inputs where config.output.standardizedFileURL.path == input.standardizedFileURL.path {
                throw AppError.message("output directory must not be the input path")
            }
            activeOutput = config.output
            temporaryOutput = nil
        } else {
            let tempRoot = fm.temporaryDirectory.appendingPathComponent("motiontrans-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            activeOutput = tempRoot
            temporaryOutput = tempRoot
        }
        defer {
            if let temporaryOutput {
                try? fm.removeItem(at: temporaryOutput)
            }
        }

        var inputs: [URL] = []
        var seenPaths = Set<String>()
        for root in config.inputs {
            for file in try collectMediaFiles(root, recursive: config.recursive) where seenPaths.insert(file.standardizedFileURL.path).inserted {
                inputs.append(file)
            }
        }
        if inputs.isEmpty { throw AppError.message("no files found") }

        var config = config
        if config.importToPhotos, config.albumAutoIndex, let base = config.albumTitle {
            config.albumTitle = try PhotosImporter.nextIndexedAlbumName(base: base)
        }
        if config.importToPhotos, let album = config.albumTitle {
            logger.info("[album] \(album)")
            logger.info("导入相册：\(album)")
        }

        var liveCount = 0
        var stillCount = 0
        var videoCount = 0
        var hdrCount = 0
        var failedItems: [(String, String)] = []
        var skippedItems: [(String, String)] = []

        logger.info("[total] \(inputs.count)")
        var processed = 0
        for input in inputs {
            let name = input.lastPathComponent
            switch mediaKind(input) {
            case .image:
                do {
                    let result = try convertOne(input: input, output: activeOutput, config: config, logger: logger)
                    if result.isUltraHDR { hdrCount += 1 }
                    liveCount += 1
                } catch MotionPhotoParseError.notMotionPhoto {
                    // 不是动态照片，按静态照片导入。这不是回退，只是正常的静态路径。
                    do {
                        let importURL: URL
                        if config.exportPair {
                            importURL = try copyMedia(input, to: activeOutput, logger: logger, reason: "static image copied byte-for-byte")
                        } else {
                            importURL = input
                            logger.detail("using original \(name): static image imported directly")
                        }
                        let finalURL = try applyFileTimeFallbackIfEnabled(input: input, importURL: importURL, config: config, logger: logger)
                        if config.importToPhotos {
                            try PhotosImporter(albumTitle: config.albumTitle).importPhoto(imageURL: finalURL)
                            logger.info("imported \(name) as still photo")
                        }
                        stillCount += 1
                    } catch {
                        failedItems.append((name, "静态照片导入失败: \(error)"))
                        logger.warn("\(name): \(error)")
                    }
                } catch {
                    // 判定为动态照片但处理失败：直接报错，绝不回退成静态。
                    failedItems.append((name, "动态照片处理失败: \(error)"))
                    logger.warn("\(name): \(error)")
                }
            case .video:
                do {
                    let importURL: URL
                    if config.exportPair {
                        importURL = try copyMedia(input, to: activeOutput, logger: logger, reason: "standalone video copied byte-for-byte")
                    } else {
                        importURL = input
                        logger.detail("using original \(name): standalone video imported directly")
                    }
                    if config.importToPhotos {
                        try PhotosImporter(albumTitle: config.albumTitle).importVideo(videoURL: importURL)
                        logger.info("imported \(name) as video")
                    }
                    videoCount += 1
                } catch {
                    failedItems.append((name, "视频导入失败: \(error)"))
                    logger.warn("\(name): \(error)")
                }
            case .skip(let reason):
                skippedItems.append((name, reason))
                logger.detail("skipped \(name): \(reason)")
            }
            processed += 1
            logger.info("[progress] \(processed)/\(inputs.count) \(name)")
        }

        let total = inputs.count
        let failed = failedItems.count
        let skipped = skippedItems.count
        let success = liveCount + stillCount + videoCount

        logger.info("")
        logger.info("==== 导入结果 ====")
        logger.info("[stats] total=\(total) live=\(liveCount) still=\(stillCount) video=\(videoCount) failed=\(failed) skipped=\(skipped) hdr=\(hdrCount)")
        logger.info("总文件 \(total)：成功 \(success)（实况 \(liveCount)，静态 \(stillCount)，视频 \(videoCount)），失败 \(failed)，跳过 \(skipped)")
        if hdrCount > 0 {
            logger.info("提示：\(hdrCount) 个实况检测到 UltraHDR/gain map，已保留原始 HDR 字节")
        }
        for (name, reason) in failedItems {
            logger.info("[failed] \(name)\t\(reason)")
        }
        for (name, reason) in skippedItems {
            logger.info("[skipped] \(name)\t\(reason)")
        }
        if !failedItems.isEmpty {
            logger.info("失败文件 (\(failed))：")
            for (name, reason) in failedItems {
                logger.info("  - \(name): \(reason)")
            }
        }
        if !skippedItems.isEmpty {
            logger.info("跳过文件 (\(skipped))：")
            for (name, reason) in skippedItems {
                logger.info("  - \(name): \(reason)")
            }
        }
        if failed == 0 && skipped == 0 {
            logger.info("结论：✅ 全部成功（\(success)/\(total)）")
        } else if failed == 0 {
            logger.info("结论：✅ 成功导入 \(success)，另有 \(skipped) 个非媒体文件被跳过（见上），请确认是否遗漏")
        } else {
            logger.info("结论：⚠️ 未完全成功 —— 失败 \(failed)，跳过 \(skipped)，请核对上面列出的文件")
        }
        if config.exportPair {
            logger.detail("output \(config.output.path)")
        }
        if failed > 0 { Foundation.exit(1) }
    }

    @discardableResult
    private static func convertOne(input: URL, output: URL, config: Config, logger: Logger) throws -> ConvertResult {
        let parser = MotionPhotoParser()
        let parts = try parser.parse(input)
        guard let ffmpeg = Shell.which("ffmpeg") else {
            throw AppError.message("ffmpeg is required when a Motion Photo needs MP4 to MOV stream-copy remux")
        }
        let stem = input.deletingPathExtension().lastPathComponent
        let assetIdentifier = UUID().uuidString.uppercased()
        let work = output.appendingPathComponent(".work-\(stem)-\(assetIdentifier)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        if parts.isUltraHDR {
            logger.warn("\(input.lastPathComponent): UltraHDR/gain map detected; preserving original still bytes and not converting HDR to Apple HDR")
        }
        logger.detail("\(input.lastPathComponent): video offset \(parts.videoOffset), length \(parts.videoLength), parser \(parts.source)")

        let xmpRewriter = try AndroidXMPRewriter().removeMotionPhotoClaims(from: parts.stillData)
        if xmpRewriter.changed {
            logger.detail("\(input.lastPathComponent): removed Android MotionPhoto XMP from output still while preserving HDR/gain-map metadata")
        }

        var stillWithTime = xmpRewriter.data
        if config.fileTimeFallback {
            let mtime = try fileModificationDate(of: input)
            let timeResult = try ImageEXIFDateTimeWriter().ensureEXIFDateTime(stillWithTime, fileExtension: input.pathExtension, fallbackDate: mtime)
            if timeResult.wrote {
                logger.detail("\(input.lastPathComponent): EXIF time metadata missing, backfilled from file mtime \(mtime)")
            }
            stillWithTime = timeResult.data
        }
        let tagged = try JPEGAppleMetadata().addContentIdentifier(assetIdentifier, to: stillWithTime)
        guard tagged.scanPreserved else { throw AppError.message("JPEG scan hash changed") }

        let imageURL = output.appendingPathComponent(stem).appendingPathExtension(input.pathExtension.isEmpty ? "jpg" : input.pathExtension.lowercased())
        let rawMP4 = work.appendingPathComponent(stem).appendingPathExtension("mp4")
        let remuxedMOV = work.appendingPathComponent(stem + "-remux").appendingPathExtension("mov")
        let finalMOV = output.appendingPathComponent(stem).appendingPathExtension("mov")
        let importDirectMOV = work.appendingPathComponent(stem + "-import-direct").appendingPathExtension("mov")
        let importVideoOnlyMOV = work.appendingPathComponent(stem + "-import-video-only").appendingPathExtension("mov")
        let importColorFixedMP4 = work.appendingPathComponent(stem + "-import-color-fixed").appendingPathExtension("mp4")
        let importColorFixedMOV = work.appendingPathComponent(stem + "-import-color-fixed").appendingPathExtension("mov")

        try tagged.data.write(to: imageURL, options: .atomic)
        try parts.videoData.write(to: rawMP4, options: .atomic)

        let movieWriter = LivePhotoMovieWriter()
        try movieWriter.remuxMP4ToMOV(mp4URL: rawMP4, movURL: remuxedMOV, ffmpeg: ffmpeg)
        try movieWriter.addLivePhotoMetadata(sourceURL: remuxedMOV, destinationURL: finalMOV, assetIdentifier: assetIdentifier, stillTimeUs: parts.presentationTimeUs)

        let verification = try Verifier().verify(imageURL: imageURL, movieURL: finalMOV)
        guard verification.imageIdentifier == assetIdentifier else {
            throw AppError.message("still image Apple MakerNote identifier verification failed")
        }
        guard verification.movieIdentifier == assetIdentifier else {
            throw AppError.message("movie content.identifier verification failed")
        }
        guard verification.hasStillImageTime else {
            throw AppError.message("movie still-image-time timed metadata verification failed")
        }

        if config.importToPhotos {
            let importer = PhotosImporter(albumTitle: config.albumTitle)
            do {
                try importer.importLivePhoto(imageURL: imageURL, movieURL: finalMOV)
                logger.info("imported \(input.lastPathComponent) as Live Photo")
            } catch {
                logger.warn("\(input.lastPathComponent): stream-copy MOV was rejected by Photos; trying no-transcode MOV compatibility variants")
                if try importLosslessVariant(movieWriter: movieWriter, importer: importer, imageURL: imageURL, sourceURL: rawMP4, destinationURL: importDirectMOV, assetIdentifier: assetIdentifier, stillTimeUs: parts.presentationTimeUs, includeAudio: true, logger: logger, label: "\(input.lastPathComponent) direct MP4 passthrough") {
                    logger.info("imported \(input.lastPathComponent) as Live Photo using direct MP4 passthrough MOV")
                } else if try importLosslessVariant(movieWriter: movieWriter, importer: importer, imageURL: imageURL, sourceURL: rawMP4, destinationURL: importVideoOnlyMOV, assetIdentifier: assetIdentifier, stillTimeUs: parts.presentationTimeUs, includeAudio: false, logger: logger, label: "\(input.lastPathComponent) video-only passthrough") {
                    logger.info("imported \(input.lastPathComponent) as Live Photo using video-only passthrough MOV")
                } else if try importHEVCMetadataVariant(movieWriter: movieWriter, importer: importer, imageURL: imageURL, rawMP4: rawMP4, rewrittenMP4: importColorFixedMP4, destinationURL: importColorFixedMOV, ffmpeg: ffmpeg, assetIdentifier: assetIdentifier, stillTimeUs: parts.presentationTimeUs, logger: logger, label: "\(input.lastPathComponent) HEVC VUI compatibility rewrite") {
                    logger.info("imported \(input.lastPathComponent) as Live Photo using HEVC metadata-only compatibility rewrite")
                } else {
                    // 绝不有损重编码：所有无损直通变体都被 Photos 拒绝时，直接报错让用户核查该文件。
                    throw AppError.message("所有无损 Live Photo 变体都被 Photos 拒绝；按“必须无重编码”策略不做有损转码，请核查该文件")
                }
            }
        } else {
            logger.info("exported \(input.lastPathComponent) -> \(imageURL.lastPathComponent) + \(finalMOV.lastPathComponent); image scan data preserved, video stream-copy remuxed")
        }

        return ConvertResult(isUltraHDR: parts.isUltraHDR)
    }

    private static func importLosslessVariant(
        movieWriter: LivePhotoMovieWriter,
        importer: PhotosImporter,
        imageURL: URL,
        sourceURL: URL,
        destinationURL: URL,
        assetIdentifier: String,
        stillTimeUs: Int64?,
        includeAudio: Bool,
        logger: Logger,
        label: String
    ) throws -> Bool {
        try movieWriter.addLivePhotoMetadata(sourceURL: sourceURL, destinationURL: destinationURL, assetIdentifier: assetIdentifier, stillTimeUs: stillTimeUs, includeAudio: includeAudio)
        do {
            try importer.importLivePhoto(imageURL: imageURL, movieURL: destinationURL)
            return true
        } catch {
            logger.detail("\(label) rejected by Photos: \(error)")
            return false
        }
    }

    private static func importHEVCMetadataVariant(
        movieWriter: LivePhotoMovieWriter,
        importer: PhotosImporter,
        imageURL: URL,
        rawMP4: URL,
        rewrittenMP4: URL,
        destinationURL: URL,
        ffmpeg: String,
        assetIdentifier: String,
        stillTimeUs: Int64?,
        logger: Logger,
        label: String
    ) throws -> Bool {
        try movieWriter.rewriteHEVCCompatibilityMetadata(mp4URL: rawMP4, outputURL: rewrittenMP4, ffmpeg: ffmpeg)
        return try importLosslessVariant(movieWriter: movieWriter, importer: importer, imageURL: imageURL, sourceURL: rewrittenMP4, destinationURL: destinationURL, assetIdentifier: assetIdentifier, stillTimeUs: stillTimeUs, includeAudio: true, logger: logger, label: label)
    }

    private static func copyMedia(_ input: URL, to output: URL, logger: Logger, reason: String) throws -> URL {
        let destination = output.appendingPathComponent(input.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: input, to: destination)
        logger.detail("copied \(input.lastPathComponent): \(reason)")
        return destination
    }

    // 静态照片路径：当 fileTimeFallback 开启且图片缺任何常见 EXIF 时间字段时，按容器能力补齐时间。
    //   exportPair=true：importURL 已经是 output 目录里的副本，直接覆盖写回。
    //   exportPair=false：importURL 是用户原文件，写到 temp 目录再导入，不动原文件。
    // 原输入文件永远不被修改——下面的 input != importURL 断言是深层防御。
    private static func applyFileTimeFallbackIfEnabled(input: URL, importURL: URL, config: Config, logger: Logger) throws -> URL {
        guard config.fileTimeFallback else { return importURL }
        // 防御：exportPair 路径要覆盖 importURL，绝不能让 importURL 等于用户原文件。
        // 正常流程下 copyMedia 总是返回 output/<name>，不会等于 input，但加这层断言防止未来回归。
        if config.exportPair, input.standardizedFileURL.path == importURL.standardizedFileURL.path {
            throw AppError.message("internal error: refusing to write EXIF time back to original input file")
        }
        let data = try Data(contentsOf: importURL, options: [.mappedIfSafe])
        let mtime = try fileModificationDate(of: input)
        let result = try ImageEXIFDateTimeWriter().ensureEXIFDateTime(data, fileExtension: importURL.pathExtension, fallbackDate: mtime)
        guard result.wrote else { return importURL }
        logger.detail("\(input.lastPathComponent): EXIF time metadata missing, backfilled from file mtime \(mtime)")
        if config.exportPair {
            try result.data.write(to: importURL, options: .atomic)
            return importURL
        }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("motiontrans-time-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let out = tmp.appendingPathComponent(importURL.lastPathComponent)
        try result.data.write(to: out, options: .atomic)
        return out
    }

    private static func fileModificationDate(of url: URL) throws -> Date {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if let mtime = attrs[.modificationDate] as? Date { return mtime }
        throw AppError.message("无法读取文件修改时间: \(url.lastPathComponent)")
    }

    private static func runVerify(_ config: VerifyConfig) throws {
        let result = try Verifier().verify(imageURL: config.image, movieURL: config.movie)
        print("still MakerNote content identifier: \(result.imageIdentifier ?? "missing")")
        print("movie QuickTime content.identifier: \(result.movieIdentifier ?? "missing")")
        print("movie still-image-time track: \(result.hasStillImageTime ? "present" : "missing")")
        guard let image = result.imageIdentifier,
              let movie = result.movieIdentifier,
              image == movie,
              result.hasStillImageTime else {
            Foundation.exit(1)
        }
    }

    private struct ConvertResult {
        var isUltraHDR: Bool
    }

    private enum MediaKind {
        case image
        case video
        case skip(String)
    }

    // 黑名单：明确不是媒体的扩展名，直接跳过（不尝试导入）。
    private static let skipExtensions: Set<String> = [
        "txt", "md", "rtf", "csv", "tsv", "json", "xml", "yml", "yaml", "plist",
        "html", "htm", "log", "ini", "cfg", "conf",
        "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso",
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers",
        "db", "sqlite", "exe", "dmg", "pkg", "app", "apk", "ipa", "bin"
    ]

    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "3gp", "3gpp", "avi", "mkv", "webm",
        "flv", "wmv", "mpg", "mpeg", "m2ts", "mts", "ts"
    ]

    private static func mediaKind(_ url: URL) -> MediaKind {
        let ext = url.pathExtension.lowercased()
        if ext.isEmpty { return .skip("无扩展名，无法判断类型") }
        if skipExtensions.contains(ext) { return .skip("非媒体文件 (.\(ext))") }
        if videoExtensions.contains(ext) { return .video }
        return .image
    }

    private static func collectMediaFiles(_ input: URL, recursive: Bool) throws -> [URL] {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: input.path, isDirectory: &isDir)
        if !isDir.boolValue { return [input] }
        let keys: [URLResourceKey] = [.isRegularFileKey]
        let urls: [URL]
        if recursive {
            urls = FileManager.default.enumerator(at: input, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])?
                .compactMap { $0 as? URL } ?? []
        } else {
            urls = try FileManager.default.contentsOfDirectory(at: input, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        }
        return urls.filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.path < $1.path }
    }
}

MotionTransRunner.main()
