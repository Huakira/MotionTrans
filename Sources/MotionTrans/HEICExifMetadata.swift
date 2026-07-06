import Foundation

// HEIC (ISO Base Media File Format / HEIF) 的 EXIF 时间补齐。
//
// HEIC 结构：文件由 box 组成（4 字节 size + 4 字节 type + payload）。
// 元数据在 `meta` box 内，包含：
//   - `hdlr` (handler)
//   - `iinf` (item info box)：列出所有 item，每个 item 有 ID 和 type（如 `Exif`）
//   - `iloc` (item location box)：每个 item 的数据位置（offset + length）
//   - `idat` (item data box)：内嵌 item 数据
//   - `mdat` (media data box)：图像数据
//
// Exif item 的数据本身就是 TIFF data（从 `II*\0` 或 `MM\0*` 开始）。
//
// 补时间策略：
//   1. 解析 box 树，找到 `meta`/`iinf`，找到 type 为 `Exif` 的 item
//   2. 从 `iloc` 找到该 item 的数据位置（construction_method=0：file offset；=1：idat 索引）
//   3. 提取 TIFF data，用 TIFFDateTimeEditor 编辑
//   4. 把新 TIFF data 追加到文件末尾的 `free` box
//   5. 更新 `iloc` 该 item 的 offset/length 指向新位置
//   6. **不动 mdat**（图像数据）
//
// 已有任意常见 EXIF 时间字段时 TIFFDateTimeEditor 返回 wrote=false，零修改。
// 非 HEIC 文件（无 `ftyp` box）返回 wrote=false。
struct HEICExifMetadata {
    struct Result {
        var data: Data
        var wrote: Bool
    }

    static func ensureEXIFDateTime(_ data: Data, fallbackDate: Date) throws -> Result {
        var bytes = data
        let wrote = try writeDateTimeIfMissingHEIC(in: &bytes, fallbackDate: fallbackDate)
        return Result(data: bytes, wrote: wrote)
    }

    private static func writeDateTimeIfMissingHEIC(in data: inout Data, fallbackDate: Date) throws -> Bool {
        guard let ftyp = findTopLevelBox(data, type: "ftyp") else {
            return false
        }
        // ftyp 必须在前 64 字节内，简单校验
        guard ftyp.offset < 64 else { return false }

        guard let meta = findTopLevelBox(data, type: "meta") else {
            return false
        }
        // meta box 是 fullbox（4 字节 version/flags 后才是子 box）
        let metaPayloadStart = meta.offset + 8 + 4
        let metaPayloadEnd = meta.offset + meta.size
        guard metaPayloadEnd <= data.count else { return false }

        // 找 iinf 和 iloc
        let iinf = findChildBox(data, parentStart: metaPayloadStart, parentEnd: metaPayloadEnd, type: "iinf")
        let iloc = findChildBox(data, parentStart: metaPayloadStart, parentEnd: metaPayloadEnd, type: "iloc")
        guard let iinfBox = iinf, let ilocBox = iloc else {
            return false
        }

        // 找 Exif item ID
        guard let exifItemID = findExifItemID(data, iinf: iinfBox) else {
            return false
        }

        // 从 iloc 找该 item 的位置
        guard let location = findItemLocation(data, iloc: ilocBox, itemID: exifItemID) else {
            return false
        }

        // 提取 TIFF data
        let tiffStart: Int
        let tiffLength: Int
        switch location.method {
        case .fileOffset:
            tiffStart = location.offset
            tiffLength = location.length
        case .idatIndex:
            // idat item 的数据在 meta 内的 idat box 里，按 construction_method=1 + data_offset 索引
            guard let idat = findChildBox(data, parentStart: metaPayloadStart, parentEnd: metaPayloadEnd, type: "idat") else {
                return false
            }
            tiffStart = idat.offset + 8 + location.offset
            tiffLength = location.length
        }
        guard tiffStart >= 0, tiffStart + tiffLength <= data.count else { return false }

        let tiff = data.subdata(in: tiffStart..<tiffStart + tiffLength)
        let result = try TIFFDateTimeEditor.ensureEXIFDateTime(tiff, fallbackDate: fallbackDate)
        guard result.wrote else { return false }

        // 把新 TIFF data 追加到文件末尾，包成 free box。
        // free box 是 ISO BMFF 标准的"跳过此 box"标记，解析器会忽略内容。
        // 长度 = 8 (header) + tiff data
        let newTIFFCount = result.data.count
        let freeSize = 8 + newTIFFCount
        var freeBox = Data()
        var freeSizeBE = UInt32(freeSize).bigEndian
        withUnsafeBytes(of: &freeSizeBE) { freeBox.append(contentsOf: $0) }
        freeBox.append("free".data(using: .ascii)!)
        freeBox.append(result.data)

        // 记录追加前文件长度（free box 起始 = 此值）
        let originalLength = data.count
        data.append(freeBox)

        // 更新 iloc 中该 item 的 offset 和 length
        try updateIlocEntry(
            in: &data,
            iloc: ilocBox,
            itemID: exifItemID,
            newOffset: originalLength + 8, // 跳过 free box header
            newLength: newTIFFCount,
            constructionMethod: location.method
        )

        return true
    }

