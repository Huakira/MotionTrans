import Foundation
import SwiftUI

// MARK: - 媒体分类（与 CLI 的黑名单/视频扩展名保持一致）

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

let skipExtensions: Set<String> = [
    "txt", "md", "rtf", "csv", "tsv", "json", "xml", "yml", "yaml", "plist",
    "html", "htm", "log", "ini", "cfg", "conf",
    "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso",
    "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers",
    "db", "sqlite", "exe", "dmg", "pkg", "app", "apk", "ipa", "bin"
]

let videoExtensions: Set<String> = [
    "mp4", "mov", "m4v", "3gp", "3gpp", "avi", "mkv", "webm",
    "flv", "wmv", "mpg", "mpeg", "m2ts", "mts", "ts"
]

func classify(_ url: URL) -> MediaClass {
    let ext = url.pathExtension.lowercased()
    if ext.isEmpty { return .unsupported }
    if skipExtensions.contains(ext) { return .unsupported }
    if videoExtensions.contains(ext) { return .video }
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

func expandMediaURLs(_ roots: [URL]) -> [URL] {
    var results: [URL] = []
    let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey]
    for root in roots {
        let values = try? root.resourceValues(forKeys: Set(keys))
        if values?.isDirectory == true {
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

// MARK: - 待导入来源（文件夹为一行，单文件为一行）

struct ImportSource: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let isDirectory: Bool
    let kind: MediaClass?
    var live: Int
    var still: Int
    var video: Int
    var skipped: Int

    var name: String { url.lastPathComponent }
    var mediaCount: Int { live + still + video }
}

func scanSource(_ url: URL) -> ImportSource {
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

// MARK: - 结果与历史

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

func dateAlbumBase(_ date: Date = Date()) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "MMdd"
    return "motiontrans_" + formatter.string(from: date)
}

func historyDateString(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: date)
}

private func historyFileURL() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MotionTrans", isDirectory: true)
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appendingPathComponent("history.json")
}

func loadHistory() -> [ImportSummary] {
    guard let data = try? Data(contentsOf: historyFileURL()) else { return [] }
    return (try? JSONDecoder().decode([ImportSummary].self, from: data)) ?? []
}

func saveHistory(_ history: [ImportSummary]) {
    let capped = Array(history.prefix(200))
    if let data = try? JSONEncoder().encode(capped) {
        try? data.write(to: historyFileURL(), options: .atomic)
    }
}
