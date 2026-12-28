import AppKit
import CoreGraphics
import Foundation

// 用法: swift scripts/draw_icon.swift <out_1024.png>
// 程序化绘制 AE5i 应用图标：深色玻璃仪表盘 + 珊瑚色弧形量程 + 白色指针 + AE5i 字标。

let args = CommandLine.arguments
let outPath = args.count > 1 ? args[1] : "AppIcon.png"
let size: CGFloat = 1024
let cs = CGColorSpaceCreateDeviceRGB()

guard let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8,
                          bytesPerRow: 0, space: cs,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    fputs("context failed\n", stderr); exit(1)
}

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    return CGColor(red: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
}
func rad(_ deg: CGFloat) -> CGFloat { deg * .pi / 180.0 }
func roundedFont(_ pt: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    let base = NSFont.systemFont(ofSize: pt, weight: weight)
    if let d = base.fontDescriptor.withDesign(.rounded) { return NSFont(descriptor: d, size: pt) ?? base }
    return base
}

// ---- 图标底板：macOS 圆角方形，四周留透明边距 ----
let inset: CGFloat = 62
let tile = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let tileRadius = tile.width * 0.225
let tilePath = CGPath(roundedRect: tile, cornerWidth: tileRadius, cornerHeight: tileRadius, transform: nil)

// 底板落影
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: color(0, 0, 0, 0.45))
ctx.addPath(tilePath)
ctx.setFillColor(color(8, 9, 14))
ctx.fillPath()
ctx.restoreGState()

// 底板内部
ctx.saveGState()
ctx.addPath(tilePath)
ctx.clip()

// 深色竖向渐变：顶部偏蓝灰、底部近黑
if let g = CGGradient(colorsSpace: cs,
                      colors: [color(46, 50, 70), color(21, 23, 34), color(9, 10, 16)] as CFArray,
                      locations: [0, 0.48, 1]) {
    ctx.drawLinearGradient(g, start: CGPoint(x: 512, y: tile.maxY), end: CGPoint(x: 512, y: tile.minY), options: [])
}

// 氛围光：中央偏暖珊瑚、右上冷蓝、左下暖橙
func radialGlow(center: CGPoint, radius: CGFloat, color c: CGColor) {
    guard let g = CGGradient(colorsSpace: cs, colors: [c, c.copy(alpha: 0)!] as CFArray, locations: [0, 1]) else { return }
    ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
}
radialGlow(center: CGPoint(x: 512, y: 560), radius: 540, color: color(255, 104, 72, 0.30))
radialGlow(center: CGPoint(x: 810, y: 880), radius: 430, color: color(80, 132, 255, 0.20))
radialGlow(center: CGPoint(x: 190, y: 210), radius: 400, color: color(255, 152, 92, 0.12))

// 顶部斜向玻璃高光
if let g = CGGradient(colorsSpace: cs, colors: [color(255, 255, 255, 0.11), color(255, 255, 255, 0)] as CFArray,
                      locations: [0, 1]) {
    ctx.drawLinearGradient(g, start: CGPoint(x: tile.minX, y: tile.maxY),
                           end: CGPoint(x: tile.midX, y: tile.midY), options: [.drawsBeforeStartLocation])
}

// ---- 仪表盘 ----
let gc = CGPoint(x: 512, y: 572)
let R: CGFloat = 252
let lineW: CGFloat = 44
let startDeg: CGFloat = 204
let endDeg: CGFloat = -24
func arcPoint(_ deg: CGFloat, _ radius: CGFloat) -> CGPoint {
    return CGPoint(x: gc.x + radius * cos(rad(deg)), y: gc.y + radius * sin(rad(deg)))
}

// 外圈刻度
for k in 0...12 {
    let deg = startDeg + (endDeg - startDeg) * CGFloat(k) / 12.0
    let major = k % 3 == 0
    ctx.setLineCap(.round)
    ctx.setLineWidth(major ? 9 : 5)
    ctx.setStrokeColor(major ? color(255, 255, 255, 0.55) : color(255, 255, 255, 0.24))
    ctx.move(to: arcPoint(deg, major ? 318 : 326))
    ctx.addLine(to: arcPoint(deg, major ? 346 : 340))
    ctx.strokePath()
}

// 底环
ctx.setLineCap(.round)
ctx.setLineWidth(lineW)
ctx.addArc(center: gc, radius: R, startAngle: rad(startDeg), endAngle: rad(endDeg), clockwise: true)
ctx.setStrokeColor(color(255, 255, 255, 0.10))
ctx.strokePath()

// 进度弧（约 68%）
let progress: CGFloat = 0.68
let progDeg = startDeg + (endDeg - startDeg) * progress
let progArc = CGMutablePath()
progArc.addArc(center: gc, radius: R, startAngle: rad(startDeg), endAngle: rad(progDeg), clockwise: true)
let progStroke = progArc.copy(strokingWithWidth: lineW, lineCap: .round, lineJoin: .round, miterLimit: 10)

