import AppKit
import Foundation
import QuartzCore

/// 深色夜间氛围背景：静态渐变 + 柔和光晕，仅绘制一次，避免每帧重算（Host 软件本身性能优先）。
final class AmbientBackgroundView: NSView {
    private let gradient = CAGradientLayer()
    private let blueGlow = CAGradientLayer()
    private let tealGlow = CAGradientLayer()
    private let purpleGlow = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = rgb(7, 11, 20).cgColor
        gradient.colors = [rgb(7, 11, 20).cgColor, rgb(13, 20, 36).cgColor, rgb(9, 14, 26).cgColor]
        gradient.locations = [0.0, 0.55, 1.0]
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        layer?.addSublayer(gradient)

        func configureGlow(_ g: CAGradientLayer, color: NSColor) {
            g.type = .radial
            g.colors = [color.cgColor, color.withAlphaComponent(0).cgColor]
            g.locations = [0.0, 1.0]
            g.startPoint = CGPoint(x: 0.5, y: 0.5)
            g.endPoint = CGPoint(x: 1.0, y: 1.0)
            layer?.addSublayer(g)
        }
        configureGlow(blueGlow, color: NSColor(calibratedRed: 0.15, green: 0.35, blue: 0.95, alpha: 0.34))
        configureGlow(tealGlow, color: NSColor(calibratedRed: 0.04, green: 0.65, blue: 0.72, alpha: 0.20))
        configureGlow(purpleGlow, color: NSColor(calibratedRed: 0.45, green: 0.22, blue: 0.85, alpha: 0.20))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        let w = bounds.width, h = bounds.height
        blueGlow.frame = CGRect(x: -w * 0.18, y: h * 0.42, width: w * 0.75, height: h * 0.75)
        tealGlow.frame = CGRect(x: w * 0.58, y: -h * 0.22, width: w * 0.62, height: h * 0.72)
        purpleGlow.frame = CGRect(x: w * 0.55, y: h * 0.55, width: w * 0.55, height: h * 0.55)
        CATransaction.commit()
    }
}

/// 翻转坐标视图：用于 NSScrollView 文档视图，方便按顶部向下顺序排版卡片。
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Liquid Glass 卡片容器：macOS 26+ 使用系统 NSGlassEffectView，旧系统回退为半透明毛玻璃卡片。
final class GlassCard: NSView {
    let contentView: NSView
    private var glassView: NSView?

    init(frame frameRect: NSRect, radius: CGFloat = 20, tint: NSColor? = nil) {
        if #available(macOS 26.0, *) {
            let inner = NSView(frame: NSRect(origin: .zero, size: frameRect.size))
            inner.autoresizingMask = [.width, .height]
            let g = NSGlassEffectView(frame: NSRect(origin: .zero, size: frameRect.size))
            g.autoresizingMask = [.width, .height]
            g.cornerRadius = radius
            g.style = .regular
            if let tint = tint { g.tintColor = tint }
            g.contentView = inner
            contentView = inner
            super.init(frame: frameRect)
            addSubview(g)
            glassView = g
        } else {
            let inner = NSView(frame: NSRect(origin: .zero, size: frameRect.size))
            inner.autoresizingMask = [.width, .height]
            contentView = inner
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.cornerRadius = radius
            layer?.backgroundColor = NSColor(calibratedRed: 0.10, green: 0.14, blue: 0.22, alpha: 0.72).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.12).cgColor
            addSubview(inner)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 点击回调按钮（系统 Liquid Glass 按钮样式，macOS 26+ 自动启用 .glass bezel）。
final class ClosureButton: NSButton {
    var onClick: (() -> Void)?

    convenience init(title: String, primary: Bool = false, fontSize: CGFloat = 12.5,
                     onClick: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        self.onClick = onClick
        self.target = self
        self.action = #selector(fire)
        self.isBordered = true
        self.focusRingType = .none
        self.font = NSFont.systemFont(ofSize: fontSize, weight: primary ? .semibold : .medium)
        if #available(macOS 26.0, *) {
            self.bezelStyle = .glass
        } else {
            self.bezelStyle = .rounded
        }
        if primary {
            self.contentTintColor = rgb(94, 234, 212)
        }
        // 深色背景下 .glass bezel 本身很淡：补一层半透明圆角底与描边，保证按钮轮廓清晰可辨。
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.backgroundColor = (primary
            ? NSColor(calibratedRed: 0.05, green: 0.46, blue: 0.38, alpha: 0.62)
            : NSColor(calibratedWhite: 1.0, alpha: 0.10)).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.20).cgColor
    }

    override var acceptsFirstResponder: Bool { false }

    @objc private func fire() { onClick?() }
}

func glassLabel(_ s: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                font: NSFont, color: NSColor = .white, align: NSTextAlignment = .left,
                lines: Int = 1) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.frame = NSRect(x: x, y: y, width: w, height: h)
    l.font = font
    l.textColor = color
    l.alignment = align
    l.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
    l.maximumNumberOfLines = lines
    l.isSelectable = false
    l.drawsBackground = false
    l.isBezeled = false
    l.isEditable = false
    return l
}
