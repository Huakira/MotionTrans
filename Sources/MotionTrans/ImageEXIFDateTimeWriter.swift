import Foundation

struct ImageEXIFDateTimeWriter {
    struct Result {
        var data: Data
        var wrote: Bool
    }

    func ensureEXIFDateTime(_ data: Data, fileExtension: String, fallbackDate: Date) throws -> Result {
        let ext = fileExtension.lowercased()
        if isJPEG(data) || ext == "jpg" || ext == "jpeg" {
            let result = try JPEGAppleMetadata().ensureEXIFDateTime(data, fallbackDate: fallbackDate)
            return Result(data: result.data, wrote: result.wrote)
        }
        if isPNG(data) || ext == "png" {
            let result = try PNGExifMetadata.ensureEXIFDateTime(data, fallbackDate: fallbackDate)
            return Result(data: result.data, wrote: result.wrote)
        }
        if isISOBaseMediaFile(data) || ext == "heic" || ext == "heif" {
            let result = try HEICExifMetadata.ensureEXIFDateTime(data, fallbackDate: fallbackDate)
            return Result(data: result.data, wrote: result.wrote)
        }
        return Result(data: data, wrote: false)
    }

    private func isJPEG(_ data: Data) -> Bool {
        data.count >= 2 && data[0] == 0xff && data[1] == 0xd8
    }

    private func isPNG(_ data: Data) -> Bool {
        data.starts(with: PNGExifMetadata.signature)
    }

    private func isISOBaseMediaFile(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        return data.subdata(in: 4..<8) == Data("ftyp".utf8)
    }
}
