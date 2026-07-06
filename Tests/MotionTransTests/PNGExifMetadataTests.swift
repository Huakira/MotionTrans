import Foundation
import Testing
@testable import MotionTrans

struct PNGExifMetadataTests {
    @Test
    func addsEXIFChunkWithoutChangingImageData() throws {
        let input = makePNG(idatPayload: Data([0x78, 0x9c, 0x63, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01]))
        let fallback = utcDate(year: 2024, month: 9, day: 10)

        let result = try PNGExifMetadata.ensureEXIFDateTime(input, fallbackDate: fallback)

        #expect(result.wrote)
        #expect(chunkPayload("IDAT", in: result.data) == chunkPayload("IDAT", in: input))
        let exif = try #require(chunkPayload("eXIf", in: result.data))
        #expect(String(data: exif, encoding: .isoLatin1)?.contains("2024:09:10 00:00:00") == true)
    }

    @Test
    func doesNotRewriteWhenDateTimeOriginalExists() throws {
        let input = makePNG(idatPayload: Data([0x00, 0x01, 0x02]))
        let first = try PNGExifMetadata.ensureEXIFDateTime(input, fallbackDate: utcDate(year: 2024, month: 9, day: 10))
        let second = try PNGExifMetadata.ensureEXIFDateTime(first.data, fallbackDate: utcDate(year: 2025, month: 9, day: 10))

        #expect(first.wrote)
        #expect(!second.wrote)
        #expect(second.data == first.data)
    }

    @Test
    func doesNotRewriteWhenIFD0DateTimeExists() throws {
        let input = makePNG(
            idatPayload: Data([0x03, 0x04, 0x05]),
            exifPayload: makeTIFFWithIFD0DateTimeOnly("2023:01:02 03:04:05")
        )

        let result = try PNGExifMetadata.ensureEXIFDateTime(input, fallbackDate: utcDate(year: 2025, month: 9, day: 10))

        #expect(!result.wrote)
        #expect(result.data == input)
    }

    @Test
    func doesNotRewriteWhenDateTimeDigitizedExists() throws {
        let input = makePNG(
            idatPayload: Data([0x06, 0x07, 0x08]),
            exifPayload: makeTIFFWithExifTimeOnly(tag: 0x9004, value: "2023:01:02 03:04:05")
        )

        let result = try PNGExifMetadata.ensureEXIFDateTime(input, fallbackDate: utcDate(year: 2025, month: 9, day: 10))

        #expect(!result.wrote)
        #expect(result.data == input)
    }

    @Test
    func doesNotRewriteWhenPrivateDateTimeStringExists() throws {
        let input = makePNG(
            idatPayload: Data([0x09, 0x0a, 0x0b]),
            exifPayload: makeTIFFWithPrivateDateStringOnly("2022:03:04 05:06:07")
        )

        let result = try PNGExifMetadata.ensureEXIFDateTime(input, fallbackDate: utcDate(year: 2025, month: 9, day: 10))

        #expect(!result.wrote)
        #expect(result.data == input)
    }

    @Test
    func unifiedWriterDispatchesPNG() throws {
        let input = makePNG(idatPayload: Data([0x11, 0x22, 0x33]))
        let result = try ImageEXIFDateTimeWriter().ensureEXIFDateTime(input, fileExtension: "png", fallbackDate: utcDate(year: 2024, month: 9, day: 10))

        #expect(result.wrote)
        #expect(chunkPayload("eXIf", in: result.data) != nil)
    }
}

private func makePNG(idatPayload: Data, exifPayload: Data? = nil) -> Data {
    var data = PNGExifMetadata.signature
    data.append(makePNGChunk(type: "IHDR", payload: Data([
        0x00, 0x00, 0x00, 0x01,
        0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00
    ])))
    if let exifPayload {
        data.append(makePNGChunk(type: "eXIf", payload: exifPayload))
    }
    data.append(makePNGChunk(type: "IDAT", payload: idatPayload))
    data.append(makePNGChunk(type: "IEND", payload: Data()))
    return data
}

private func makeTIFFWithIFD0DateTimeOnly(_ value: String) -> Data {
    var dateBytes = Data(value.utf8)
    dateBytes.append(0)
    let dateOffset: UInt32 = 8 + 2 + 12 + 4

    var data = Data()
    data.append(0x49)
    data.append(0x49)
    appendUInt16LE(42, to: &data)
    appendUInt32LE(8, to: &data)
    appendUInt16LE(1, to: &data)
    appendTIFFEntry(tag: 0x0132, type: 2, count: UInt32(dateBytes.count), valueOrOffset: dateOffset, to: &data)
    appendUInt32LE(0, to: &data)
    data.append(dateBytes)
    return data
}

