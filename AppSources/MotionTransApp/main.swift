import AppKit
import AVFoundation
import ImageIO
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@main
struct MotionTransGUI: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 620, minHeight: 420)
        }
        .windowStyle(.titleBar)
    }
}

struct ImportSource: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let isDirectory: Bool
    let kind: MediaClass?   // 单文件的类型；文件夹为 nil
    var live: Int
    var still: Int
    var video: Int
    var skipped: Int

    var name: String { url.lastPathComponent }
    var mediaCount: Int { live + still + video }
}

struct ResultItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var reason: String
}

struct ImportSummary: Codable, Identifiable, Equatable {
    var id = UUID()
    var date: Date
    var album: String
    var live: Int
    var still: Int
    var video: Int
    var failed: Int
    var skipped: Int
    var hdr: Int
    var failedItems: [ResultItem]
    var skippedItems: [ResultItem]

    var success: Int { live + still + video }
    var total: Int { success + failed + skipped }
    var isFullSuccess: Bool { failed == 0 && skipped == 0 }

    var conclusion: String {
        if failed == 0 && skipped == 0 { return "✅ 全部成功（\(success)/\(total)）" }
        if failed == 0 { return "✅ 成功导入 \(success)，另有 \(skipped) 个非媒体文件被跳过，请确认是否遗漏" }
        return "⚠️ 未完全成功 —— 失败 \(failed)，跳过 \(skipped)，请核对下方文件"
    }
}

@MainActor
final class ImportModel: ObservableObject {
    @Published var isRunning = false
    @Published var sources: [ImportSource] = []
    @Published var statusText = "拖入 OPPO / Android 动态照片文件夹，或点击添加。"
    @Published var progress = 0.0
    @Published var progressText = ""
    @Published var summary: ImportSummary?
    @Published var rawLog = ""
    @Published var history: [ImportSummary] = []
    // 醒图等相机不写 EXIF 时间；默认仅在没有任何常见 EXIF 时间时用文件修改时间回填，避免 Photos 用导入时间。
    // 用户可在设置里关闭。
    @AppStorage("fileTimeFallback") var fileTimeFallback: Bool = true

    init() { history = loadHistory() }

    var totalLive: Int { sources.reduce(0) { $0 + $1.live } }
    var totalStill: Int { sources.reduce(0) { $0 + $1.still } }
    var totalVideo: Int { sources.reduce(0) { $0 + $1.video } }
    var totalSkipped: Int { sources.reduce(0) { $0 + $1.skipped } }
    var totalMedia: Int { totalLive + totalStill + totalVideo }

    private var cliURL: URL {
        Bundle.main.resourceURL!.appendingPathComponent("motiontrans")
    }

    func chooseAndAdd() {
        let panel = NSOpenPanel()
        panel.message = "选择照片文件或包含照片的文件夹"
        panel.prompt = "添加"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        if panel.runModal() == .OK { addSelection(panel.urls) }
    }

    func addSelection(_ roots: [URL]) {
        guard !isRunning else { return }
        statusText = "正在扫描 \(roots.count) 个项目..."
        Task.detached(priority: .userInitiated) {
            let scanned = roots.map { scanSource($0) }
            await MainActor.run {
                var seen = Set(self.sources.map { $0.url.standardizedFileURL.path })
                var merged = self.sources
                for s in scanned where seen.insert(s.url.standardizedFileURL.path).inserted { merged.append(s) }
                self.sources = merged.sorted { $0.url.path < $1.url.path }
                self.summary = nil
                self.statusText = self.sources.isEmpty ? "没有找到可导入的项目。" : ""
            }
        }
    }

    func remove(_ source: ImportSource) { sources.removeAll { $0.id == source.id } }

    func clearQueue() {
        sources.removeAll()
        statusText = "拖入 OPPO / Android 动态照片文件夹，或点击添加。"
    }

    func startImport() {
        guard totalMedia > 0, !isRunning else { return }
        isRunning = true
        summary = nil
        rawLog = ""
        progress = 0
        progressText = "0/\(totalMedia)"
        let paths = sources.map { $0.url }
        let cliURL = self.cliURL
        let fileTimeFallback = self.fileTimeFallback

        Task.detached(priority: .userInitiated) {
            var builder = SummaryBuilder()
            await streamCLI(cliURL: cliURL, inputs: paths, fileTimeFallback: fileTimeFallback) { line in
                builder.rawLines.append(line)
                builder.consume(line)
                if let (done, total) = parseProgress(line) {
                    await MainActor.run {
                        self.progress = total > 0 ? Double(done) / Double(total) : 0
                        self.progressText = "\(done)/\(total)"
                    }
                }
            }
            let sum = builder.build()
            let raw = builder.rawLines.joined(separator: "\n")
            await MainActor.run {
                self.isRunning = false
                self.progress = 1
                self.summary = sum
                self.rawLog = raw
                self.sources = []
                self.history.insert(sum, at: 0)
                saveHistory(self.history)
            }
        }
    }
}

