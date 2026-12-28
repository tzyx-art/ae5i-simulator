import AppKit
import Foundation
import QuartzCore

/// 同心圆角阶梯：R_inner = max(0, R_outer - padding)
/// 卡片外圆角 26 / 内缩 10 → 16 的凹槽与控件；胶囊按钮取高度一半。
enum GlassMetric {
    static let cardRadius: CGFloat = 26
    static let innerRadius: CGFloat = 16
    static let controlRadius: CGFloat = 12
    static let pillRadius: CGFloat = 16
    static let hairline: CGFloat = 1
}

/// 物理弹簧参数（解析阻尼弹簧 ω / ζ 映射到 CoreAnimation）
enum GlassSpring {
    static func animate(_ layer: CALayer?, keyPath: String, from: Any, to: Any,
                        omega: Double = 26, zeta: Double = 0.58) {
        guard let layer = layer else { return }
        let s = CASpringAnimation(keyPath: keyPath)
        s.fromValue = from
        s.toValue = to
        s.mass = 1
        s.stiffness = omega * omega
        s.damping = 2 * zeta * omega
        s.initialVelocity = 0
        s.duration = s.settlingDuration
        s.fillMode = .forwards
        s.isRemovedOnCompletion = false
        layer.add(s, forKey: keyPath)
    }
}

/// 扁平氛围底：冷灰白渐变 + 两团极淡暖/冷色雾，只负责给毛玻璃提供可透出的底色。
/// 扁平体系不叠颗粒、暗角与高光——层次全部交给卡片的均匀半透明填充和 1px 边线。
final class AmbientBackgroundView: NSView {
    private let base = CAGradientLayer()
    private let warm = CAGradientLayer()
    private let cool = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = rgb(231, 234, 242).cgColor

        base.colors = [rgb(244, 245, 249).cgColor, rgb(232, 235, 243).cgColor, rgb(223, 227, 238).cgColor]
        base.locations = [0.0, 0.5, 1.0]
        base.startPoint = CGPoint(x: 0.0, y: 1.0)
        base.endPoint = CGPoint(x: 1.0, y: 0.0)
        layer?.addSublayer(base)

        func radial(_ g: CAGradientLayer, _ color: NSColor) {
            g.type = .radial
            g.colors = [color.cgColor, color.withAlphaComponent(0).cgColor]
            g.locations = [0.0, 1.0]
            g.startPoint = CGPoint(x: 0.5, y: 0.5)
            g.endPoint = CGPoint(x: 1.0, y: 1.0)
            layer?.addSublayer(g)
        }
        radial(warm, rgb(255, 142, 106).withAlphaComponent(0.17))
        radial(cool, rgb(98, 140, 255).withAlphaComponent(0.16))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let w = bounds.width, h = bounds.height
        base.frame = bounds
        warm.frame = CGRect(x: -w * 0.26, y: h * 0.04, width: w * 0.95, height: h * 1.0)
        cool.frame = CGRect(x: w * 0.36, y: -h * 0.34, width: w * 1.0, height: h * 1.12)
        CATransaction.commit()
    }
}

/// 待机屏幕底：一块纯深色，不再叠渐变与辉光。
final class ScreenBackdropView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = rgb(18, 20, 28).cgColor
        layer?.cornerRadius = 22
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 翻转坐标视图：用于 NSScrollView 文档视图，方便按顶部向下顺序排版卡片。
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 1px 纯色描边：扁平毛玻璃只留一道均匀细边，不做渐变描边与顶部内反光。
final class GlassRimView: NSView {
    var radius: CGFloat = GlassMetric.cardRadius
    var isDark = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: max(0, radius - 0.5), yRadius: max(0, radius - 0.5))
        (isDark ? NSColor(calibratedWhite: 1, alpha: 0.10) : GlassColor.hairline).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// 扁平毛玻璃卡片：
/// 背景模糊材质（NSVisualEffectView）→ 单层均匀半透明填充 → 1px 纯色描边。
/// 没有渐变釉面、没有投影、没有内高光；靠透明度与边线区分层次。
final class GlassCard: NSView {
    enum Style { case light, dark }

