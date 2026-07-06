import Foundation

struct PNGExifMetadata {
    struct Result {
        var data: Data
        var wrote: Bool
    }

    static let signature = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])

    static func ensureEXIFDateTime(_ data: Data, fallbackDate: Date) throws -> Result {
        guard data.starts(with: signature) else {
            return Result(data: data, wrote: false)
        }
        guard let chunks = parseChunks(data), let ihdr = chunks.first(where: { $0.type == "IHDR" }) else {
            return Result(data: data, wrote: false)
        }

        if let exif = chunks.first(where: { $0.type == "eXIf" }) {
            let tiff = data.subdata(in: exif.dataRange)
            let edited = try TIFFDateTimeEditor.ensureEXIFDateTime(tiff, fallbackDate: fallbackDate)
            guard edited.wrote else {
                return Result(data: data, wrote: false)
            }
            var output = data
            let chunk = makeChunk(type: "eXIf", payload: edited.data)
            output.replaceSubrange(exif.chunkRange, with: chunk)
            return Result(data: output, wrote: true)
        }

        var output = data
        let chunk = makeChunk(type: "eXIf", payload: makeMinimalTIFFWithDate(fallbackDate))
        output.replaceSubrange(ihdr.chunkRange.upperBound..<ihdr.chunkRange.upperBound, with: chunk)
        return Result(data: output, wrote: true)
    }

    private struct Chunk {
        var type: String
        var chunkRange: Range<Int>
        var dataRange: Range<Int>
    }

    private static func parseChunks(_ data: Data) -> [Chunk]? {
        var chunks: [Chunk] = []
        var pos = signature.count
        while pos + 12 <= data.count {
            guard let length = data.uint32(at: pos, littleEndian: false) else { return nil }
            let payloadStart = pos + 8
            let payloadEnd = payloadStart + Int(length)
            let chunkEnd = payloadEnd + 4
            guard payloadEnd >= payloadStart, chunkEnd <= data.count else { return nil }
            guard let type = String(data: data.subdata(in: pos + 4..<pos + 8), encoding: .ascii) else {
                return nil
            }
            chunks.append(Chunk(type: type, chunkRange: pos..<chunkEnd, dataRange: payloadStart..<payloadEnd))
            pos = chunkEnd
            if type == "IEND" {
                return chunks
            }
        }
        return nil
    }

    private static func makeChunk(type: String, payload: Data) -> Data {
        precondition(type.utf8.count == 4)
        var chunk = Data()
        appendUInt32BE(UInt32(payload.count), to: &chunk)
        let typeData = Data(type.utf8)
        chunk.append(typeData)
        chunk.append(payload)
        appendUInt32BE(crc32(typeData + payload), to: &chunk)
        return chunk
    }

    private static func makeMinimalTIFFWithDate(_ date: Date) -> Data {
        var dateBytes = Data(exifDateString(date).utf8)
        dateBytes.append(0)

        let ifd0Offset: UInt32 = 8
        let ifd0EntryCount = 2
        let dateOffset = UInt32(8 + 2 + ifd0EntryCount * 12 + 4)
        let exifIFDOffset = UInt32(Int(dateOffset) + dateBytes.count)

        var data = Data()
        data.append(0x49)
        data.append(0x49)
        appendUInt16LE(42, to: &data)
        appendUInt32LE(ifd0Offset, to: &data)

        appendUInt16LE(UInt16(ifd0EntryCount), to: &data)
        appendTIFFEntry(tag: 0x0132, type: 2, count: UInt32(dateBytes.count), valueOrOffset: dateOffset, to: &data)
        appendTIFFEntry(tag: 0x8769, type: 4, count: 1, valueOrOffset: exifIFDOffset, to: &data)
        appendUInt32LE(0, to: &data)

        data.append(dateBytes)

        appendUInt16LE(2, to: &data)
        appendTIFFEntry(tag: 0x9003, type: 2, count: UInt32(dateBytes.count), valueOrOffset: dateOffset, to: &data)
        appendTIFFEntry(tag: 0x9004, type: 2, count: UInt32(dateBytes.count), valueOrOffset: dateOffset, to: &data)
        appendUInt32LE(0, to: &data)
        return data
    }

    private static func appendTIFFEntry(tag: UInt16, type: UInt16, count: UInt32, valueOrOffset: UInt32, to data: inout Data) {
        appendUInt16LE(tag, to: &data)
        appendUInt16LE(type, to: &data)
        appendUInt32LE(count, to: &data)
        appendUInt32LE(valueOrOffset, to: &data)
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var stored = value.littleEndian
        withUnsafeBytes(of: &stored) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var stored = value.littleEndian
        withUnsafeBytes(of: &stored) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        var stored = value.bigEndian
        withUnsafeBytes(of: &stored) { data.append(contentsOf: $0) }
    }

    private static let exifDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    private static func exifDateString(_ date: Date) -> String {
        exifDateFormatter.string(from: date)
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if crc & 1 == 1 {
                    crc = (crc >> 1) ^ 0xedb8_8320
                } else {
                    crc >>= 1
                }
            }
        }
        return crc ^ 0xffff_ffff
    }
}