private func scanSource(_ url: URL) -> ImportSource {
    var isDir: ObjCBool = false
    FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
    var live = 0, still = 0, video = 0, skipped = 0
    for f in expandMediaURLs([url]) {
        switch classify(f) {
        case .livePhoto: live += 1
        case .still: still += 1
        case .video: video += 1
        case .unsupported: skipped += 1
        }
    }
    let kind: MediaClass? = isDir.boolValue ? nil : classify(url)
    return ImportSource(url: url, isDirectory: isDir.boolValue, kind: kind,
                        live: live, still: still, video: video, skipped: skipped)
}

struct SummaryBuilder {
    var rawLines: [String] = []
    var album = ""
    var live = 0, still = 0, video = 0, failed = 0, skipped = 0, hdr = 0
    var failedItems: [ResultItem] = []
    var skippedItems: [ResultItem] = []

    mutating func consume(_ line: String) {
        if let a = firstString(in: line, pattern: #"^\[album\] (\S+)"#) { album = a }
        if line.hasPrefix("[stats]") {
            live = firstInt(in: line, pattern: #"\blive=(\d+)"#) ?? live
            still = firstInt(in: line, pattern: #"\bstill=(\d+)"#) ?? still
            video = firstInt(in: line, pattern: #"\bvideo=(\d+)"#) ?? video
            failed = firstInt(in: line, pattern: #"\bfailed=(\d+)"#) ?? failed
            skipped = firstInt(in: line, pattern: #"\bskipped=(\d+)"#) ?? skipped
            hdr = firstInt(in: line, pattern: #"\bhdr=(\d+)"#) ?? hdr
        }
        if line.hasPrefix("[failed] ") { failedItems.append(parseResultLine(String(line.dropFirst(9)))) }
        if line.hasPrefix("[skipped] ") { skippedItems.append(parseResultLine(String(line.dropFirst(10)))) }
    }

    func build() -> ImportSummary {
        ImportSummary(date: Date(), album: album, live: live, still: still, video: video,
                      failed: failed, skipped: skipped, hdr: hdr,
                      failedItems: failedItems, skippedItems: skippedItems)
    }
}

private func parseResultLine(_ s: String) -> ResultItem {
    let parts = s.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
    let name = parts.first.map(String.init) ?? s
    let reason = parts.count > 1 ? String(parts[1]) : ""
    return ResultItem(name: name, reason: reason)
}

private func parseProgress(_ line: String) -> (Int, Int)? {
    guard line.hasPrefix("[progress] "),
          let done = firstInt(in: line, pattern: #"\[progress\] (\d+)/"#),
          let total = firstInt(in: line, pattern: #"/(\d+)"#) else { return nil }
    return (done, total)
}

private func streamCLI(cliURL: URL, inputs: [URL], fileTimeFallback: Bool, onLine: @escaping (String) async -> Void) async {
    let process = Process()
    process.executableURL = cliURL
    var arguments = ["convert"]
    arguments += inputs.map { $0.path }
    arguments += ["--import", "--no-export-pair", "--recursive", "-v"]
    if !fileTimeFallback {
        arguments += ["--no-file-time-fallback"]
    }
    process.arguments = arguments
    process.environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        await onLine("启动转换器失败：\(error)")
        return
    }
    do {
        for try await line in pipe.fileHandleForReading.bytes.lines {
            await onLine(line)
        }
    } catch {}
    process.waitUntilExit()
}

private func historyFileURL() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MotionTrans", isDirectory: true)
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appendingPathComponent("history.json")
}

private func loadHistory() -> [ImportSummary] {
    guard let data = try? Data(contentsOf: historyFileURL()) else { return [] }
    return (try? JSONDecoder().decode([ImportSummary].self, from: data)) ?? []
}

private func saveHistory(_ history: [ImportSummary]) {
    let capped = Array(history.prefix(200))
    if let data = try? JSONEncoder().encode(capped) {
        try? data.write(to: historyFileURL(), options: .atomic)
    }
}

@MainActor
final class ExportModel: ObservableObject {
    @Published var isExporting = false
    @Published var log = "从 iCloud 照片选择一张或多张照片，Live Photo 会导出为安卓 Motion Photo 单文件。"
    @Published var exportDirectory: URL = savedExportDirectory()
    @Published var hasPhotoLibraryAccess = false

    func preparePhotoLibraryAccess() {
        guard !hasPhotoLibraryAccess else { return }
        Task.detached(priority: .userInitiated) {
            do {
                try ensurePhotoReadAuthorization()
                await MainActor.run { self.hasPhotoLibraryAccess = true }
            } catch {
                await MainActor.run {
                    self.hasPhotoLibraryAccess = false
                    self.log = "没有照片图库读写权限，无法保留图库原始文件名。请在系统设置中允许访问照片。"
                }
            }
        }
    }

    func chooseExportDirectory() {
        let panel = NSOpenPanel()
        panel.message = "选择导出文件夹"
        panel.prompt = "选择"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = exportDirectory
        if panel.runModal() == .OK, let url = panel.url {
            exportDirectory = url
            UserDefaults.standard.set(url.path, forKey: "motiontrans.exportDirectory")
        }
    }

    func exportPickedItems(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        guard !isExporting else { return }
        isExporting = true
        let outputDirectory = exportDirectory
        log = "开始导出 \(items.count) 个照片库项目到 \(outputDirectory.path)...\n"

        Task.detached(priority: .userInitiated) {
            var lines: [String] = []
            var success = 0
            var failures: [(String, String)] = []

            do {
                try ensurePhotoReadAuthorization()
                try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

                for (index, item) in items.enumerated() {
                    let label = item.itemIdentifier?.replacingOccurrences(of: "/", with: "_") ?? "photos-picker-\(index + 1)"
                    do {
                        let output: URL
                        if let identifier = item.itemIdentifier, let asset = fetchAsset(localIdentifier: identifier) {
                            output = try exportAssetAsMotionPhoto(asset, to: outputDirectory)
                        } else if let livePhoto = try await item.loadTransferable(type: PHLivePhoto.self) {
                            output = try exportLivePhotoAsMotionPhoto(livePhoto, to: outputDirectory, fallbackStem: originalDateStem() ?? label)
                        } else if let imageData = try await item.loadTransferable(type: Data.self) {
                            output = try exportStaticPickedImageData(imageData, to: outputDirectory, fallbackStem: originalDateStem(from: imageData) ?? label)
                        } else {
                            throw ExportError.message("无法读取所选照片资源")
                        }
                        success += 1
                        lines.append("已导出：\(output.lastPathComponent)")
                    } catch {
                        failures.append((label, String(describing: error)))
                        lines.append("失败：\(label) -> \(error)")
                    }
                    let current = lines.joined(separator: "\n")
                    await MainActor.run { self.log = current }
                }
            } catch {
                failures.append(("照片库", String(describing: error)))
                lines.append("失败：\(error)")
            }

            let finalLog = lines.joined(separator: "\n")
            let finalSuccess = success
            let finalFailureCount = failures.count
            let failureText = failures.isEmpty ? "" : "\n\n失败项目：\n" + failures.map { "  - \($0.0): \($0.1)" }.joined(separator: "\n")
            await MainActor.run {
                self.isExporting = false
                self.log = finalLog + "\n\n完成：成功 \(finalSuccess)，失败 \(finalFailureCount)。" + failureText
            }
        }
    }
}

private func firstInt(in text: String, pattern: String) -> Int? {
    guard let value = firstString(in: text, pattern: pattern) else { return nil }
    return Int(value)
}

private func firstString(in text: String, pattern: String) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
          let range = Range(match.range(at: 1), in: text) else {
        return nil
    }
    return String(text[range])
}

enum MediaClass: Equatable {
    case livePhoto
    case still
    case video
    case unsupported

    var label: String {
        switch self {
        case .livePhoto: return "实况"
        case .still: return "静态"
        case .video: return "视频"
        case .unsupported: return "跳过"
        }
    }

    var systemImage: String {
        switch self {
        case .livePhoto: return "livephoto"
        case .still: return "photo"
        case .video: return "video"
        case .unsupported: return "nosign"
        }
    }

    var tint: Color {
        switch self {
        case .livePhoto: return .blue
        case .still: return .teal
        case .video: return .purple
        case .unsupported: return .secondary
        }
    }
}

// 与 CLI 保持一致的黑名单/视频扩展名。
private let skipExtensions: Set<String> = [
    "txt", "md", "rtf", "csv", "tsv", "json", "xml", "yml", "yaml", "plist",
    "html", "htm", "log", "ini", "cfg", "conf",
    "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso",
    "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers",
    "db", "sqlite", "exe", "dmg", "pkg", "app", "apk", "ipa", "bin"
]

private let videoExtensions: Set<String> = [
    "mp4", "mov", "m4v", "3gp", "3gpp", "avi", "mkv", "webm",
    "flv", "wmv", "mpg", "mpeg", "m2ts", "mts", "ts"
]

private func classify(_ url: URL) -> MediaClass {
    let ext = url.pathExtension.lowercased()
    if ext.isEmpty { return .unsupported }
    if skipExtensions.contains(ext) { return .unsupported }
    if videoExtensions.contains(ext) { return .video }
    // 其余一律当作图片，用有损 UTF-8 解码扫描动态照片标记（严格解码会因 JPEG 二进制返回 nil，导致全部误判为静态）。
    if let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) {
        let text = String(decoding: data.prefix(256 * 1024), as: UTF8.self)
        if text.contains("MotionPhoto=\"1\"") || text.contains("MicroVideo=\"1\"")
            || text.contains("MicroVideoOffset=") || text.contains("MediaDataOffset=")
            || text.contains("Item:Semantic=\"MotionPhoto\"") || text.contains("Item:Mime=\"video/mp4\"") {
            return .livePhoto
        }
    }
    return .still
}

private func expandMediaURLs(_ roots: [URL]) -> [URL] {
    var results: [URL] = []
    let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey]
    for root in roots {
        let values = try? root.resourceValues(forKeys: Set(keys))
        if values?.isDirectory == true {
            // 跳过隐藏文件（如 .DS_Store），与 CLI 的 collectMediaFiles 保持一致，避免预览把它算成"跳过"。
            if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
                for case let url as URL in enumerator {
                    if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                        results.append(url)
                    }
                }
            }
        } else {
            results.append(root)
        }
    }
    return results.sorted { $0.path < $1.path }
}

private enum ExportError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let message): return message
        }
    }
}

