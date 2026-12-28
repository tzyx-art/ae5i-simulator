import AppKit
import CoreGraphics
import Foundation

// 用法: swift scripts/make_icon.swift <scooter_bg.png> <out.png>
let args = CommandLine.arguments
guard args.count >= 3 else { fputs("usage: make_icon.swift <source.png> <out.png>\n", stderr); exit(1) }
let srcURL = URL(fileURLWithPath: args[1])
let outURL = URL(fileURLWithPath: args[2])
guard let srcData = try? Data(contentsOf: srcURL),
      let srcRep = NSBitmapImageRep(data: srcData),
      let srcCG = srcRep.cgImage else { fputs("cannot load source image\n", stderr); exit(1) }

let size = 1024
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                          space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
let S = CGFloat(size)
// 圆角方形底板（macOS 图标留出透明外边距）
let inset: CGFloat = 56
let rect = CGRect(x: inset, y: inset, width: S - inset * 2, height: S - inset * 2)
let radius = rect.width * 0.225
let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

ctx.saveGState()
ctx.addPath(path)
ctx.clip()
// 深蓝渐变背景
let grad = CGGradient(colorsSpace: cs, colors: [
    CGColor(red: 0.02, green: 0.06, blue: 0.12, alpha: 1),
    CGColor(red: 0.04, green: 0.14, blue: 0.24, alpha: 1)
] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: S), end: CGPoint(x: S, y: 0), options: [])

// 从 zlink-ui 冰蓝车设置背景裁出 2D 车区域（原图 1024x600）
let crop = CGRect(x: 640, y: 184, width: 384, height: 384)
guard let scooter = srcCG.cropping(to: crop) else { fputs("crop failed\n", stderr); exit(1) }
ctx.interpolationQuality = .high
ctx.draw(scooter, in: rect)
ctx.restoreGState()

// 外描边，避免暗色图标在深色 Dock 背景上融入
ctx.addPath(path)
ctx.setStrokeColor(CGColor(red: 0.55, green: 0.85, blue: 1.0, alpha: 0.30))
ctx.setLineWidth(8)
ctx.strokePath()

guard let outCG = ctx.makeImage() else { exit(1) }
let outRep = NSBitmapImageRep(cgImage: outCG)
guard let png = outRep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: outURL)
print("wrote \(outURL.path)")
