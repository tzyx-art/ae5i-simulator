import AppKit
import Foundation

/// SF Symbols 取图：按候选名依次尝试，找不到返回 nil（不崩溃、不空白占位）。
enum GlassSymbol {
    static func image(_ names: [String], pointSize: CGFloat, weight: NSFont.Weight = .semibold) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        for name in names {
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
                return img.withSymbolConfiguration(cfg) ?? img
            }
        }
        return nil
    }

    static func image(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .semibold) -> NSImage? {
        return image([name], pointSize: pointSize, weight: weight)
    }
}

extension NSImage {
    /// 把模板图染成指定颜色（自绘按钮 / 图标徽章用）。
    func tinted(_ color: NSColor) -> NSImage {
        let out = NSImage(size: size, flipped: false) { rect in
            color.setFill()
            rect.fill()
            self.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1.0)
            return true
        }
        out.isTemplate = false
        return out
    }
}

/// 轻量图标视图：单一 SF Symbol，居中绘制，无背景。
final class GlyphView: NSView {
    var symbolName: String { didSet { needsDisplay = true } }
    var tint: NSColor { didSet { needsDisplay = true } }
    var pointSize: CGFloat { didSet { needsDisplay = true } }
    var weight: NSFont.Weight { didSet { needsDisplay = true } }

    init(symbol: String, tint: NSColor = GlassColor.ink2, pointSize: CGFloat = 12,
         weight: NSFont.Weight = .semibold) {
        self.symbolName = symbol
        self.tint = tint
        self.pointSize = pointSize
        self.weight = weight
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard let img = GlassSymbol.image(symbolName, pointSize: pointSize, weight: weight) else { return }
        let ti = img.tinted(tint)
        let s = img.size
        let r = NSRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2,
                       width: s.width, height: s.height)
        ti.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
}

/// 圆角方形图标徽章：淡色底 + 同色符号，仪表卡片 / 分组标题的统一视觉锚点。
final class IconTileView: NSView {
    var symbolName: String { didSet { needsDisplay = true } }
    var tint: NSColor { didSet { needsDisplay = true } }
    var pointSize: CGFloat { didSet { needsDisplay = true } }

    init(symbol: String, tint: NSColor, pointSize: CGFloat = 12) {
        self.symbolName = symbol
        self.tint = tint
        self.pointSize = pointSize
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        let radius = r.width * 0.30
        let path = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        // 扁平：单色淡底，无渐变无描边
        tint.withAlphaComponent(0.16).setFill()
        path.fill()

        guard let img = GlassSymbol.image(symbolName, pointSize: pointSize, weight: .semibold) else { return }
        let ti = img.tinted(tint)
        let s = img.size
        let rect = NSRect(x: (r.width - s.width) / 2, y: (r.height - s.height) / 2, width: s.width, height: s.height)
        ti.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
}

/// 品牌标志：纯色珊瑚圆角方块 + 白色仪表指针符号（扁平，无渐变无投影）。
final class LogoView: NSView {
    var size: CGFloat = 34
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: bounds.width * 0.30, yRadius: bounds.width * 0.30)
        // 纯色珊瑚，无渐变、无高光、无投影
        GlassColor.coral.setFill()
        path.fill()

        guard let img = GlassSymbol.image("gauge.with.dots.needle.67percent", pointSize: bounds.width * 0.46, weight: .bold) else { return }
        let ti = img.tinted(NSColor(calibratedWhite: 1, alpha: 0.96))
        let s = img.size
        let rect = NSRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
        ti.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
}

/// 小圆点（状态指示）。
final class DotView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5)).fill()
    }
}

/// 胶囊状态条：绿点/珊瑚点 + 说明文字。
final class StatusChipView: NSView {
    private let dot: DotView
    private let label: NSTextField
    init(title: String, dotColor: NSColor, fontSize: CGFloat = 10.5) {
        dot = DotView(color: dotColor)
        label = NSTextField(labelWithString: title)
        label.font = glassFont(fontSize, .medium)
        label.textColor = GlassColor.ink2
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        super.init(frame: .zero)
        addSubview(dot)
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NSColor(calibratedWhite: 1, alpha: 0.46).setFill()
        path.fill()
        GlassColor.hairline.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        dot.frame = NSRect(x: 12, y: (h - 7) / 2, width: 7, height: 7)
        label.frame = NSRect(x: 25, y: (h - 14) / 2 - 0.5, width: bounds.width - 37, height: 15)
    }
}