private func savedExportDirectory() -> URL {
    if let path = UserDefaults.standard.string(forKey: "motiontrans.exportDirectory"), !path.isEmpty {
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    return FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("motiontrans_export", isDirectory: true)
}

private func ensurePhotoReadAuthorization() throws {
    let sema = DispatchSemaphore(value: 0)
    var authorized = false
    PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
        authorized = status == .authorized || status == .limited
        sema.signal()
    }
    sema.wait()
    guard authorized else { throw ExportError.message("没有照片图库读写权限") }
}

private func fetchAsset(localIdentifier: String) -> PHAsset? {
    let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
    return fetch.firstObject
}

private func exportAssetAsMotionPhoto(_ asset: PHAsset, to outputDirectory: URL) throws -> URL {
    let resources = PHAssetResource.assetResources(for: asset)
    return try exportResourcesAsMotionPhoto(resources, to: outputDirectory, fallbackStem: originalDateStem(from: asset) ?? asset.localIdentifier)
}

private func exportLivePhotoAsMotionPhoto(_ livePhoto: PHLivePhoto, to outputDirectory: URL, fallbackStem: String) throws -> URL {
    let resources = PHAssetResource.assetResources(for: livePhoto)
    return try exportResourcesAsMotionPhoto(resources, to: outputDirectory, fallbackStem: fallbackStem)
}