    // MARK: - Box 解析

    private struct BoxRange {
        var offset: Int  // box 起始（size 字段位置）
        var size: Int    // 含 header 的总大小
    }

    private enum ConstructionMethod {
        case fileOffset
        case idatIndex
    }

    private struct ItemLocation {
        var method: ConstructionMethod
        var offset: Int
        var length: Int
    }

    private static func findTopLevelBox(_ data: Data, type: String) -> BoxRange? {
        let typeBytes = type.data(using: .ascii)!
        var pos = 0
        while pos + 8 <= data.count {
            guard let size = data.uint32(at: pos, littleEndian: false) else { return nil }
            if size == 0 {
                // size=0 表示 box 延伸到文件末尾
                if pos + 8 <= data.count,
                   data.subdata(in: pos + 4..<pos + 8) == typeBytes {
                    return BoxRange(offset: pos, size: data.count - pos)
                }
                return nil
            }
            if size < 8 { return nil }
            if pos + Int(size) > data.count { return nil }
            if data.subdata(in: pos + 4..<pos + 8) == typeBytes {
                return BoxRange(offset: pos, size: Int(size))
            }
            pos += Int(size)
        }
        return nil
    }

    // 在父 box 的 payload 范围内找子 box。parentStart/End 是父 box payload 的字节范围（不含父 header）。
    private static func findChildBox(_ data: Data, parentStart: Int, parentEnd: Int, type: String) -> BoxRange? {
        let typeBytes = type.data(using: .ascii)!
        var pos = parentStart
        while pos + 8 <= parentEnd {
            guard pos + 8 <= data.count,
                  let size = data.uint32(at: pos, littleEndian: false) else { return nil }
            if size == 0 {
                if data.subdata(in: pos + 4..<pos + 8) == typeBytes {
                    return BoxRange(offset: pos, size: parentEnd - pos)
                }
                return nil
            }
            if size < 8 { return nil }
            if pos + Int(size) > parentEnd { return nil }
            if data.subdata(in: pos + 4..<pos + 8) == typeBytes {
                return BoxRange(offset: pos, size: Int(size))
            }
            pos += Int(size)
        }
        return nil
    }

    // MARK: - iinf 解析（找 Exif item ID）

    // iinf 是 fullbox：4 字节 version/flags + entry_count + N 个 infe box
    private static func findExifItemID(_ data: Data, iinf: BoxRange) -> UInt32? {
        let headerEnd = iinf.offset + 8
        let payloadEnd = iinf.offset + iinf.size
        guard headerEnd + 4 <= payloadEnd else { return nil }
        // version 1 字节 + flags 3 字节
        let version = data[headerEnd]
        // entry_count：version 0 是 uint16，version >= 1 是 uint32
        var pos = headerEnd + 4
        let entryCount: UInt32
        if version == 0 {
            guard let count = data.uint16(at: pos, littleEndian: false) else { return nil }
            entryCount = UInt32(count)
            pos += 2
        } else {
            guard let count = data.uint32(at: pos, littleEndian: false) else { return nil }
            entryCount = count
            pos += 4
        }

        for _ in 0..<entryCount {
            guard pos + 8 <= payloadEnd,
                  let infeSize = data.uint32(at: pos, littleEndian: false) else { return nil }
            if infeSize < 8 { return nil }
            let infeEnd = pos + Int(infeSize)
            guard infeEnd <= payloadEnd else { return nil }
            // infe 也是 fullbox
            let infeTypeBytes = data.subdata(in: pos + 4..<pos + 8)
            if infeTypeBytes == "infe".data(using: .ascii)! {
                if let id = parseInfeExifItemID(data, infeOffset: pos, infeSize: Int(infeSize), version: version) {
                    return id
                }
            }
            pos += Int(infeSize)
        }
        return nil
    }

