import Foundation

enum AppError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let message): return message
        }
    }
}

struct Logger {
    var verbose: Bool

    func info(_ message: String) {
        print(message)
    }

    func detail(_ message: String) {
        if verbose { print(message) }
    }

    func warn(_ message: String) {
        print("warning: \(message)")
    }
}

extension Data {
    func uint16(at offset: Int, littleEndian: Bool) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        let value = self[offset..<offset + 2].reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
        return littleEndian ? value.byteSwapped : value
    }

    func uint32(at offset: Int, littleEndian: Bool) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        let value = self[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return littleEndian ? value.byteSwapped : value
    }

    mutating func writeUInt16(_ value: UInt16, at offset: Int, littleEndian: Bool) {
        let stored = littleEndian ? value.littleEndian : value.bigEndian
        Swift.withUnsafeBytes(of: stored) { bytes in
            replaceSubrange(offset..<offset + 2, with: bytes)
        }
    }

    mutating func writeUInt32(_ value: UInt32, at offset: Int, littleEndian: Bool) {
        let stored = littleEndian ? value.littleEndian : value.bigEndian
        Swift.withUnsafeBytes(of: stored) { bytes in
            replaceSubrange(offset..<offset + 4, with: bytes)
        }
    }
}

#if os(macOS)
struct Shell {
    static func run(_ launchPath: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        process.waitUntilExit()

        let out = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw AppError.message("\(launchPath) failed: \(err.isEmpty ? out : err)")
        }
        return out
    }

    static func which(_ name: String) -> String? {
        let fm = FileManager.default
        let explicitCandidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
            "/bin/\(name)"
        ]
        for candidate in explicitCandidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }

        let pathValue = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in pathValue.split(separator: ":") {
            let candidate = "\(directory)/\(name)"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }

        guard let path = try? run("/usr/bin/which", [name]).trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return nil
        }
        return path
    }
}
#endif