private func exportResourcesAsMotionPhoto(_ resources: [PHAssetResource], to outputDirectory: URL, fallbackStem: String) throws -> URL {
    guard let photo = preferredResource(resources, types: [.fullSizePhoto, .photo]) else {
        throw ExportError.message("找不到原始照片资源")
    }
    let video = preferredResource(resources, types: [.fullSizePairedVideo, .pairedVideo])
    let stem = preferredOutputStem(photo: photo, video: video, fallback: fallbackStem)
    let work = outputDirectory.appendingPathComponent(".work-\(stem)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }

    let stillOriginal = work.appendingPathComponent(stem).appendingPathExtension(extensionForResource(photo, fallback: "jpg"))
    try writePhotoResource(photo, to: stillOriginal)
    let jpegURL = work.appendingPathComponent(stem + "-still").appendingPathExtension("jpg")
    try makeJPEGStill(from: stillOriginal, resource: photo, outputURL: jpegURL)

    guard let video else {
        let output = uniqueDestination(outputDirectory.appendingPathComponent(stem).appendingPathExtension("jpg"))
        try FileManager.default.copyItem(at: jpegURL, to: output)
        return output
    }

    let pairedVideo = work.appendingPathComponent(stem).appendingPathExtension(extensionForResource(video, fallback: "mov"))
    try writePhotoResource(video, to: pairedVideo)
    guard let ffmpeg = which("ffmpeg") else {
        throw ExportError.message("ffmpeg is required for lossless MOV to MP4 remux")
    }
    let mp4URL = work.appendingPathComponent(stem).appendingPathExtension("mp4")
    try runProcess(ffmpeg, [
        "-y",
        "-v", "error",
        "-i", pairedVideo.path,
        "-map", "0:v:0",
        "-map", "0:a?",
        "-map_metadata", "0",
        "-c", "copy",
        "-movflags", "use_metadata_tags",
        mp4URL.path
    ])

    let jpegData = try Data(contentsOf: jpegURL)
    let mp4Data = try Data(contentsOf: mp4URL)
    let motionData = try makeAndroidMotionPhoto(jpegData: jpegData, mp4Data: mp4Data)
    let output = uniqueDestination(outputDirectory.appendingPathComponent(stem).appendingPathExtension("jpg"))
    try motionData.write(to: output, options: .atomic)
    return output
}

private func exportStaticPickedImageData(_ data: Data, to outputDirectory: URL, fallbackStem: String) throws -> URL {
    let stem = safeStem(from: fallbackStem + ".jpg", fallback: "photo")
    let output = uniqueDestination(outputDirectory.appendingPathComponent(stem).appendingPathExtension("jpg"))
    if data.count > 4, data[0] == 0xff, data[1] == 0xd8 {
        try data.write(to: output, options: .atomic)
        return output
    }

    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw ExportError.message("无法转换静态照片为 JPEG")
    }
    CGImageDestinationAddImageFromSource(destination, source, 0, jpegDestinationOptions(from: source))
    guard CGImageDestinationFinalize(destination) else {
        throw ExportError.message("静态照片转 JPEG 失败")
    }
    return output
}

