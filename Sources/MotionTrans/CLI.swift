import Foundation

enum Command {
    case convert(Config)
    case verify(VerifyConfig)
    case help
}

struct Config {
    var inputs: [URL]
    var output: URL
    var recursive: Bool
    var importToPhotos: Bool
    var albumTitle: String?
    // true 表示 albumTitle 是自动生成的日期基名，需要在导入前追加递增编号（_1/_2…）；
    // 用户用 --album 明确指定时为 false，原样使用不加编号。
    var albumAutoIndex: Bool
    var exportPair: Bool
    var verbose: Bool
    // 当静态图片缺少任何常见 EXIF 时间字段时，按容器能力用文件修改时间回填 EXIF 时间。
    // 默认 true：醒图等相机不写 EXIF 时间，不补的话 Photos.app 会用导入时间，丢失拍摄时刻。
    // 用 --no-file-time-fallback 关闭。
    var fileTimeFallback: Bool
}

struct VerifyConfig {
    var image: URL
    var movie: URL
    var verbose: Bool
}

enum CLI {
    static func parse(_ args: [String]) throws -> Command {
        var values = Array(args.dropFirst())
        guard let first = values.first else { return .help }
        if first == "--help" || first == "-h" { return .help }

        switch first {
        case "convert":
            values.removeFirst()
            return .convert(try parseConvert(values))
        case "verify":
            values.removeFirst()
            return .verify(try parseVerify(values))
        default:
            return .convert(try parseConvert(values))
        }
    }

    private static func parseConvert(_ args: [String]) throws -> Config {
        var inputs: [URL] = []
        var output: URL?
        var recursive = false
        var importToPhotos = false
        var albumTitle: String?
        var exportPair = true
        var verbose = false
        var fileTimeFallback = true

        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-o", "--output":
                index += 1
                guard index < args.count else { throw AppError.message("missing output path") }
                output = URL(fileURLWithPath: args[index])
            case "-r", "--recursive":
                recursive = true
            case "--import":
                importToPhotos = true
            case "--album":
                index += 1
                guard index < args.count else { throw AppError.message("missing album title") }
                albumTitle = args[index]
            case "--export-pair":
                exportPair = true
            case "--no-export-pair":
                exportPair = false
            case "--no-file-time-fallback":
                fileTimeFallback = false
            case "-v", "--verbose":
                verbose = true
            default:
                if arg.hasPrefix("-") { throw AppError.message("unknown option: \(arg)") }
                inputs.append(URL(fileURLWithPath: arg))
            }
            index += 1
        }

        guard let firstInput = inputs.first else { throw AppError.message("missing input path") }
        let resolvedOutput = output ?? defaultOutputDirectory(for: firstInput)
        if !exportPair && !importToPhotos {
            throw AppError.message("nothing to do: enable --export-pair or --import")
        }
        let userAlbum = albumTitle?.isEmpty == false ? albumTitle : nil
        let resolvedAlbum = importToPhotos ? (userAlbum ?? defaultAlbumBase()) : nil
        let albumAutoIndex = importToPhotos && userAlbum == nil
        return Config(inputs: inputs, output: resolvedOutput, recursive: recursive, importToPhotos: importToPhotos, albumTitle: resolvedAlbum, albumAutoIndex: albumAutoIndex, exportPair: exportPair, verbose: verbose, fileTimeFallback: fileTimeFallback)
    }

    // 默认相册的日期基名（MMdd）。实际相册会在导入前追加递增编号，如 motiontrans_0706_1。
    static func defaultAlbumBase(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMdd"
        return "motiontrans_" + formatter.string(from: date)
    }

    private static func defaultOutputDirectory(for input: URL) -> URL {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: input.path, isDirectory: &isDir)
        let sourceFolder = isDir.boolValue ? input : input.deletingLastPathComponent()
        let prefix = sourceFolder.lastPathComponent.isEmpty ? "MotionTrans" : sourceFolder.lastPathComponent
        return sourceFolder
            .deletingLastPathComponent()
            .appendingPathComponent("\(prefix)_LivePhoto", isDirectory: true)
    }

    private static func parseVerify(_ args: [String]) throws -> VerifyConfig {
        var image: URL?
        var movie: URL?
        var verbose = false
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--image":
                index += 1
                guard index < args.count else { throw AppError.message("missing image path") }
                image = URL(fileURLWithPath: args[index])
            case "--movie":
                index += 1
                guard index < args.count else { throw AppError.message("missing movie path") }
                movie = URL(fileURLWithPath: args[index])
            case "-v", "--verbose":
                verbose = true
            default:
                throw AppError.message("unknown verify option: \(args[index])")
            }
            index += 1
        }
        guard let image, let movie else { throw AppError.message("verify requires --image and --movie") }
        return VerifyConfig(image: image, movie: movie, verbose: verbose)
    }

    static let help = """
    MotionTrans

    Usage:
      motiontrans convert <input-file-or-dir> [-o <output-dir>] [--import] [--album <name>] [--export-pair] [-r] [-v]
      motiontrans verify --image <jpg/heic> --movie <mov>

    Defaults:
      --export-pair is enabled.
      --no-export-pair with --import uses a temporary working directory and leaves no output folder.
      --import adds Photos assets to a date-stamped album "motiontrans_MMdd" unless --album is provided.
      Without -o, directory input "6 月 8 日导入" outputs to sibling "6 月 8 日导入_LivePhoto".
      Original input files are never modified.
      EXIF time fields are backfilled from file mtime when no common EXIF time metadata exists (醒图等相机不写时间)。用 --no-file-time-fallback 关闭。
    """
}