    // infe fullbox：version/flags (4) + item_ID + ...
    //   version 0/1: item_ID uint16
    //   version 2/3: item_ID uint32
    // 后面是 item_type (4 字节 ASCII)，比如 "Exif"、"hvc1" 等
    private static func parseInfeExifItemID(_ data: Data, infeOffset: Int, infeSize: Int, version: UInt8) -> UInt32? {
        let headerEnd = infeOffset + 8
        guard headerEnd + 4 <= infeOffset + infeSize else { return nil }
        let infeVersion = data[headerEnd]
        var pos = headerEnd + 4
        let itemID: UInt32
        if infeVersion < 2 {
            guard pos + 2 <= infeOffset + infeSize,
                  let id = data.uint16(at: pos, littleEndian: false) else { return nil }
            itemID = UInt32(id)
            pos += 2
        } else {
            guard pos + 4 <= infeOffset + infeSize,
                  let id = data.uint32(at: pos, littleEndian: false) else { return nil }
            itemID = id
            pos += 4
        }
        // version 2+ 才有 item_type 字段；version 0/1 没有，靠 item_protection_index 后面的 item_name 判断
        if infeVersion >= 2 {
            // 跳过 item_protection_index (uint16)
            guard pos + 2 <= infeOffset + infeSize else { return nil }
            pos += 2
            // item_type (4 字节)
            guard pos + 4 <= infeOffset + infeSize else { return nil }
            let itemType = data.subdata(in: pos..<pos + 4)
            pos += 4
            if itemType == "Exif".data(using: .ascii)! {
                return itemID
            }
        } else {
            // version 0/1：item_name (null-terminated string) + content_type (null-terminated)
            // 这种老格式 HEIC 几乎不用，且难以可靠判断是否为 Exif，跳过。
            _ = pos
        }
        return nil
    }

    // MARK: - iloc 解析与更新

    // iloc fullbox：version/flags (4) + offset_size(4) + length_size(4) + base_offset_size(4) + index_size(4, version 1/2)
    //               + item_count + N 个 item entry
    // 每个 item entry：item_ID + construction_method (version 1+) + data_reference_index + base_offset + extent_count + extents[]
    // 每个 extent：extent_index (index_size>0) + extent_offset (offset_size>0) + extent_length (length_size>0)
    private static func findItemLocation(_ data: Data, iloc: BoxRange, itemID: UInt32) -> ItemLocation? {
        guard let parsed = parseIlocEntries(data, iloc: iloc) else { return nil }
        guard let entry = parsed.entries.first(where: { $0.itemID == itemID }) else { return nil }
        return ItemLocation(
            method: entry.method,
            offset: entry.baseOffset + entry.extentOffset,
            length: entry.extentLength
        )
    }

    private struct IlocParseResult {
        var offsetSize: Int
        var lengthSize: Int
        var indexSize: Int
        var entries: [IlocEntry]
    }

    private struct IlocEntry {
        var itemID: UInt32
        var method: ConstructionMethod
        var baseOffset: Int
        var extentOffset: Int
        var extentLength: Int
        var entryOffset: Int        // 该 item entry 在文件中的起始字节
        var extentOffsetFieldOffset: Int // 第一个 extent 的 offset 字段位置
        var extentLengthFieldOffset: Int // 第一个 extent 的 length 字段位置
    }