private func makeTIFFWithExifTimeOnly(tag: UInt16, value: String) -> Data {
    var dateBytes = Data(value.utf8)
    dateBytes.append(0)
    let ifd0EntryCount = 1
    let exifIFDOffset = UInt32(8 + 2 + ifd0EntryCount * 12 + 4)
    let dateOffset = UInt32(Int(exifIFDOffset) + 2 + 12 + 4)

    var data = Data()
    data.append(0x49)
    data.append(0x49)
    appendUInt16LE(42, to: &data)
    appendUInt32LE(8, to: &data)
    appendUInt16LE(UInt16(ifd0EntryCount), to: &data)
    appendTIFFEntry(tag: 0x8769, type: 4, count: 1, valueOrOffset: exifIFDOffset, to: &data)
    appendUInt32LE(0, to: &data)
    appendUInt16LE(1, to: &data)
    appendTIFFEntry(tag: tag, type: 2, count: UInt32(dateBytes.count), valueOrOffset: dateOffset, to: &data)
    appendUInt32LE(0, to: &data)
    data.append(dateBytes)
    return data
}

private func makeTIFFWithPrivateDateStringOnly(_ value: String) -> Data {
    var dateBytes = Data(value.utf8)
    dateBytes.append(0)
    let ifd0EntryCount = 1
    let exifIFDOffset = UInt32(8 + 2 + ifd0EntryCount * 12 + 4)
    let privateValueOffset = UInt32(Int(exifIFDOffset) + 2 + 12 + 4)

    var data = Data()
    data.append(0x49)
    data.append(0x49)
    appendUInt16LE(42, to: &data)
    appendUInt32LE(8, to: &data)
    appendUInt16LE(UInt16(ifd0EntryCount), to: &data)
    appendTIFFEntry(tag: 0x8769, type: 4, count: 1, valueOrOffset: exifIFDOffset, to: &data)
    appendUInt32LE(0, to: &data)
    appendUInt16LE(1, to: &data)
    appendTIFFEntry(tag: 0x927c, type: 7, count: UInt32(dateBytes.count), valueOrOffset: privateValueOffset, to: &data)
    appendUInt32LE(0, to: &data)
    data.append(dateBytes)
    return data
}

private func utcDate(year: Int, month: Int, day: Int) -> Date {
    var components = DateComponents()
    components.calendar = Calendar(identifier: .gregorian)
    components.timeZone = TimeZone(secondsFromGMT: 0)
    components.year = year
    components.month = month
    components.day = day
    components.hour = 0
    components.minute = 0
    components.second = 0
    return components.date!
}

private func chunkPayload(_ type: String, in data: Data) -> Data? {
    var pos = PNGExifMetadata.signature.count
    while pos + 12 <= data.count {
        guard let length = data.uint32(at: pos, littleEndian: false) else { return nil }
        let payloadStart = pos + 8
        let payloadEnd = payloadStart + Int(length)
        let chunkEnd = payloadEnd + 4
        guard chunkEnd <= data.count else { return nil }
        if String(data: data.subdata(in: pos + 4..<pos + 8), encoding: .ascii) == type {
            return data.subdata(in: payloadStart..<payloadEnd)
        }
        pos = chunkEnd
    }
    return nil
}

private func makePNGChunk(type: String, payload: Data) -> Data {
    var data = Data()
    appendUInt32BE(UInt32(payload.count), to: &data)
    let typeData = Data(type.utf8)
    data.append(typeData)
    data.append(payload)
    appendUInt32BE(crc32(typeData + payload), to: &data)
    return data
}

private func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var stored = value.bigEndian
    withUnsafeBytes(of: &stored) { data.append(contentsOf: $0) }
}

private func appendUInt16LE(_ value: UInt16, to data: inout Data) {
    var stored = value.littleEndian
    withUnsafeBytes(of: &stored) { data.append(contentsOf: $0) }
}

private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
    var stored = value.littleEndian
    withUnsafeBytes(of: &stored) { data.append(contentsOf: $0) }
}

private func appendTIFFEntry(tag: UInt16, type: UInt16, count: UInt32, valueOrOffset: UInt32, to data: inout Data) {
    appendUInt16LE(tag, to: &data)
    appendUInt16LE(type, to: &data)
    appendUInt32LE(count, to: &data)
    appendUInt32LE(valueOrOffset, to: &data)
}

private func crc32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xffff_ffff
    for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
            crc = (crc & 1 == 1) ? ((crc >> 1) ^ 0xedb8_8320) : (crc >> 1)
        }
    }
    return crc ^ 0xffff_ffff
}
