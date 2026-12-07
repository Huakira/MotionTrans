import CryptoKit
import Foundation

struct JPEGAppleMetadata {
    struct WriteResult {
        var data: Data
        var scanHashBefore: String
        var scanHashAfter: String
        var scanPreserved: Bool { scanHashBefore == scanHashAfter }
    }

    // 写 EXIF 时间的结果。wrote=false 表示原图已有任意 EXIF 时间字段，未做任何修改。
    struct EXIFDateTimeWriteResult {
        var data: Data
        var scanHashBefore: String
        var scanHashAfter: String
        var wrote: Bool
        var scanPreserved: Bool { scanHashBefore == scanHashAfter }
    }

    func addContentIdentifier(_ identifier: String, to stillData: Data) throws -> WriteResult {
        let before = scanHash(stillData)
        var data = stillData
        try replaceMakerNote(in: &data, identifier: identifier)
        let after = scanHash(data)
        guard before == after else {
            throw AppError.message("JPEG scan data changed while writing Apple MakerNote")
        }
        return WriteResult(data: data, scanHashBefore: before, scanHashAfter: after)
    }

    // 如果 JPEG 没有任何常见 EXIF 时间字段，用 fallbackDate 写入 IFD0:DateTime (0x0132) 与
    // ExifIFD:DateTimeOriginal (0x9003)、ExifIFD:DateTimeDigitized (0x9004)。已有则原样返回。
    // 用来兜底醒图等相机不写 EXIF 时间的情况，让 Photos.app 能读到拍摄时间。
    // JPEG 的 EXIF 段长度是 16-bit，必须在 JPEG buffer 内原地扩展并更新 APP1 长度字段，
    // 所以这里用内嵌实现（直接操作 JPEG buffer + APP1 长度），不委托给独立 TIFF 编辑器。
    func ensureEXIFDateTime(_ stillData: Data, fallbackDate: Date) throws -> EXIFDateTimeWriteResult {
        let before = scanHash(stillData)
        var data = stillData
        let wrote = try writeDateTimeIfMissingJPEG(in: &data, fallbackDate: fallbackDate)
        let after = scanHash(data)
        guard before == after else {
            throw AppError.message("JPEG scan data changed while writing EXIF date")
        }
        return EXIFDateTimeWriteResult(data: data, scanHashBefore: before, scanHashAfter: after, wrote: wrote)
    }

