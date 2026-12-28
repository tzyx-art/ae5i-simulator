import AppKit
import CoreGraphics
import Foundation

// 用法: swift scripts/bake_icon.swift <source_1536.png> <out_1024.png>
// 将高亮冰蓝车身源图裁成 macOS 圆角方形图标（透明外边距 + 圆角裁切 + 高光描边）。
let args = CommandLine.arguments
guard args.count >= 3 else { fputs("usage: bake_icon.swift <source.png> <out.png>\n", stderr); exit(1) }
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
let inset: CGFloat = 60
let rect = CGRect(x: inset, y: inset, width: S - inset * 2, height: S - inset * 2)
let radius = rect.width * 0.225
let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

// 源图 1536×1536：只取玻璃体内侧蓝底区域，避开源图自带的白边/白角
let cropRect = CGRect(x: 215, y: 205, width: 1130, height: 1130)
guard let cropped = srcCG.cropping(to: cropRect) else { fputs("crop failed\n", stderr); exit(1) }

ctx.interpolationQuality = .high
ctx.saveGState()
ctx.addPath(path)
ctx.clip()
ctx.draw(cropped, in: rect)
// 顶部柔和高光，让图标在 Dock 中更通透
let hl = CGGradient(colorsSpace: cs, colors: [
    CGColor(red: 1, green: 1, blue: 1, alpha: 0.20),
    CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(hl, start: CGPoint(x: S / 2, y: S - inset),
                       end: CGPoint(x: S / 2, y: S * 0.55), options: [])
ctx.restoreGState()

// 细白描边
ctx.addPath(path)
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.42))
ctx.setLineWidth(7)
ctx.strokePath()

guard let outCG = ctx.makeImage() else { exit(1) }
let outRep = NSBitmapImageRep(cgImage: outCG)
guard let png = outRep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: outURL)
print("wrote \(outURL.path)")
