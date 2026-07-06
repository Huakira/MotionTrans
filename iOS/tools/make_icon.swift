import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let s = CGFloat(size)
let cs = CGColorSpaceCreateDeviceRGB()

// 无 alpha 的位图上下文（App 图标不允许透明通道）
guard let ctx = CGContext(
    data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
    space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
) else { fatalError("no context") }

// 对角渐变底（蓝 → 紫）
let colors = [
    CGColor(red: 0.23, green: 0.51, blue: 0.96, alpha: 1),
    CGColor(red: 0.55, green: 0.36, blue: 0.96, alpha: 1)
] as CFArray
let gradient = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])

let cx = s / 2, cy = s / 2
let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

// 白色圆环
ctx.setStrokeColor(white)
ctx.setLineWidth(48)
let r: CGFloat = 300
ctx.strokeEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))

// 播放三角（指向右侧，居中）
ctx.setFillColor(white)
let t: CGFloat = 150
ctx.beginPath()
ctx.move(to: CGPoint(x: cx - t * 0.5, y: cy - t * 0.85))
ctx.addLine(to: CGPoint(x: cx - t * 0.5, y: cy + t * 0.85))
ctx.addLine(to: CGPoint(x: cx + t * 0.95, y: cy))
ctx.closePath()
ctx.fillPath()

guard let img = ctx.makeImage() else { fatalError("no image") }
let url = URL(fileURLWithPath: output) as CFURL
guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else {
    fatalError("no destination")
}
CGImageDestinationAddImage(dest, img, nil)
CGImageDestinationFinalize(dest)
print("wrote \(output)")