    let contentView: NSView
    private let material = NSView()
    private let fill = NSView()
    private let rim: GlassRimView
    private let radius: CGFloat
    private let style: Style

    init(frame frameRect: NSRect, radius: CGFloat = GlassMetric.cardRadius,
         tint: NSColor? = nil, style: Style = .light) {
        self.radius = radius
        self.style = style

        let inner = NSView(frame: NSRect(origin: .zero, size: frameRect.size))
        inner.autoresizingMask = [.width, .height]
        self.contentView = inner
        self.rim = GlassRimView(frame: NSRect(origin: .zero, size: frameRect.size))
        rim.radius = radius
        rim.isDark = (style == .dark)
        rim.autoresizingMask = [.width, .height]

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        material.frame = bounds
        material.autoresizingMask = [.width, .height]
        material.wantsLayer = true
        material.layer?.cornerRadius = radius
        material.layer?.masksToBounds = true
        addSubview(material)

        // 毛玻璃底：统一使用 NSVisualEffectView（不用带镜面高光的 Liquid Glass 材质，保持扁平）
        let ve = NSVisualEffectView(frame: material.bounds)
        ve.autoresizingMask = [.width, .height]
        ve.material = (style == .dark) ? .hudWindow : .popover
        ve.blendingMode = .withinWindow
        ve.state = .active
        material.addSubview(ve)

        // 单层均匀填充：用子视图而不是 layer，保证稳定压在毛玻璃材质之上
        fill.frame = material.bounds
        fill.autoresizingMask = [.width, .height]
        fill.wantsLayer = true
        fill.layer?.cornerRadius = radius
        fill.layer?.masksToBounds = true
        if style == .dark {
            fill.layer?.backgroundColor = rgb(24, 26, 36).withAlphaComponent(0.92).cgColor
        } else {
            let base = (tint ?? .white).withAlphaComponent(1)
            fill.layer?.backgroundColor = base.withAlphaComponent(0.58).cgColor
        }
        material.addSubview(fill)

        material.addSubview(rim)
        material.addSubview(inner)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        material.frame = bounds
        fill.frame = material.bounds
        rim.frame = material.bounds
    }
}

/// 卡片内的凹槽分组：均匀压深一点的冷灰蓝平涂 + 1px 细边，没有渐变与顶部内阴影。
final class GlassWell: NSView {
    var radius: CGFloat = GlassMetric.innerRadius

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        NSColor(calibratedRed: 0.45, green: 0.52, blue: 0.68, alpha: 0.10).setFill()
        path.fill()
        GlassColor.hairline.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// 扁平胶囊按钮：
/// .primary 纯色珊瑚主操作 / .secondary 单层半透明白 / .quiet 轻量透明；均带 SF Symbol 与悬停、按压反馈。
final class ClosureButton: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    enum Kind { case primary, secondary, quiet }

    var onClick: (() -> Void)?
    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.46
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    private let kind: Kind
    private let titleText: String
    private let symbolName: String?
    private let fontSize: CGFloat
    private var hovering = false
    private var pressed = false
    private var pressedInside = false
    private var tracking: NSTrackingArea?