private func originalDateStem(from asset: PHAsset? = nil) -> String? {
    guard let date = asset?.creationDate else { return nil }
    return originalDateFormatter.string(from: date)
}

private func originalDateStem(from data: Data) -> String? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
          let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any],
          let dateString = (exif[kCGImagePropertyExifDateTimeOriginal as String] ?? exif[kCGImagePropertyExifDateTimeDigitized as String]) as? String,
          let date = exifDateFormatter.date(from: dateString) else {
        return nil
    }
    return originalDateFormatter.string(from: date)
}

private func preferredResource(_ resources: [PHAssetResource], types: [PHAssetResourceType]) -> PHAssetResource? {
    for type in types {
        if let resource = resources.first(where: { $0.type == type }) {
            return resource
        }
    }
    return nil
}

private func writePhotoResource(_ resource: PHAssetResource, to url: URL) throws {
    if FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
    }
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = true
    let sema = DispatchSemaphore(value: 0)
    var resultError: Error?
    PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
        resultError = error
        sema.signal()
    }
    sema.wait()
    if let resultError { throw resultError }
}

private func makeJPEGStill(from sourceURL: URL, resource: PHAssetResource, outputURL: URL) throws {
    let ext = sourceURL.pathExtension.lowercased()
    if ext == "jpg" || ext == "jpeg" || resource.uniformTypeIdentifier == "public.jpeg" {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
        try FileManager.default.copyItem(at: sourceURL, to: outputURL)
        return
    }

    guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
          let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw ExportError.message("无法创建 JPEG 转换器")
    }
    CGImageDestinationAddImageFromSource(destination, source, 0, jpegDestinationOptions(from: source))
    guard CGImageDestinationFinalize(destination) else {
        throw ExportError.message("HEIC 转 JPEG 失败")
    }
}

private func jpegDestinationOptions(from source: CGImageSource) -> CFDictionary {
    var options = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]) ?? [:]
    options[kCGImageDestinationLossyCompressionQuality as String] = 1.0
    options[kCGImageDestinationOptimizeColorForSharing as String] = true
    return options as CFDictionary
}

private func makeAndroidMotionPhoto(jpegData: Data, mp4Data: Data) throws -> Data {
    guard jpegData.count > 4, jpegData[0] == 0xff, jpegData[1] == 0xd8 else {
        throw ExportError.message("still image is not JPEG")
    }
    let xmp = androidMotionPhotoXMP(videoLength: mp4Data.count)
    let xmpPayload = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data(xmp.utf8)
    guard xmpPayload.count + 2 <= UInt16.max else {
        throw ExportError.message("Motion Photo XMP packet is too large")
    }

    var segment = Data([0xff, 0xe1])
    var length = UInt16(xmpPayload.count + 2).bigEndian
    withUnsafeBytes(of: &length) { segment.append(contentsOf: $0) }
    segment.append(xmpPayload)

    var output = Data()
    output.append(jpegData[0..<2])
    output.append(segment)
    output.append(jpegData[2..<jpegData.count])
    output.append(mp4Data)
    return output
}

private func androidMotionPhotoXMP(videoLength: Int) -> String {
    """
    <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
    <x:xmpmeta xmlns:x="adobe:ns:meta/">
      <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about=""
          xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
          xmlns:OpCamera="http://ns.oppo.com/photos/1.0/camera/"
          xmlns:Container="http://ns.google.com/photos/1.0/container/"
          xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
          GCamera:MotionPhoto="1"
          GCamera:MotionPhotoVersion="1"
          GCamera:MotionPhotoPresentationTimestampUs="0"
          GCamera:MicroVideo="1"
          GCamera:MicroVideoVersion="1"
          GCamera:MicroVideoOffset="\(videoLength)"
          GCamera:MicroVideoPresentationTimestampUs="0"
          OpCamera:OLivePhotoVersion="1"
          OpCamera:VideoLength="\(videoLength)"
          OpCamera:MotionPhotoPrimaryPresentationTimestampUs="0">
          <Container:Directory>
            <rdf:Seq>
              <rdf:li rdf:parseType="Resource">
                <Container:Item Item:Mime="image/jpeg" Item:Semantic="Primary" Item:Length="0" Item:Padding="0"/>
              </rdf:li>
              <rdf:li rdf:parseType="Resource">
                <Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="\(videoLength)" Item:Padding="0"/>
              </rdf:li>
            </rdf:Seq>
          </Container:Directory>
        </rdf:Description>
      </rdf:RDF>
    </x:xmpmeta>
    <?xpacket end="w"?>
    """
}

