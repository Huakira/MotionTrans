import Foundation

struct MotionPhotoParts {
    var stillData: Data
    var videoData: Data
    var presentationTimeUs: Int64?
    var videoOffset: Int
    var videoLength: Int
    var isUltraHDR: Bool
    var source: String
}

enum MotionPhotoParseError: Error, CustomStringConvertible {
    case notMotionPhoto
    case invalidMotionPhoto(String)

    var description: String {
        switch self {
        case .notMotionPhoto:
            return "not a motion photo"
        case .invalidMotionPhoto(let message):
            return message
        }
    }
}

struct MotionPhotoParser {
    func parse(_ url: URL) throws -> MotionPhotoParts {
        let data = try Data(contentsOf: url)
        guard data.count > 16 else { throw MotionPhotoParseError.invalidMotionPhoto("file is too small") }

        let text = String(decoding: data, as: UTF8.self)
        guard isMotionCandidate(text) else { throw MotionPhotoParseError.notMotionPhoto }

        let presentation = firstInt64(in: text, patterns: [
            #"MotionPhotoPresentationTimestampUs="(\d+)""#,
            #"MotionPhotoPrimaryPresentationTimestampUs="(\d+)""#,
            #"MicroVideoPresentationTimestampUs="(\d+)""#
        ])
        let isUltraHDR = text.contains("hdrgm:Version") || text.contains("Item:Semantic=\"GainMap\"")

        if let range = rangeFromContainerDirectory(text: text, fileSize: data.count),
           looksLikeMP4(data, at: range.offset) {
            return MotionPhotoParts(
                stillData: data.subdata(in: 0..<range.offset),
                videoData: data.subdata(in: range.offset..<range.offset + range.length),
                presentationTimeUs: presentation,
                videoOffset: range.offset,
                videoLength: range.length,
                isUltraHDR: isUltraHDR,
                source: "xmp-container-directory"
            )
        }

        if let microOffset = firstInt(in: text, patterns: [
            #"MicroVideoOffset="(\d+)""#,
            #"MediaDataOffset="(\d+)""#
        ]) {
            let offset = data.count - microOffset
            if offset > 0, looksLikeMP4(data, at: offset) {
                return MotionPhotoParts(
                    stillData: data.subdata(in: 0..<offset),
                    videoData: data.subdata(in: offset..<data.count),
                    presentationTimeUs: presentation,
                    videoOffset: offset,
                    videoLength: data.count - offset,
                    isUltraHDR: isUltraHDR,
                    source: "xmp-microvideo-offset"
                )
            }
        }

        if let offset = findMP4Offset(data) {
            return MotionPhotoParts(
                stillData: data.subdata(in: 0..<offset),
                videoData: data.subdata(in: offset..<data.count),
                presentationTimeUs: presentation,
                videoOffset: offset,
                videoLength: data.count - offset,
                isUltraHDR: isUltraHDR,
                source: "ftyp-scan"
            )
        }

        throw MotionPhotoParseError.invalidMotionPhoto("motion metadata exists but no embedded MP4 video was found")
    }

    private func isMotionCandidate(_ text: String) -> Bool {
        text.contains("MotionPhoto=\"1\"") ||
        text.contains("MicroVideo=\"1\"") ||
        text.contains("MicroVideoOffset=") ||
        text.contains("MediaDataOffset=") ||
        text.contains("Item:Semantic=\"MotionPhoto\"") ||
        text.contains("Item:Mime=\"video/mp4\"")
    }

    private func rangeFromContainerDirectory(text: String, fileSize: Int) -> (offset: Int, length: Int)? {
        let itemPattern = #"<Container:Item\s+([^>]+?)/>"#
        guard let regex = try? NSRegularExpression(pattern: itemPattern, options: [.dotMatchesLineSeparators]) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: nsRange)

        var trailingLength = 0
        var motionLength: Int?
        for match in matches.reversed() {
            guard let attrsRange = Range(match.range(at: 1), in: text) else { continue }
            let attrs = String(text[attrsRange])
            let semantic = firstString(in: attrs, pattern: #"Item:Semantic="([^"]+)""#)
            let mime = firstString(in: attrs, pattern: #"Item:Mime="([^"]+)""#)
            let length = firstInt(in: attrs, patterns: [#"Item:Length="(\d+)""#]) ?? 0
            let padding = firstInt(in: attrs, patterns: [#"Item:Padding="(\d+)""#]) ?? 0
            if semantic == "MotionPhoto" || mime == "video/mp4" {
                motionLength = length
                trailingLength += length + padding
                break
            }
            trailingLength += length + padding
        }

        guard let motionLength, motionLength > 0 else { return nil }
        let offset = fileSize - trailingLength
        guard offset > 0, offset + motionLength <= fileSize else { return nil }
        return (offset, motionLength)
    }

    private func findMP4Offset(_ data: Data) -> Int? {
        guard data.count > 12 else { return nil }
        var i = data.count - 8
        while i >= 4 {
            if data[i] == 0x66, data[i + 1] == 0x74, data[i + 2] == 0x79, data[i + 3] == 0x70 {
                let offset = i - 4
                if looksLikeMP4(data, at: offset) { return offset }
            }
            i -= 1
        }
        return nil
    }

    private func looksLikeMP4(_ data: Data, at offset: Int) -> Bool {
        guard offset >= 0, offset + 12 <= data.count else { return false }
        let size = Int(data.uint32(at: offset, littleEndian: false) ?? 0)
        guard size >= 8, offset + size <= data.count else { return false }
        return data[offset + 4] == 0x66 && data[offset + 5] == 0x74 && data[offset + 6] == 0x79 && data[offset + 7] == 0x70
    }

    private func firstInt(in text: String, patterns: [String]) -> Int? {
        firstInt64(in: text, patterns: patterns).flatMap { Int($0) }
    }

    private func firstInt64(in text: String, patterns: [String]) -> Int64? {
        for pattern in patterns {
            guard let value = firstString(in: text, pattern: pattern), let intValue = Int64(value) else { continue }
            return intValue
        }
        return nil
    }

    private func firstString(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let valueRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[valueRange])
    }
}