    init(title: String, symbol: String? = nil, kind: Kind = .secondary,
         fontSize: CGFloat = 12, onClick: @escaping () -> Void) {
        self.kind = kind
        self.titleText = title
        self.symbolName = symbol
        self.fontSize = fontSize
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        pressedInside = true
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, pressed else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if inside != pressedInside {
            pressedInside = inside
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, pressed else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        pressedInside = false
        needsDisplay = true
        if inside { onClick?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let r = bounds.insetBy(dx: 0, dy: 0)
        let radius = min(bounds.height / 2, GlassMetric.pillRadius)
        let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)

        let contentAlpha: CGFloat = isEnabled ? 1.0 : 0.9
        switch kind {
        case .primary:
            // 纯色珊瑚：无渐变、无投影
            let fill: NSColor = pressed ? rgb(224, 68, 58)
                : (hovering ? rgb(255, 116, 98) : rgb(250, 98, 82))
            cg.saveGState()
            cg.addPath(path)
            cg.setFillColor(fill.cgColor)
            cg.fillPath()
            cg.restoreGState()
            cg.saveGState()
            cg.addPath(path)
            cg.setLineWidth(1)
            cg.setStrokeColor(NSColor(calibratedWhite: 1, alpha: 0.18).cgColor)
            cg.strokePath()
            cg.restoreGState()

        case .secondary:
            // 单层半透明白：悬停提亮、按下压暗
            let fill: NSColor = pressed ? NSColor(calibratedWhite: 1, alpha: 0.44)
                : (hovering ? NSColor(calibratedWhite: 1, alpha: 0.86)
                            : NSColor(calibratedWhite: 1, alpha: 0.64))
            cg.saveGState()
            cg.addPath(path)
            cg.setFillColor(fill.cgColor)
            cg.fillPath()
            cg.restoreGState()
            cg.saveGState()
            cg.addPath(path)
            cg.setLineWidth(1)
            cg.setStrokeColor((hovering && !pressed ? NSColor(calibratedWhite: 1, alpha: 0.80) : GlassColor.hairlineStrong).cgColor)
            cg.strokePath()
            cg.restoreGState()

        case .quiet:
            if hovering || pressed {
                let a: CGFloat = pressed ? 0.28 : 0.16
                cg.saveGState()
                cg.addPath(path)
                cg.setFillColor(NSColor(calibratedWhite: 1, alpha: a).cgColor)
                cg.fillPath()
                cg.restoreGState()
            }
        }

        // 内容：图标 + 标题居中
        let textColor: NSColor
        let iconColor: NSColor
        switch kind {
        case .primary:
            textColor = NSColor(calibratedWhite: 1, alpha: contentAlpha)
            iconColor = NSColor(calibratedWhite: 1, alpha: contentAlpha * 0.96)
        case .secondary:
            textColor = GlassColor.ink.withAlphaComponent(contentAlpha)
            iconColor = GlassColor.ink2.withAlphaComponent(contentAlpha)
        case .quiet:
            textColor = GlassColor.ink2.withAlphaComponent(contentAlpha)
            iconColor = GlassColor.ink3.withAlphaComponent(contentAlpha)
        }
        let weight: NSFont.Weight = kind == .primary ? .semibold : .medium
        let attrs: [NSAttributedString.Key: Any] = [
            .font: glassFont(fontSize, weight),
            .foregroundColor: textColor
        ]
        let text = NSAttributedString(string: titleText, attributes: attrs)
        let textSize = text.size()
        var icon: NSImage?
        if let sn = symbolName {
            icon = GlassSymbol.image(sn, pointSize: fontSize + 0.6, weight: .semibold)?.tinted(iconColor)
        }
        let iconW = icon?.size.width ?? 0
        let gap: CGFloat = (icon != nil && !titleText.isEmpty) ? 5 : 0
        let total = iconW + gap + textSize.width
        var x = (bounds.width - total) / 2
        let dy: CGFloat = pressed ? -0.5 : 0
        if let ic = icon {
            let ir = NSRect(x: x, y: (bounds.height - ic.size.height) / 2 + dy - 0.5,
                            width: ic.size.width, height: ic.size.height)
            ic.draw(in: ir, from: .zero, operation: .sourceOver, fraction: contentAlpha)
            x += ic.size.width + gap
        }
        if !titleText.isEmpty {
            text.draw(at: NSPoint(x: x, y: (bounds.height - textSize.height) / 2 + dy + 0.5))
        }
    }
}

func glassAttrLabel(_ attr: NSAttributedString, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                    align: NSTextAlignment = .left) -> NSTextField {
    let l = NSTextField(labelWithAttributedString: attr)
    l.frame = NSRect(x: x, y: y, width: w, height: h)
    l.alignment = align
    l.lineBreakMode = .byTruncatingTail
    l.maximumNumberOfLines = 1
    l.isSelectable = false
    l.drawsBackground = false
    l.isBezeled = false
    l.isEditable = false
    return l
}

func glassLabel(_ s: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                font: NSFont, color: NSColor = GlassColor.ink, align: NSTextAlignment = .left,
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

/// 可滚动运行日志视图：禁用“拖动窗口”抢占，让鼠标滚轮/拖选始终作用于日志。
final class ConsoleScrollView: NSScrollView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class ConsoleTextView: NSTextView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