private func extensionForResource(_ resource: PHAssetResource, fallback: String) -> String {
    if let ext = UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension {
        return ext
    }
    let ext = (resource.originalFilename as NSString).pathExtension
    return ext.isEmpty ? fallback : ext
}

private func safeStem(from filename: String, fallback: String) -> String {
    let rawStem = ((filename as NSString).deletingPathExtension.isEmpty ? fallback : (filename as NSString).deletingPathExtension)
    let invalid = CharacterSet(charactersIn: "/:\\")
        .union(.newlines)
        .union(.controlCharacters)
    let parts = rawStem.components(separatedBy: invalid).filter { !$0.isEmpty }
    return parts.joined(separator: "_").isEmpty ? "motionphoto" : parts.joined(separator: "_")
}

private func preferredOutputStem(photo: PHAssetResource, video: PHAssetResource?, fallback: String) -> String {
    let candidates = [
        photo.originalFilename,
        video?.originalFilename,
        fallback
    ].compactMap { $0 }

    for candidate in candidates {
        let stem = safeStem(from: candidate, fallback: "")
        if !isGenericStem(stem) {
            return stem
        }
    }
    return safeStem(from: fallback, fallback: "motionphoto")
}

private func isGenericStem(_ stem: String) -> Bool {
    let value = stem.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return value.isEmpty ||
        value == "fullsizerender" ||
        value == "image" ||
        value == "photo" ||
        value == "motionphoto" ||
        value.hasPrefix("photos-picker-")
}

private let originalDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd_HHmmss"
    return formatter
}()

private let exifDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
    return formatter
}()

private func uniqueDestination(_ url: URL) -> URL {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path) else { return url }
    let base = url.deletingPathExtension()
    let ext = url.pathExtension
    var index = 1
    while true {
        let candidate = base
            .deletingLastPathComponent()
            .appendingPathComponent(base.lastPathComponent + "-\(index)")
            .appendingPathExtension(ext)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        index += 1
    }
}

@discardableResult
private func runProcess(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    process.waitUntilExit()
    let out = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    guard process.terminationStatus == 0 else {
        throw ExportError.message(err.isEmpty ? out : err)
    }
    return out
}

private func which(_ name: String) -> String? {
    let fm = FileManager.default
    let explicitCandidates = [
        "/opt/homebrew/bin/\(name)",
        "/usr/local/bin/\(name)",
        "/usr/bin/\(name)",
        "/bin/\(name)"
    ]
    for candidate in explicitCandidates where fm.isExecutableFile(atPath: candidate) {
        return candidate
    }

    let pathValue = ProcessInfo.processInfo.environment["PATH"] ?? ""
    for directory in pathValue.split(separator: ":") {
        let candidate = "\(directory)/\(name)"
        if fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
    }

    guard let path = try? runProcess("/usr/bin/which", [name]).trimmingCharacters(in: .whitespacesAndNewlines),
          !path.isEmpty else {
        return nil
    }
    return path
}

private enum AppMode: String, CaseIterable, Identifiable {
    case importPhotos
    case exportPhotos

    var id: String { rawValue }
}

struct ContentView: View {
    @StateObject private var importModel = ImportModel()
    @StateObject private var exportModel = ExportModel()
    @State private var isTargeted = false
    @State private var mode: AppMode = .importPhotos
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showHistory = false
    @State private var showLog = false

    var body: some View {
        VStack(spacing: 16) {
            Picker("", selection: $mode) {
                Text("导入到照片").tag(AppMode.importPhotos)
                Text("从 iCloud 照片导出").tag(AppMode.exportPhotos)
            }
            .pickerStyle(.segmented)

            if mode == .importPhotos {
                importPane
            } else {
                exportPane
            }
        }
        .padding(18)
    }

    private var importPane: some View {
        VStack(spacing: 14) {
            dropHeader
            importActionBar
            if importModel.isRunning {
                progressSection
            } else if !importModel.sources.isEmpty {
                queueSection
            }
            if let summary = importModel.summary {
                SummaryCard(summary: summary)
            }
            if !importModel.rawLog.isEmpty {
                logSection
            }
            Spacer(minLength: 0)
        }
        .sheet(isPresented: $showHistory) {
            HistoryView(history: importModel.history)
        }
    }

