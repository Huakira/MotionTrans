import Foundation
import Testing
@testable import MotionTrans

struct JPEGAppleMetadataTests {
    @Test
    func expandsSmallExistingMakerNoteWithoutChangingScanData() throws {
        let stub = Data("Apple iOS\0".utf8)
        let input = makeJPEGWithExif(makerNote: stub, dateTimeOriginal: "2026:12:06 12:34:56")
        let identifier = "12345678-1234-1234-1234-1234567890AB"
        let metadata = JPEGAppleMetadata()

        let result = try metadata.addContentIdentifier(identifier, to: input)

        #expect(result.scanPreserved)
        #expect(metadata.readContentIdentifier(from: result.data) == identifier)
        let dateResult = try metadata.ensureEXIFDateTime(result.data, fallbackDate: Date(timeIntervalSince1970: 0))
        #expect(!dateResult.wrote)
    }

    @Test
    func relocatesInlineSmallMakerNoteWithoutChangingScanData() throws {
        let inlineStub = Data([0x41, 0x42, 0x43, 0x44])
        let input = makeJPEGWithExif(makerNote: inlineStub, dateTimeOriginal: "2026:12:06 12:34:56")
        let identifier = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        let metadata = JPEGAppleMetadata()

        let result = try metadata.addContentIdentifier(identifier, to: input)

        #expect(result.scanPreserved)
        #expect(metadata.readContentIdentifier(from: result.data) == identifier)
    }

    @Test
    func overwritesLargeExistingMakerNoteInPlace() throws {
        let largeStub = Data(repeating: 0x55, count: 120)
        let input = makeJPEGWithExif(makerNote: largeStub)
        let identifier = "11111111-2222-3333-4444-555555555555"
        let metadata = JPEGAppleMetadata()

        let result = try metadata.addContentIdentifier(identifier, to: input)

        #expect(result.scanPreserved)
        #expect(result.data.count == input.count)
        #expect(metadata.readContentIdentifier(from: result.data) == identifier)
    }

    @Test
    func insertsMakerNoteWhenAbsent() throws {
        let input = makeJPEGWithExif(makerNote: nil, dateTimeOriginal: "2026:12:06 12:34:56")
        let identifier = "99999999-8888-7777-6666-555555555555"
        let metadata = JPEGAppleMetadata()

        let result = try metadata.addContentIdentifier(identifier, to: input)

        #expect(result.scanPreserved)
        #expect(metadata.readContentIdentifier(from: result.data) == identifier)
    }

    @Test
    func throwsWhenExpandingMakerNoteExceedsAPP1Limit() throws {
        let stub = Data("Apple iOS\0".utf8)
        let padding = Data(repeating: 0x00, count: 65_420)
        let input = makeJPEGWithExif(makerNote: stub, extraTrailingPadding: padding)
        let metadata = JPEGAppleMetadata()

        #expect(throws: Error.self) {
            _ = try metadata.addContentIdentifier("12345678-1234-1234-1234-1234567890AB", to: input)
        }
    }
}

private func makeJPEGWithExif(
    makerNote: Data?,
    dateTimeOriginal: String? = nil,
    extraTrailingPadding: Data = Data()
) -> Data {
    let tiff = makeTIFF(makerNote: makerNote, dateTimeOriginal: dateTimeOriginal) + extraTrailingPadding
    let app1Payload = Data("Exif\0\0".utf8) + tiff
    var jpeg = Data([0xff, 0xd8])
    jpeg.append(contentsOf: [0xff, 0xe1])
    var segLen = UInt16(app1Payload.count + 2).bigEndian
    withUnsafeBytes(of: &segLen) { jpeg.append(contentsOf: $0) }
    jpeg.append(app1Payload)
    // Minimal SOS + scan bytes + EOI
    jpeg.append(contentsOf: [0xff, 0xda, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3f, 0x00, 0x12, 0x34, 0x56, 0x78, 0xff, 0xd9])
    return jpeg
}

private func makeTIFF(makerNote: Data?, dateTimeOriginal: String?) -> Data {
    var exifEntries: [(tag: UInt16, type: UInt16, count: UInt32, data: Data)] = []
    if let dateTimeOriginal {
        exifEntries.append((0x9003, 2, UInt32(dateTimeOriginal.utf8.count + 1), Data(dateTimeOriginal.utf8) + Data([0])))
    }
    if let makerNote {
        exifEntries.append((0x927c, 7, UInt32(makerNote.count), makerNote))
    }

    let ifd0Offset = 8
    let ifd0Size = 2 + 12 + 4
    let exifIFDOffset = ifd0Offset + ifd0Size
    let exifIFDSize = 2 + exifEntries.count * 12 + 4
    var dataAreaOffset = exifIFDOffset + exifIFDSize

    var tiff = Data([0x49, 0x49])
    appendUInt16LE(42, to: &tiff)
    appendUInt32LE(UInt32(ifd0Offset), to: &tiff)

    appendUInt16LE(1, to: &tiff)
    appendTIFFEntry(tag: 0x8769, type: 4, count: 1, valueOrOffset: UInt32(exifIFDOffset), to: &tiff)
    appendUInt32LE(0, to: &tiff)

    var extraData = Data()
    appendUInt16LE(UInt16(exifEntries.count), to: &tiff)
    for entry in exifEntries {
        let valueOrOffset: UInt32
        if entry.data.count <= 4 {
            var padded = entry.data
            while padded.count < 4 { padded.append(0) }
            valueOrOffset = padded.uint32(at: 0, littleEndian: true) ?? 0
        } else {
            valueOrOffset = UInt32(dataAreaOffset)
            extraData.append(entry.data)
            dataAreaOffset += entry.data.count
        }
        appendTIFFEntry(tag: entry.tag, type: entry.type, count: entry.count, valueOrOffset: valueOrOffset, to: &tiff)
    }
    appendUInt32LE(0, to: &tiff)
    tiff.append(extraData)
    return tiff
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
