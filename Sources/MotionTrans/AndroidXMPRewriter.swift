import Foundation

struct AndroidXMPRewriter {
    struct Result {
        var data: Data
        var changed: Bool
    }

    func removeMotionPhotoClaims(from input: Data) throws -> Result {
        var data = input
        let prefix = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        guard data.count > 4, data[0] == 0xff, data[1] == 0xd8 else {
            return Result(data: input, changed: false)
        }

        var pos = 2
        while pos + 4 <= data.count {
            guard data[pos] == 0xff else { break }
            let marker = data[pos + 1]
            if marker == 0xda || marker == 0xd9 { break }
            guard let length = data.uint16(at: pos + 2, littleEndian: false), length >= 2 else { break }
            let payloadStart = pos + 4
            let payloadEnd = pos + 2 + Int(length)
            guard payloadEnd <= data.count else { break }

            if marker == 0xe1,
               payloadEnd - payloadStart > prefix.count,
               data[payloadStart..<payloadStart + prefix.count].elementsEqual(prefix) {
                let xmpStart = payloadStart + prefix.count
                let xmpRange = xmpStart..<payloadEnd
                let originalXMP = data.subdata(in: xmpRange)
                guard let xml = String(data: originalXMP, encoding: .utf8) else {
                    return Result(data: input, changed: false)
                }
                let rewritten = rewrite(xml)
                guard rewritten != xml else { return Result(data: input, changed: false) }
                var bytes = Data(rewritten.utf8)
                guard bytes.count <= originalXMP.count else {
                    throw AppError.message("rewritten XMP is larger than original packet")
                }
                bytes.append(Data(repeating: 0x20, count: originalXMP.count - bytes.count))
                data.replaceSubrange(xmpRange, with: bytes)
                return Result(data: data, changed: true)
            }
            pos += 2 + Int(length)
        }

        return Result(data: input, changed: false)
    }

    private func rewrite(_ xml: String) -> String {
        var result = xml
        result = removeAttributes(result, namespace: "GCamera", names: [
            "MotionPhoto",
            "MotionPhotoVersion",
            "MotionPhotoPresentationTimestampUs",
            "MicroVideo",
            "MicroVideoVersion",
            "MicroVideoOffset",
            "MicroVideoPresentationTimestampUs"
        ])
        result = removeAttributes(result, namespace: "OpCamera", names: [
            "MotionPhotoPrimaryPresentationTimestampUs",
            "MotionPhotoOwner",
            "OLivePhotoVersion",
            "VideoLength"
        ])
        result = removeMotionPhotoContainerItems(result)
        return result
    }

    private func removeAttributes(_ xml: String, namespace: String, names: [String]) -> String {
        var result = xml
        for name in names {
            let pattern = #"\s+"# + namespace + #":"# + name + #"="[^"]*""#
            result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return result
    }

    private func removeMotionPhotoContainerItems(_ xml: String) -> String {
        let patterns = [
            #"\s*<rdf:li\s+rdf:parseType="Resource">\s*<Container:Item\b(?=[^>]*(Item:Semantic="MotionPhoto"|Item:Mime="video/mp4"))[^>]*/>\s*</rdf:li>"#,
            #"\s*<rdf:li\b[^>]*>\s*<Container:Item\b(?=[^>]*(Item:Semantic="MotionPhoto"|Item:Mime="video/mp4"))[^>]*/>\s*</rdf:li>"#
        ]
        var result = xml
        for pattern in patterns {
            result = result.replacingOccurrences(of: pattern, with: "", options: [.regularExpression])
        }
        return result
    }
}