// 珊瑚色泛光
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 34, color: color(255, 84, 62, 0.60))
ctx.addPath(progStroke)
ctx.setFillColor(color(255, 96, 76, 0.92))
ctx.fillPath()
ctx.restoreGState()

// 渐变填充进度弧
ctx.saveGState()
ctx.addPath(progStroke)
ctx.clip()
if let g = CGGradient(colorsSpace: cs,
                      colors: [color(255, 176, 112), color(255, 116, 86), color(240, 56, 62)] as CFArray,
                      locations: [0, 0.55, 1]) {
    ctx.drawLinearGradient(g, start: arcPoint(startDeg, R), end: arcPoint(progDeg, R),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
ctx.restoreGState()

// 指针
let tip = arcPoint(progDeg, R)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: color(0, 0, 0, 0.5))
ctx.setStrokeColor(color(255, 255, 255, 0.96))
ctx.setLineWidth(10)
ctx.setLineCap(.round)
ctx.move(to: CGPoint(x: gc.x + cos(rad(progDeg)) * 18, y: gc.y + sin(rad(progDeg)) * 18))
ctx.addLine(to: CPGPointShrink(gc, tip, 26))
ctx.strokePath()
ctx.restoreGState()

// 圆弧端点圆钮（白环 + 珊瑚芯）
let knobR: CGFloat = 31
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 12, color: color(0, 0, 0, 0.42))
ctx.setFillColor(color(255, 255, 255, 1))
ctx.fillEllipse(in: CGRect(x: tip.x - knobR, y: tip.y - knobR, width: knobR * 2, height: knobR * 2))
ctx.restoreGState()
if let g = CGGradient(colorsSpace: cs, colors: [color(255, 255, 255), color(232, 235, 242)] as CFArray, locations: [0, 1]) {
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: tip.x - knobR, y: tip.y - knobR, width: knobR * 2, height: knobR * 2))
    ctx.clip()
    ctx.drawLinearGradient(g, start: CGPoint(x: tip.x, y: tip.y + knobR), end: CGPoint(x: tip.x, y: tip.y - knobR), options: [])
    ctx.restoreGState()
}
let innerKnob: CGFloat = 12
ctx.setFillColor(color(250, 88, 72))
ctx.fillEllipse(in: CGRect(x: tip.x - innerKnob, y: tip.y - innerKnob, width: innerKnob * 2, height: innerKnob * 2))

// 中心轴心
let hubR: CGFloat = 27
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 10, color: color(0, 0, 0, 0.4))
ctx.setFillColor(color(255, 255, 255, 1))
ctx.fillEllipse(in: CGRect(x: gc.x - hubR, y: gc.y - hubR, width: hubR * 2, height: hubR * 2))
ctx.restoreGState()
if let g = CGGradient(colorsSpace: cs, colors: [color(255, 255, 255), color(226, 230, 240)] as CFArray, locations: [0, 1]) {
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: gc.x - hubR, y: gc.y - hubR, width: hubR * 2, height: hubR * 2))
    ctx.clip()
    ctx.drawLinearGradient(g, start: CGPoint(x: gc.x, y: gc.y + hubR), end: CGPoint(x: gc.x, y: gc.y - hubR), options: [])
    ctx.restoreGState()
}
ctx.setFillColor(color(250, 88, 72))
ctx.fillEllipse(in: CGRect(x: gc.x - 9, y: gc.y - 9, width: 18, height: 18))

// ---- 字标 ----
let nsctx = NSGraphicsContext(cgContext: ctx, flipped: false)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = nsctx

let title = NSAttributedString(string: "AE5i", attributes: [
    .font: roundedFont(152, .heavy),
    .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.97),
    .kern: -3
])
let ts = title.size()
title.draw(at: CGPoint(x: 512 - ts.width / 2, y: 236))

let caption = NSAttributedString(string: "DASHBOARD · SIMULATOR", attributes: [
    .font: NSFont.systemFont(ofSize: 25, weight: .semibold),
    .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.42),
    .kern: 5.5
])
let csSize = caption.size()
caption.draw(at: CGPoint(x: 512 - csSize.width / 2, y: 156))

NSGraphicsContext.restoreGraphicsState()

// 顶部高光描边
ctx.addPath(tilePath)
ctx.setLineWidth(4)
ctx.setStrokeColor(color(255, 255, 255, 0.20))
ctx.strokePath()

// 结束底板裁切
ctx.restoreGState()

func CPGPointShrink(_ a: CGPoint, _ b: CGPoint, _ by: CGFloat) -> CGPoint {
    let dx = b.x - a.x, dy = b.y - a.y
    let len = max(1, sqrt(dx * dx + dy * dy))
    return CGPoint(x: b.x - dx / len * by, y: b.y - dy / len * by)
}

guard let cgImage = ctx.makeImage() else { fputs("makeImage failed\n", stderr); exit(1) }
let rep = NSBitmapImageRep(cgImage: cgImage)
guard let png = rep.representation(using: .png, properties: [:]) else { fputs("png encode failed\n", stderr); exit(1) }
try png.write(to: URL(fileURLWithPath: outPath))
print("wrote \(outPath)")