    // JPEG 路径：定位 EXIF APP1 段，在 ExifIFD 内插入 DateTime 条目，value 追加到 APP1 末尾，
    // 同步更新 APP1 长度字段。非 JPEG（无 FFD8/无 ExifIFD）返回 false，零修改。
    private func writeDateTimeIfMissingJPEG(in data: inout Data, fallbackDate: Date) throws -> Bool {
        guard let exif = firstExifSegment(in: data) else { return false }
        let tiff = exif.payloadOffset + 6
        guard tiff + 8 <= data.count else { return false }

        let little: Bool
        if data[tiff] == 0x49, data[tiff + 1] == 0x49 {
            little = true
        } else if data[tiff] == 0x4d, data[tiff + 1] == 0x4d {
            little = false
        } else {
            return false
        }
        guard data.uint16(at: tiff + 2, littleEndian: little) == 42,
              let ifd0Rel = data.uint32(at: tiff + 4, littleEndian: little) else {
            return false
        }
        let tiffEnd = exif.payloadOffset + exif.payloadLength
        if containsEXIFDateTimeString(data.subdata(in: tiff..<tiffEnd)) {
            return false
        }
        let ifd0 = tiff + Int(ifd0Rel)

        if hasAnyTimeEntry(ifdOffset: ifd0, data: data, littleEndian: little) {
            return false
        }
        if let gpsIFDRel = findIFDEntry(tag: 0x8825, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset,
           hasAnyTimeEntry(ifdOffset: tiff + Int(gpsIFDRel), data: data, littleEndian: little) {
            return false
        }
        guard let exifIFDRel = findIFDEntry(tag: 0x8769, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset else {
            return false
        }
        let exifIFD = tiff + Int(exifIFDRel)
        if hasAnyTimeEntry(ifdOffset: exifIFD, data: data, littleEndian: little) {
            return false
        }

        var dateBytes = Data(exifDateString(fallbackDate).utf8)
        dateBytes.append(0)

        if findIFDEntry(tag: 0x0132, ifdOffset: ifd0, data: data, littleEndian: little) == nil {
            try insertEntry(in: &data, ifdOffset: ifd0, tag: 0x0132, type: 2, count: UInt32(dateBytes.count), valueData: dateBytes, little: little)
        }

        // 插入 IFD0 条目后 ExifIFD 偏移可能变了，重新定位。
        guard let exifIFDRel2 = findIFDEntry(tag: 0x8769, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset else {
            return true
        }
        let exifIFD2 = tiff + Int(exifIFDRel2)
        if findIFDEntry(tag: 0x9003, ifdOffset: exifIFD2, data: data, littleEndian: little) == nil {
            try insertEntry(in: &data, ifdOffset: exifIFD2, tag: 0x9003, type: 2, count: UInt32(dateBytes.count), valueData: dateBytes, little: little)
        }

        guard let exifIFDRel3 = findIFDEntry(tag: 0x8769, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset else {
            return true
        }
        let exifIFD3 = tiff + Int(exifIFDRel3)
        if findIFDEntry(tag: 0x9004, ifdOffset: exifIFD3, data: data, littleEndian: little) == nil {
            try insertEntry(in: &data, ifdOffset: exifIFD3, tag: 0x9004, type: 2, count: UInt32(dateBytes.count), valueData: dateBytes, little: little)
        }
        return true
    }

    // JPEG 内嵌 IFD 条目插入：在指定 IFD 末尾追加 12 字节条目，value 数据追加到 APP1 payload 末尾，
    // 同步更新 APP1 长度字段。TIFF 偏移由 adjustTiffOffsets 修正。
    private func insertEntry(in data: inout Data, ifdOffset: Int, tag: UInt16, type: UInt16, count: UInt32, valueData: Data, little: Bool) throws {
        precondition(valueData.count > 4, "insertEntry only supports values larger than 4 bytes")

        guard let exif = firstExifSegment(in: data) else {
            throw AppError.message("JPEG Exif segment not found; cannot write EXIF date")
        }
        let segmentOffset = exif.payloadOffset - 4
        let tiff = exif.payloadOffset + 6

        guard let entryCount = data.uint16(at: ifdOffset, littleEndian: little) else {
            throw AppError.message("JPEG Exif IFD is truncated")
        }

        let insertOffset = ifdOffset + 2 + Int(entryCount) * 12
        let payloadEnd = exif.payloadOffset + exif.payloadLength
        guard insertOffset + 4 <= payloadEnd else {
            throw AppError.message("JPEG Exif IFD entries are truncated")
        }

        let entrySize = 12
        let valueSize = valueData.count
        let newPayloadLength = exif.payloadLength + entrySize + valueSize
        guard newPayloadLength + 2 <= Int(UInt16.max) else {
            throw AppError.message("JPEG Exif segment is too large after adding EXIF date")
        }

        data.replaceSubrange(insertOffset..<insertOffset, with: Data(repeating: 0, count: entrySize))
        data.writeUInt16(entryCount + 1, at: ifdOffset, littleEndian: little)
        adjustTiffOffsets(in: &data, tiffOffset: tiff, insertionRelativeOffset: insertOffset - tiff, delta: UInt32(entrySize), littleEndian: little)

        let valueOffset = payloadEnd + entrySize
        data.replaceSubrange(valueOffset..<valueOffset, with: valueData)

        data.writeUInt16(tag, at: insertOffset, littleEndian: little)
        data.writeUInt16(type, at: insertOffset + 2, littleEndian: little)
        data.writeUInt32(count, at: insertOffset + 4, littleEndian: little)
        data.writeUInt32(UInt32(valueOffset - tiff), at: insertOffset + 8, littleEndian: little)
        data.writeUInt16(UInt16(newPayloadLength + 2), at: segmentOffset + 2, littleEndian: false)
    }

    private static let exifDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    private func exifDateString(_ date: Date) -> String {
        Self.exifDateFormatter.string(from: date)
    }

    func readContentIdentifier(from data: Data) -> String? {
        guard let maker = makerNoteLocation(in: data) else { return nil }
        let bytes = data.subdata(in: maker.valueOffset..<maker.valueOffset + maker.byteCount)
        return parseAppleMakerNote(bytes, littleEndian: maker.littleEndian)
    }

    func scanHash(_ data: Data) -> String {
        var hasher = SHA256()
        var cursor = 0
        while let soi = findSOI(in: data, from: cursor) {
            var pos = soi + 2
            while pos + 4 <= data.count {
                guard data[pos] == 0xff else { break }
                let marker = data[pos + 1]
                if marker == 0xda {
                    guard let length = data.uint16(at: pos + 2, littleEndian: false) else { break }
                    let scanStart = pos + 2 + Int(length)
                    guard let eoi = findEOI(in: data, from: scanStart) else { break }
                    hasher.update(data: data.subdata(in: scanStart..<eoi))
                    cursor = eoi + 2
                    break
                } else if marker == 0xd9 {
                    cursor = pos + 2
                    break
                } else {
                    guard let length = data.uint16(at: pos + 2, littleEndian: false), length >= 2 else { break }
                    pos += 2 + Int(length)
                }
            }
            if cursor <= soi { cursor = soi + 2 }
        }
        return SHA256DigestString(hasher.finalize())
    }

    private struct MakerLocation {
        var entryOffset: Int
        var valueOffset: Int
        var byteCount: Int
        var littleEndian: Bool
    }

    private func replaceMakerNote(in data: inout Data, identifier: String) throws {
        let apple = makeAppleMakerNote(identifier: identifier)
        guard let maker = makerNoteLocation(in: data) else {
            try insertMakerNote(in: &data, apple: apple)
            return
        }
        guard apple.count <= maker.byteCount else {
            try expandMakerNote(in: &data, maker: maker, apple: apple)
            return
        }
        data.writeUInt16(7, at: maker.entryOffset + 2, littleEndian: maker.littleEndian)
        data.writeUInt32(UInt32(apple.count), at: maker.entryOffset + 4, littleEndian: maker.littleEndian)
        data.replaceSubrange(maker.valueOffset..<maker.valueOffset + apple.count, with: apple)
        if apple.count < maker.byteCount {
            data.replaceSubrange(maker.valueOffset + apple.count..<maker.valueOffset + maker.byteCount, with: Data(repeating: 0, count: maker.byteCount - apple.count))
        }
    }

    // 旧 MakerNote（例如跨端互传留下的 10 字节空壳或 <=4 字节内联值）空间不足时，
    // 将新 Apple MakerNote 安全追加到 EXIF APP1 末尾并更新原 0x927c 条目，不移动原有 TIFF 偏移。
    private func expandMakerNote(in data: inout Data, maker: MakerLocation, apple: Data) throws {
        guard let exif = firstExifSegment(in: data) else {
            throw AppError.message("JPEG Exif segment not found; cannot expand Apple MakerNote")
        }
        let segmentOffset = exif.payloadOffset - 4
        let tiff = exif.payloadOffset + 6
        let payloadEnd = exif.payloadOffset + exif.payloadLength

        let newPayloadLength = exif.payloadLength + apple.count
        guard newPayloadLength + 2 <= Int(UInt16.max) else {
            throw AppError.message("JPEG Exif segment is too large after expanding Apple MakerNote")
        }

        if maker.byteCount > 4, maker.valueOffset >= tiff, maker.valueOffset + maker.byteCount <= payloadEnd {
            data.replaceSubrange(maker.valueOffset..<maker.valueOffset + maker.byteCount, with: Data(repeating: 0, count: maker.byteCount))
        }

        data.replaceSubrange(payloadEnd..<payloadEnd, with: apple)
        data.writeUInt16(7, at: maker.entryOffset + 2, littleEndian: maker.littleEndian)
        data.writeUInt32(UInt32(apple.count), at: maker.entryOffset + 4, littleEndian: maker.littleEndian)
        data.writeUInt32(UInt32(payloadEnd - tiff), at: maker.entryOffset + 8, littleEndian: maker.littleEndian)
        data.writeUInt16(UInt16(newPayloadLength + 2), at: segmentOffset + 2, littleEndian: false)
    }

    private func insertMakerNote(in data: inout Data, apple: Data) throws {
        guard let exif = firstExifSegment(in: data) else {
            throw AppError.message("JPEG Exif segment not found; cannot write Apple asset identifier")
        }
        let segmentOffset = exif.payloadOffset - 4
        let tiff = exif.payloadOffset + 6
        guard tiff + 8 <= data.count else {
            throw AppError.message("JPEG Exif TIFF header is truncated")
        }

        let little: Bool
        if data[tiff] == 0x49, data[tiff + 1] == 0x49 {
            little = true
        } else if data[tiff] == 0x4d, data[tiff + 1] == 0x4d {
            little = false
        } else {
            throw AppError.message("JPEG Exif TIFF byte order is invalid")
        }
        guard data.uint16(at: tiff + 2, littleEndian: little) == 42,
              let ifd0Rel = data.uint32(at: tiff + 4, littleEndian: little) else {
            throw AppError.message("JPEG Exif TIFF header is invalid")
        }
        let ifd0 = tiff + Int(ifd0Rel)
        guard let exifIFDRel = findIFDEntry(tag: 0x8769, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset else {
            throw AppError.message("JPEG ExifIFD tag not found; cannot write Apple asset identifier")
        }
        let exifIFD = tiff + Int(exifIFDRel)
        guard let entryCount = data.uint16(at: exifIFD, littleEndian: little) else {
            throw AppError.message("JPEG ExifIFD is truncated")
        }

        let insertOffset = exifIFD + 2 + Int(entryCount) * 12
        let payloadEnd = exif.payloadOffset + exif.payloadLength
        guard insertOffset + 4 <= payloadEnd else {
            throw AppError.message("JPEG ExifIFD entries are truncated")
        }

        let newPayloadLength = exif.payloadLength + 12 + apple.count
        guard newPayloadLength + 2 <= Int(UInt16.max) else {
            throw AppError.message("JPEG Exif segment is too large after adding Apple MakerNote")
        }

        data.replaceSubrange(insertOffset..<insertOffset, with: Data(repeating: 0, count: 12))
        data.writeUInt16(entryCount + 1, at: exifIFD, littleEndian: little)
        adjustTiffOffsets(in: &data, tiffOffset: tiff, insertionRelativeOffset: insertOffset - tiff, delta: 12, littleEndian: little)

        let valueOffset = payloadEnd + 12
        data.replaceSubrange(valueOffset..<valueOffset, with: apple)

        data.writeUInt16(0x927c, at: insertOffset, littleEndian: little)
        data.writeUInt16(7, at: insertOffset + 2, littleEndian: little)
        data.writeUInt32(UInt32(apple.count), at: insertOffset + 4, littleEndian: little)
        data.writeUInt32(UInt32(valueOffset - tiff), at: insertOffset + 8, littleEndian: little)
        data.writeUInt16(UInt16(newPayloadLength + 2), at: segmentOffset + 2, littleEndian: false)
    }

    private func makerNoteLocation(in data: Data) -> MakerLocation? {
        guard let exif = firstExifSegment(in: data) else { return nil }
        let tiff = exif.payloadOffset + 6
        guard tiff + 8 <= data.count else { return nil }
        let little: Bool
        if data[tiff] == 0x49, data[tiff + 1] == 0x49 {
            little = true
        } else if data[tiff] == 0x4d, data[tiff + 1] == 0x4d {
            little = false
        } else {
            return nil
        }
        guard data.uint16(at: tiff + 2, littleEndian: little) == 42,
              let ifd0Rel = data.uint32(at: tiff + 4, littleEndian: little) else {
            return nil
        }
        let ifd0 = tiff + Int(ifd0Rel)
        guard let exifIFDRel = findIFDEntry(tag: 0x8769, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset else {
            return nil
        }
        let exifIFD = tiff + Int(exifIFDRel)
        guard let maker = findIFDEntry(tag: 0x927c, ifdOffset: exifIFD, data: data, littleEndian: little) else {
            return nil
        }
        let type = data.uint16(at: maker.entryOffset + 2, littleEndian: little) ?? 0
        let computedBytes = tiffValueByteCount(type: type, count: maker.count)
        let byteCount = computedBytes > 0 ? Int(computedBytes) : Int(maker.count)
        let valueOffset = byteCount <= 4 ? maker.entryOffset + 8 : tiff + Int(maker.valueOrOffset)
        let payloadEnd = exif.payloadOffset + exif.payloadLength
        guard valueOffset >= 0, valueOffset + byteCount <= payloadEnd else { return nil }
        return MakerLocation(entryOffset: maker.entryOffset, valueOffset: valueOffset, byteCount: byteCount, littleEndian: little)
    }

    private struct IFDEntry {
        var entryOffset: Int
        var count: UInt32
        var valueOrOffset: UInt32
    }

    private func hasAnyTimeEntry(ifdOffset: Int, data: Data, littleEndian: Bool) -> Bool {
        for tag in Self.timeMetadataTags {
            if findIFDEntry(tag: tag, ifdOffset: ifdOffset, data: data, littleEndian: littleEndian) != nil {
                return true
            }
        }
        return false
    }

    private static let timeMetadataTags: [UInt16] = [
        0x0007, // GPS: GPSTimeStamp
        0x001d, // GPS: GPSDateStamp
        0x0132, // IFD0: DateTime
        0x9003, // ExifIFD: DateTimeOriginal
        0x9004, // ExifIFD: DateTimeDigitized
        0x9010, // ExifIFD: OffsetTime
        0x9011, // ExifIFD: OffsetTimeOriginal
        0x9012, // ExifIFD: OffsetTimeDigitized
        0x9290, // ExifIFD: SubSecTime
        0x9291, // ExifIFD: SubSecTimeOriginal
        0x9292  // ExifIFD: SubSecTimeDigitized
    ]

    private func containsEXIFDateTimeString(_ data: Data) -> Bool {
        guard data.count >= 19 else { return false }
        for offset in 0...(data.count - 19) {
            if isDigit(data[offset])
                && isDigit(data[offset + 1])
                && isDigit(data[offset + 2])
                && isDigit(data[offset + 3])
                && data[offset + 4] == 0x3a
                && isDigit(data[offset + 5])
                && isDigit(data[offset + 6])
                && data[offset + 7] == 0x3a
                && isDigit(data[offset + 8])
                && isDigit(data[offset + 9])
                && (data[offset + 10] == 0x20 || data[offset + 10] == 0x54)
                && isDigit(data[offset + 11])
                && isDigit(data[offset + 12])
                && data[offset + 13] == 0x3a
                && isDigit(data[offset + 14])
                && isDigit(data[offset + 15])
                && data[offset + 16] == 0x3a
                && isDigit(data[offset + 17])
                && isDigit(data[offset + 18]) {
                return true
            }
        }
        return false
    }

    private func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    private func findIFDEntry(tag: UInt16, ifdOffset: Int, data: Data, littleEndian: Bool) -> IFDEntry? {
        guard let count = data.uint16(at: ifdOffset, littleEndian: littleEndian) else { return nil }
        for index in 0..<Int(count) {
            let entry = ifdOffset + 2 + index * 12
            guard entry + 12 <= data.count,
                  data.uint16(at: entry, littleEndian: littleEndian) == tag,
                  let itemCount = data.uint32(at: entry + 4, littleEndian: littleEndian),
                  let value = data.uint32(at: entry + 8, littleEndian: littleEndian) else {
                continue
            }
            return IFDEntry(entryOffset: entry, count: itemCount, valueOrOffset: value)
        }
        return nil
    }

    private func adjustTiffOffsets(in data: inout Data, tiffOffset: Int, insertionRelativeOffset: Int, delta: UInt32, littleEndian: Bool) {
        var visited = Set<Int>()
        guard let ifd0Rel = data.uint32(at: tiffOffset + 4, littleEndian: littleEndian) else { return }
        adjustIFDOffsets(
            ifdRelativeOffset: Int(ifd0Rel),
            in: &data,
            tiffOffset: tiffOffset,
            insertionRelativeOffset: insertionRelativeOffset,
            delta: delta,
            littleEndian: littleEndian,
            visited: &visited
        )
    }

    private func adjustIFDOffsets(
        ifdRelativeOffset: Int,
        in data: inout Data,
        tiffOffset: Int,
        insertionRelativeOffset: Int,
        delta: UInt32,
        littleEndian: Bool,
        visited: inout Set<Int>
    ) {
        guard ifdRelativeOffset > 0, !visited.contains(ifdRelativeOffset) else { return }
        visited.insert(ifdRelativeOffset)
        let ifdOffset = tiffOffset + ifdRelativeOffset
        guard let entryCount = data.uint16(at: ifdOffset, littleEndian: littleEndian) else { return }

        let nextOffsetPosition = ifdOffset + 2 + Int(entryCount) * 12
        for index in 0..<Int(entryCount) {
            let entry = ifdOffset + 2 + index * 12
            guard entry + 12 <= data.count,
                  let tag = data.uint16(at: entry, littleEndian: littleEndian),
                  let type = data.uint16(at: entry + 2, littleEndian: littleEndian),
                  let count = data.uint32(at: entry + 4, littleEndian: littleEndian),
                  let value = data.uint32(at: entry + 8, littleEndian: littleEndian) else {
                continue
            }

            if isIFDPointerTag(tag), value > 0 {
                let adjusted = adjustedOffset(value, insertionRelativeOffset: insertionRelativeOffset, delta: delta)
                if adjusted != value {
                    data.writeUInt32(adjusted, at: entry + 8, littleEndian: littleEndian)
                }
                adjustIFDOffsets(
                    ifdRelativeOffset: Int(adjusted),
                    in: &data,
                    tiffOffset: tiffOffset,
                    insertionRelativeOffset: insertionRelativeOffset,
                    delta: delta,
                    littleEndian: littleEndian,
                    visited: &visited
                )
            } else if tiffValueByteCount(type: type, count: count) > 4, value > 0 {
                let adjusted = adjustedOffset(value, insertionRelativeOffset: insertionRelativeOffset, delta: delta)
                if adjusted != value {
                    data.writeUInt32(adjusted, at: entry + 8, littleEndian: littleEndian)
                }
            }
        }

        guard nextOffsetPosition + 4 <= data.count,
              let next = data.uint32(at: nextOffsetPosition, littleEndian: littleEndian),
              next > 0 else {
            return
        }
        let adjustedNext = adjustedOffset(next, insertionRelativeOffset: insertionRelativeOffset, delta: delta)
        if adjustedNext != next {
            data.writeUInt32(adjustedNext, at: nextOffsetPosition, littleEndian: littleEndian)
        }
        adjustIFDOffsets(
            ifdRelativeOffset: Int(adjustedNext),
            in: &data,
            tiffOffset: tiffOffset,
            insertionRelativeOffset: insertionRelativeOffset,
            delta: delta,
            littleEndian: littleEndian,
            visited: &visited
        )
    }

    private func adjustedOffset(_ value: UInt32, insertionRelativeOffset: Int, delta: UInt32) -> UInt32 {
        value >= UInt32(insertionRelativeOffset) ? value + delta : value
    }

    private func isIFDPointerTag(_ tag: UInt16) -> Bool {
        tag == 0x8769 || tag == 0x8825 || tag == 0xa005
    }

    private func tiffValueByteCount(type: UInt16, count: UInt32) -> UInt64 {
        let unitSize: UInt64
        switch type {
        case 1, 2, 6, 7:
            unitSize = 1
        case 3, 8:
            unitSize = 2
        case 4, 9, 11:
            unitSize = 4
        case 5, 10, 12:
            unitSize = 8
        default:
            return 0
        }
        return unitSize * UInt64(count)
    }

    private func makeAppleMakerNote(identifier: String) -> Data {
        var data = Data("Apple iOS\0\0\u{1}MM".utf8)
        data.append(Data(repeating: 0, count: 18))
        let ifd = 14
        data.writeUInt16(1, at: ifd, littleEndian: false)
        data.writeUInt16(0x0011, at: ifd + 2, littleEndian: false)
        data.writeUInt16(2, at: ifd + 4, littleEndian: false)
        let string = Array(identifier.utf8) + [0]
        data.writeUInt32(UInt32(string.count), at: ifd + 6, littleEndian: false)
        data.writeUInt32(32, at: ifd + 10, littleEndian: false)
        data.writeUInt32(0, at: ifd + 14, littleEndian: false)
        data.append(contentsOf: string)
        return data
    }

    private func parseAppleMakerNote(_ data: Data, littleEndian: Bool) -> String? {
        if data.count >= 14,
           String(bytes: data[0..<10], encoding: .utf8) == "Apple iOS\0",
           data[12] == 0x4d,
           data[13] == 0x4d {
            return parseAppleMakerNoteIFD(data, ifdOffset: 14, littleEndian: false)
        }
        return parseAppleMakerNoteIFD(data, ifdOffset: 0, littleEndian: littleEndian)
    }

    private func parseAppleMakerNoteIFD(_ data: Data, ifdOffset: Int, littleEndian: Bool) -> String? {
        guard let entries = data.uint16(at: ifdOffset, littleEndian: littleEndian), entries > 0 else { return nil }
        for index in 0..<Int(entries) {
            let entry = ifdOffset + 2 + index * 12
            guard entry + 12 <= data.count,
                  data.uint16(at: entry, littleEndian: littleEndian) == 0x0011,
                  let type = data.uint16(at: entry + 2, littleEndian: littleEndian),
                  type == 2,
                  let count = data.uint32(at: entry + 4, littleEndian: littleEndian),
                  let offset = data.uint32(at: entry + 8, littleEndian: littleEndian) else {
                continue
            }
            let start = Int(offset)
            let end = start + Int(count)
            guard start >= 0, end <= data.count else { return nil }
            return String(bytes: data[start..<end].dropLast(), encoding: .utf8)
        }
        return nil
    }

    private func firstExifSegment(in data: Data) -> (payloadOffset: Int, payloadLength: Int)? {
        guard data.count > 4, data[0] == 0xff, data[1] == 0xd8 else { return nil }
        var pos = 2
        while pos + 4 <= data.count {
            guard data[pos] == 0xff else { return nil }
            let marker = data[pos + 1]
            if marker == 0xda || marker == 0xd9 { return nil }
            guard let length = data.uint16(at: pos + 2, littleEndian: false), length >= 2 else { return nil }
            let payload = pos + 4
            let payloadLength = Int(length) - 2
            if marker == 0xe1,
               payload + 6 <= data.count,
               data[payload..<payload + 6].elementsEqual([0x45, 0x78, 0x69, 0x66, 0, 0]) {
                return (payload, payloadLength)
            }
            pos += 2 + Int(length)
        }
        return nil
    }

    private func findSOI(in data: Data, from offset: Int) -> Int? {
        guard offset + 2 <= data.count else { return nil }
        var i = offset
        while i + 1 < data.count {
            if data[i] == 0xff, data[i + 1] == 0xd8 { return i }
            i += 1
        }
        return nil
    }

    private func findEOI(in data: Data, from offset: Int) -> Int? {
        guard offset + 2 <= data.count else { return nil }
        var i = offset
        while i + 1 < data.count {
            if data[i] == 0xff, data[i + 1] == 0xd9 { return i }
            i += 1
        }
        return nil
    }

    private func SHA256DigestString(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