    private var dropHeader: some View {
        VStack(spacing: 6) {
            Image(systemName: "photo.stack")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(.blue)
            Text("Motion Photo 导入 Apple Photos")
                .font(.title3.weight(.semibold))
            Text("拖入照片或文件夹。每次导入进一个带日期编号的相簿（motiontrans_MMDD_N）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if !importModel.statusText.isEmpty {
                Text(importModel.statusText).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background(isTargeted ? Color.blue.opacity(0.12) : Color(NSColor.controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isTargeted ? Color.blue : Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1.5, dash: [8, 6]))
        )
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            handleDrop(providers)
        }
    }

    private var importActionBar: some View {
        HStack(spacing: 10) {
            Button {
                importModel.chooseAndAdd()
            } label: {
                Label("添加照片或文件夹", systemImage: "plus")
            }
            .disabled(importModel.isRunning)

            Button {
                showHistory = true
            } label: {
                Label("历史记录", systemImage: "clock.arrow.circlepath")
            }

            Spacer()

            Toggle(isOn: $importModel.fileTimeFallback) {
                Label("缺失时间用文件修改时间补", systemImage: "calendar.badge.clock")
            }
            .toggleStyle(.checkbox)
            .help("醒图等相机不写 EXIF 拍摄时间。开启时，仅当没有任何常见 EXIF 时间时用文件修改时间补齐，避免 Photos 用导入时间。可关闭。")
            .disabled(importModel.isRunning)

            if !importModel.sources.isEmpty && !importModel.isRunning {
                Button("清空") { importModel.clearQueue() }
                Button("开始导入") { importModel.startImport() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(importModel.totalMedia == 0)
            }
        }
    }

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text("待导入").font(.subheadline.bold())
                Text("共 \(importModel.totalMedia) 个媒体")
                    .font(.caption).foregroundStyle(.secondary)
                if importModel.totalLive > 0 { Text("实况 \(importModel.totalLive)").font(.caption).foregroundStyle(.blue) }
                if importModel.totalStill > 0 { Text("静态 \(importModel.totalStill)").font(.caption).foregroundStyle(.teal) }
                if importModel.totalVideo > 0 { Text("视频 \(importModel.totalVideo)").font(.caption).foregroundStyle(.purple) }
                if importModel.totalSkipped > 0 { Text("跳过 \(importModel.totalSkipped)").font(.caption).foregroundStyle(.orange) }
            }
            List {
                ForEach(importModel.sources) { source in
                    sourceRow(source)
                }
            }
            .frame(minHeight: 150, maxHeight: 280)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func sourceRow(_ source: ImportSource) -> some View {
        HStack(spacing: 10) {
            Image(systemName: source.isDirectory ? "folder.fill" : (source.kind ?? .still).systemImage)
                .foregroundStyle(source.isDirectory ? Color.orange : (source.kind ?? .still).tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(source.name).lineLimit(1).truncationMode(.middle)
                if source.isDirectory {
                    Text(folderSubtitle(source)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !source.isDirectory {
                Text((source.kind ?? .still).label).font(.caption).foregroundStyle(.secondary)
            }
            Button {
                importModel.remove(source)
            } label: {
                Image(systemName: "minus.circle.fill").foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help("从待导入列表移除（不会删除原文件）")
        }
    }

    private func folderSubtitle(_ source: ImportSource) -> String {
        var parts: [String] = ["\(source.mediaCount) 个媒体"]
        var detail: [String] = []
        if source.live > 0 { detail.append("实况 \(source.live)") }
        if source.still > 0 { detail.append("静态 \(source.still)") }
        if source.video > 0 { detail.append("视频 \(source.video)") }
        if !detail.isEmpty { parts.append("（" + detail.joined(separator: " ") + "）") }
        if source.skipped > 0 { parts.append("· 跳过 \(source.skipped)") }
        return parts.joined(separator: " ")
    }

    private var progressSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: importModel.progress)
            HStack {
                Text("正在导入... \(importModel.progressText)")
                Spacer()
                Text("\(Int(importModel.progress * 100))%")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Color(NSColor.controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var logSection: some View {
        DisclosureGroup(isExpanded: $showLog) {
            ScrollView {
                Text(importModel.rawLog)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(maxHeight: 220)
            .background(Color(NSColor.textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        } label: {
            Label("查看本次日志", systemImage: "doc.plaintext")
        }
    }

    private var exportPane: some View {
        VStack(spacing: 16) {
            VStack(spacing: 10) {
                Image(systemName: "icloud.and.arrow.down")
                    .font(.system(size: 42, weight: .regular))
                    .foregroundStyle(.green)
                Text("iCloud 照片导出为安卓 Motion Photo")
                    .font(.title2.weight(.semibold))
                Text("选择照片库中的 Live Photo。当前主要按 OPPO 样本验证；视频无转码转封装，HEIC 静态图以最高质量转 JPEG。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(24)
            .background(Color(NSColor.controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1.5, dash: [8, 6]))
            )

            HStack {
                PhotosPicker(selection: $selectedPhotoItems, maxSelectionCount: 0, matching: .any(of: [.livePhotos, .images]), preferredItemEncoding: .current, photoLibrary: .shared()) {
                    Label("选择 iCloud 照片", systemImage: "photo.on.rectangle")
                }
                .controlSize(.large)
                .disabled(exportModel.isExporting || !exportModel.hasPhotoLibraryAccess)

                Button {
                    exportModel.chooseExportDirectory()
                } label: {
                    Label("导出文件夹", systemImage: "folder")
                }
                .controlSize(.large)
                .disabled(exportModel.isExporting)

                Button {
                    exportModel.exportPickedItems(selectedPhotoItems)
                } label: {
                    Label("开始导出", systemImage: "square.and.arrow.down")
                }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(exportModel.isExporting || selectedPhotoItems.isEmpty)

                if exportModel.isExporting {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在导出...")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !exportModel.hasPhotoLibraryAccess {
                Text("正在请求照片图库权限。授权后再选择照片，才能优先使用原始资源文件名。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("当前导出目录：\(exportModel.exportDirectory.path)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(2)
                .truncationMode(.middle)

            ScrollView {
                Text(exportModel.log)
                    .font(.system(.body, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .background(Color(NSColor.textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .onAppear {
            exportModel.preparePhotoLibraryAccess()
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var urls: [URL] = []
        let group = DispatchGroup()

        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data,
                   let string = String(data: data, encoding: .utf8),
                   let url = URL(string: string) {
                    urls.append(url)
                } else if let url = item as? URL {
                    urls.append(url)
                }
            }
        }

        group.notify(queue: .main) {
            importModel.addSelection(urls)
        }
        return true
    }
}

struct SummaryCard: View {
    let summary: ImportSummary
    @State private var showFailed = true
    @State private var showSkipped = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(summary.isFullSuccess ? "✅ 导入完成" : "⚠️ 导入完成（有需要确认的项）")
                    .font(.headline)
                Spacer()
                if !summary.album.isEmpty {
                    Text(summary.album).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 18) {
                stat("成功", summary.success, .green)
                stat("实况", summary.live, .blue)
                stat("静态", summary.still, .teal)
                stat("视频", summary.video, .purple)
                if summary.failed > 0 { stat("失败", summary.failed, .red) }
                if summary.skipped > 0 { stat("跳过", summary.skipped, .orange) }
            }
            if summary.hdr > 0 {
                Text("提示：\(summary.hdr) 个实况保留了 UltraHDR/gain map")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(summary.conclusion).font(.callout)
            if !summary.failedItems.isEmpty {
                DisclosureGroup(isExpanded: $showFailed) {
                    resultList(summary.failedItems)
                } label: {
                    Label("失败文件 \(summary.failedItems.count)", systemImage: "xmark.octagon")
                        .foregroundStyle(.red)
                }
            }
            if !summary.skippedItems.isEmpty {
                DisclosureGroup(isExpanded: $showSkipped) {
                    resultList(summary.skippedItems)
                } label: {
                    Label("跳过文件 \(summary.skippedItems.count)", systemImage: "minus.circle")
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
        .background(summary.isFullSuccess ? Color.green.opacity(0.08) : Color.orange.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func stat(_ label: String, _ value: Int, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(value)").font(.title3.bold()).foregroundStyle(color)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func resultList(_ items: [ResultItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(items) { it in
                VStack(alignment: .leading, spacing: 1) {
                    Text(it.name).font(.caption.monospaced())
                    if !it.reason.isEmpty {
                        Text(it.reason).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .textSelection(.enabled)
    }
}

struct HistoryView: View {
    let history: [ImportSummary]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("导入历史").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
            }
            .padding()
            Divider()
            if history.isEmpty {
                Spacer()
                Text("还没有导入记录").foregroundStyle(.secondary)
                Spacer()
            } else {
                List(history) { s in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(s.isFullSuccess ? "✅" : "⚠️")
                            Text(s.album.isEmpty ? "(未命名相册)" : s.album).font(.body.bold())
                            Spacer()
                            Text(historyDateString(s.date)).font(.caption).foregroundStyle(.secondary)
                        }
                        Text("成功 \(s.success)（实况 \(s.live) 静态 \(s.still) 视频 \(s.video)） · 失败 \(s.failed) · 跳过 \(s.skipped)")
                            .font(.caption).foregroundStyle(.secondary)
                        if !s.failedItems.isEmpty {
                            Text("失败：" + s.failedItems.map { $0.name }.joined(separator: "、"))
                                .font(.caption2).foregroundStyle(.red)
                        }
                        if !s.skippedItems.isEmpty {
                            Text("跳过：" + s.skippedItems.map { $0.name }.joined(separator: "、"))
                                .font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 2)
                    .textSelection(.enabled)
                }
            }
        }
        .frame(width: 520, height: 460)
    }
}

private func historyDateString(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: date)
}