    private static func parseIlocEntries(_ data: Data, iloc: BoxRange) -> IlocParseResult? {
        let headerEnd = iloc.offset + 8
        let payloadEnd = iloc.offset + iloc.size
        guard headerEnd + 4 <= payloadEnd else { return nil }
        let version = data[headerEnd]
        var pos = headerEnd + 4

        // offset_size/length_size/base_offset_size/index_size 各 4 bit，共 2 字节（version 1/2 才有 index_size）
        guard pos + 2 <= payloadEnd else { return nil }
        let byte1 = data[pos]
        let byte2 = data[pos + 1]
        let offsetSize = Int((byte1 >> 4) & 0x0f)
        let lengthSize = Int(byte1 & 0x0f)
        let baseOffsetSize = Int((byte2 >> 4) & 0x0f)
        let indexSize: Int
        if version == 1 || version == 2 {
            indexSize = Int(byte2 & 0x0f)
        } else {
            indexSize = 0
        }
        pos += 2

        // base_offset_size 字段
        guard pos + baseOffsetSize <= payloadEnd else { return nil }
        let baseOffset = readBigEndianInt(data, at: pos, length: baseOffsetSize) ?? 0
        pos += baseOffsetSize

        // item_count
        let itemCount: UInt32
        if version < 2 {
            guard let count = data.uint16(at: pos, littleEndian: false) else { return nil }
            itemCount = UInt32(count)
            pos += 2
        } else {
            guard let count = data.uint32(at: pos, littleEndian: false) else { return nil }
            itemCount = count
            pos += 4
        }

        var entries: [IlocEntry] = []
        for _ in 0..<itemCount {
            guard pos < payloadEnd else { break }
            let entryStart = pos
            // item_ID
            let itemID: UInt32
            if version < 2 {
                guard let id = data.uint16(at: pos, littleEndian: false) else { return nil }
                itemID = UInt32(id)
                pos += 2
            } else {
                guard let id = data.uint32(at: pos, littleEndian: false) else { return nil }
                itemID = id
                pos += 4
            }
            // version 1/2 有 construction_method (uint16, 实际只用低 4 bit)
            let method: ConstructionMethod
            if version == 1 || version == 2 {
                guard pos + 2 <= payloadEnd else { return nil }
                let methodRaw = data.uint16(at: pos, littleEndian: false) ?? 0
                pos += 2
                switch methodRaw & 0x0f {
                case 0: method = .fileOffset
                case 1: method = .idatIndex
                default: return nil // 不支持的 construction_method
                }
            } else {
                method = .fileOffset
            }
            // data_reference_index (uint16)
            guard pos + 2 <= payloadEnd else { return nil }
            pos += 2
            // base_offset (base_offset_size)
            guard pos + baseOffsetSize <= payloadEnd else { return nil }
            let entryBaseOffset = (readBigEndianInt(data, at: pos, length: baseOffsetSize) ?? 0) + baseOffset
            pos += baseOffsetSize
            // extent_count (uint16)
            guard let extentCount = data.uint16(at: pos, littleEndian: false) else { return nil }
            pos += 2
            // 第一个 extent
            guard extentCount >= 1 else {
                entries.append(IlocEntry(itemID: itemID, method: method, baseOffset: entryBaseOffset, extentOffset: 0, extentLength: 0, entryOffset: entryStart, extentOffsetFieldOffset: pos, extentLengthFieldOffset: pos + indexSize + offsetSize))
                continue
            }
            // extent_index (index_size, 仅当 index_size>0)
            if indexSize > 0 { pos += indexSize }
            let extentOffsetFieldStart = pos
            let extentOffset = readBigEndianInt(data, at: pos, length: offsetSize) ?? 0
            pos += offsetSize
            let extentLengthFieldStart = pos
            let extentLength = readBigEndianInt(data, at: pos, length: lengthSize) ?? 0
            pos += lengthSize

            entries.append(IlocEntry(
                itemID: itemID,
                method: method,
                baseOffset: entryBaseOffset,
                extentOffset: extentOffset,
                extentLength: extentLength,
                entryOffset: entryStart,
                extentOffsetFieldOffset: extentOffsetFieldStart,
                extentLengthFieldOffset: extentLengthFieldStart
            ))

            // 跳过剩余 extents
            for _ in 1..<Int(extentCount) {
                if indexSize > 0 { pos += indexSize }
                pos += offsetSize
                pos += lengthSize
            }
        }
        _ = baseOffset
        return IlocParseResult(offsetSize: offsetSize, lengthSize: lengthSize, indexSize: indexSize, entries: entries)
    }

    private static func readBigEndianInt(_ data: Data, at offset: Int, length: Int) -> Int? {
        guard length > 0, offset + length <= data.count else { return length == 0 ? 0 : nil }
        var value: Int = 0
        for i in 0..<length {
            value = (value << 8) | Int(data[offset + i])
        }
        return value
    }

    private static func writeBigEndianInt(_ data: inout Data, at offset: Int, value: Int, length: Int) {
        guard length > 0, offset + length <= data.count else { return }
        for i in 0..<length {
            data[offset + i] = UInt8((value >> ((length - 1 - i) * 8)) & 0xff)
        }
    }

    // 更新 iloc 中指定 item 第一个 extent 的 offset 和 length 字段，指向新位置。
    // 不改 extent_count、不改 construction_method（保持原值）。
    private static func updateIlocEntry(
        in data: inout Data,
        iloc: BoxRange,
        itemID: UInt32,
        newOffset: Int,
        newLength: Int,
        constructionMethod: ConstructionMethod
    ) throws {
        guard let parsed = parseIlocEntries(data, iloc: iloc) else {
            throw AppError.message("HEIC iloc parse failed during update")
        }
        guard let entry = parsed.entries.first(where: { $0.itemID == itemID }) else {
            throw AppError.message("HEIC iloc item \(itemID) not found during update")
        }
        // 把第一个 extent 的 offset/length 直接设为新值，base_offset 保持 0
        // （新数据在 free box 里，绝对偏移就是 newOffset）。
        writeBigEndianInt(&data, at: entry.extentOffsetFieldOffset, value: newOffset, length: parsed.offsetSize)
        writeBigEndianInt(&data, at: entry.extentLengthFieldOffset, value: newLength, length: parsed.lengthSize)
    }
}
