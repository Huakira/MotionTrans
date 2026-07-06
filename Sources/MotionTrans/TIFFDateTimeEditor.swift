import Foundation

// 纯 TIFF 编辑器，不依赖 JPEG/HEIC 容器。
// 输入/输出都是独立的 TIFF data（从 byte order marker `II*\0` 或 `MM\0*` 开始）。
// JPEGAppleMetadata 和 HEICExifMetadata 各自负责提取/写回 TIFF data，TIFF 级编辑共用本结构。
struct TIFFDateTimeEditor {
    struct Result {
        var data: Data
        var wrote: Bool
    }

    // 如果 TIFF 没有任何常见 EXIF 时间字段，写入：
    //   IFD0:DateTime (0x0132)
    //   ExifIFD:DateTimeOriginal (0x9003)
    //   ExifIFD:DateTimeDigitized (0x9004)
    // 只要已有任意 EXIF 时间字段就原样返回 wrote=false，data 不变。
    static func ensureEXIFDateTime(_ tiffData: Data, fallbackDate: Date) throws -> Result {
        var data = tiffData
        let wrote = try writeDateTimeIfMissing(in: &data, fallbackDate: fallbackDate)
        return Result(data: data, wrote: wrote)
    }

    private static func writeDateTimeIfMissing(in data: inout Data, fallbackDate: Date) throws -> Bool {
        guard data.count > 8 else { return false }
        let little: Bool
        if data[0] == 0x49, data[1] == 0x49 {
            little = true
        } else if data[0] == 0x4d, data[1] == 0x4d {
            little = false
        } else {
            return false
        }
        guard data.uint16(at: 2, littleEndian: little) == 42,
              let ifd0Rel = data.uint32(at: 4, littleEndian: little) else {
            return false
        }
        if containsEXIFDateTimeString(data) {
            return false
        }
        let ifd0 = Int(ifd0Rel)
        if hasAnyTimeEntry(ifdOffset: ifd0, data: data, littleEndian: little) {
            return false
        }
        if let gpsIFDRel = findIFDEntry(tag: 0x8825, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset,
           hasAnyTimeEntry(ifdOffset: Int(gpsIFDRel), data: data, littleEndian: little) {
            return false
        }
        guard let exifIFDRel = findIFDEntry(tag: 0x8769, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset else {
            return false
        }
        let exifIFD = Int(exifIFDRel)
        if hasAnyTimeEntry(ifdOffset: exifIFD, data: data, littleEndian: little) {
            return false
        }

        var dateBytes = Data(exifDateString(fallbackDate).utf8)
        dateBytes.append(0)

        if findIFDEntry(tag: 0x0132, ifdOffset: ifd0, data: data, littleEndian: little) == nil {
            try insertEntry(in: &data, ifdOffset: ifd0, tag: 0x0132, type: 2, count: UInt32(dateBytes.count), valueData: dateBytes, little: little)
        }

        guard let exifIFDRel2 = findIFDEntry(tag: 0x8769, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset else {
            return true
        }
        let exifIFD2 = Int(exifIFDRel2)
        if findIFDEntry(tag: 0x9003, ifdOffset: exifIFD2, data: data, littleEndian: little) == nil {
            try insertEntry(in: &data, ifdOffset: exifIFD2, tag: 0x9003, type: 2, count: UInt32(dateBytes.count), valueData: dateBytes, little: little)
        }

        guard let exifIFDRel3 = findIFDEntry(tag: 0x8769, ifdOffset: ifd0, data: data, littleEndian: little)?.valueOrOffset else {
            return true
        }
        let exifIFD3 = Int(exifIFDRel3)
        if findIFDEntry(tag: 0x9004, ifdOffset: exifIFD3, data: data, littleEndian: little) == nil {
            try insertEntry(in: &data, ifdOffset: exifIFD3, tag: 0x9004, type: 2, count: UInt32(dateBytes.count), valueData: dateBytes, little: little)
        }
        return true
    }

    private struct IFDEntry {
        var entryOffset: Int
        var count: UInt32
        var valueOrOffset: UInt32
    }

    private static func hasAnyTimeEntry(ifdOffset: Int, data: Data, littleEndian: Bool) -> Bool {
        for tag in timeMetadataTags {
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

    private static func containsEXIFDateTimeString(_ data: Data) -> Bool {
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

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    private static func findIFDEntry(tag: UInt16, ifdOffset: Int, data: Data, littleEndian: Bool) -> IFDEntry? {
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

    // 在指定 IFD 末尾追加一个 12 字节条目，>4 字节的 value 数据附加到 TIFF data 末尾。
    // 调整所有 TIFF 偏移（相对 TIFF 起点 = 0）。
    private static func insertEntry(in data: inout Data, ifdOffset: Int, tag: UInt16, type: UInt16, count: UInt32, valueData: Data, little: Bool) throws {
        precondition(valueData.count > 4, "insertEntry only supports values larger than 4 bytes")

        guard let entryCount = data.uint16(at: ifdOffset, littleEndian: little) else {
            throw AppError.message("TIFF IFD is truncated")
        }

        let insertOffset = ifdOffset + 2 + Int(entryCount) * 12
        guard insertOffset + 4 <= data.count else {
            throw AppError.message("TIFF IFD entries are truncated")
        }

        let entrySize = 12
        data.replaceSubrange(insertOffset..<insertOffset, with: Data(repeating: 0, count: entrySize))
        data.writeUInt16(entryCount + 1, at: ifdOffset, littleEndian: little)
        adjustTiffOffsets(in: &data, insertionRelativeOffset: insertOffset, delta: UInt32(entrySize), littleEndian: little)

        // value 追加到 TIFF data 末尾（此时 data 已经包含插入的 entry 12 字节）
        let valueOffset = data.count
        data.replaceSubrange(valueOffset..<valueOffset, with: valueData)

        data.writeUInt16(tag, at: insertOffset, littleEndian: little)
        data.writeUInt16(type, at: insertOffset + 2, littleEndian: little)
        data.writeUInt32(count, at: insertOffset + 4, littleEndian: little)
        data.writeUInt32(UInt32(valueOffset), at: insertOffset + 8, littleEndian: little)
    }

    private static func adjustTiffOffsets(in data: inout Data, insertionRelativeOffset: Int, delta: UInt32, littleEndian: Bool) {
        var visited = Set<Int>()
        guard let ifd0Rel = data.uint32(at: 4, littleEndian: littleEndian) else { return }
        adjustIFDOffsets(
            ifdRelativeOffset: Int(ifd0Rel),
            in: &data,
            insertionRelativeOffset: insertionRelativeOffset,
            delta: delta,
            littleEndian: littleEndian,
            visited: &visited
        )
    }

    private static func adjustIFDOffsets(
        ifdRelativeOffset: Int,
        in data: inout Data,
        insertionRelativeOffset: Int,
        delta: UInt32,
        littleEndian: Bool,
        visited: inout Set<Int>
    ) {
        guard ifdRelativeOffset > 0, !visited.contains(ifdRelativeOffset) else { return }
        visited.insert(ifdRelativeOffset)
        let ifdOffset = ifdRelativeOffset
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
            insertionRelativeOffset: insertionRelativeOffset,
            delta: delta,
            littleEndian: littleEndian,
            visited: &visited
        )
    }

    private static func adjustedOffset(_ value: UInt32, insertionRelativeOffset: Int, delta: UInt32) -> UInt32 {
        value >= UInt32(insertionRelativeOffset) ? value + delta : value
    }

    private static func isIFDPointerTag(_ tag: UInt16) -> Bool {
        tag == 0x8769 || tag == 0x8825 || tag == 0xa005
    }

    private static func tiffValueByteCount(type: UInt16, count: UInt32) -> UInt64 {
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

    private static let exifDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    private static func exifDateString(_ date: Date) -> String {
        exifDateFormatter.string(from: date)
    }
}
