import AppKit
import Foundation
import QuartzCore

/// 扁平玻璃键：单层半透明白色平涂 + 1px 描边，无渐变、无键唇、无投影；
/// 图标承担分类色，按下时整键染成该分类色的淡色，点亮时整键填充分类色。
/// 窄键为"图标在上、文字在下"；宽键（刹车条等）自动改为横向排布。
/// 保留按下 / 松开双回调（onDown / onUp）与点亮状态（setOn）。
final class PadButton: NSView {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?

    private let titleText: String
    private let symbolName: String
    private let accentColor: NSColor
    private let titleFont: NSFont
    private(set) var isOn = false

    private var pressed = false
    private var pressedInside = false
    private var hovering = false
    private var tracking: NSTrackingArea?

    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.42
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    init(title: String, symbol: String, accent: NSColor = GlassColor.slate, fontSize: CGFloat = 9.4) {
        self.titleText = title
        self.symbolName = symbol
        self.accentColor = accent
        self.titleFont = glassFont(fontSize, .semibold)
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setOn(_ on: Bool) {
        if isOn != on {
            isOn = on
            needsDisplay = true
        }
    }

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
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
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
        window?.makeKey()
        pressed = true
        needsDisplay = true
        onDown?()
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
        pressed = false
        pressedInside = false
        needsDisplay = true
        onUp?() // 松开必触发：刹车/档位长按都不能因为拖出按钮而卡住
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let radius: CGFloat = min(GlassMetric.controlRadius, bounds.height * 0.32)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // 1. 扁平面：单色半透明白填充，无渐变、无键唇、无投影
        let fill: NSColor
        if isOn {
            fill = pressed ? (accentColor.blended(withFraction: 0.10, of: .black) ?? accentColor) : accentColor
        } else if pressed {
            fill = accentColor.withAlphaComponent(0.24)
        } else if hovering {
            fill = NSColor(calibratedWhite: 1, alpha: 0.86)
        } else {
            fill = NSColor(calibratedWhite: 1, alpha: 0.62)
        }
        cg.saveGState()
        cg.addPath(path)
        cg.setFillColor(fill.cgColor)
        cg.fillPath()
        cg.restoreGState()

        // 2. 1px 描边
        cg.saveGState()
        cg.addPath(path)
        cg.setLineWidth(1)
        if isOn {
            cg.setStrokeColor(NSColor(calibratedWhite: 1, alpha: 0.32).cgColor)
        } else if pressed {
            cg.setStrokeColor(accentColor.withAlphaComponent(0.50).cgColor)
        } else {
            cg.setStrokeColor(GlassColor.hairlineStrong.cgColor)
        }
        cg.strokePath()
        cg.restoreGState()

        // 3. 内容：图标 + 标签
        let textColor: NSColor = isOn ? NSColor(calibratedWhite: 1, alpha: 0.97)
            : (pressed ? GlassColor.ink : GlassColor.ink2)
        let iconColor: NSColor = isOn ? NSColor(calibratedWhite: 1, alpha: 0.97)
            : accentColor.blended(withFraction: pressed ? 0.12 : 0, of: .black) ?? accentColor
        let attrs: [NSAttributedString.Key: Any] = [
            .font: titleFont,
            .foregroundColor: textColor
        ]
        let text = NSAttributedString(string: titleText, attributes: attrs)
        let ts = text.size()
        let iconSize: CGFloat = 13.5
        let icon = GlassSymbol.image(symbolName, pointSize: iconSize, weight: .semibold)?.tinted(iconColor)
        let iw = icon?.size.width ?? 0
        let ih = icon?.size.height ?? 0
        let yShift: CGFloat = pressed ? -0.5 : 0

        if bounds.width > 150 {
            // 横向：图标 + 文字整体居中
            let gap: CGFloat = 6
            let total = iw + gap + ts.width
            var x = (bounds.width - total) / 2
            let cy = bounds.midY
            if let ic = icon {
                ic.draw(in: NSRect(x: x, y: cy - ih / 2 + yShift, width: iw, height: ih),
                        from: .zero, operation: .sourceOver, fraction: 1.0)
                x += iw + gap
            }
            text.draw(at: NSPoint(x: x, y: cy - ts.height / 2 + yShift))
        } else {
            // 纵向：图标 + 文字作为一个整体垂直居中，避免上下留白不均
            let cx = bounds.midX
            let gap: CGFloat = 2
            let blockH = ih + gap + ts.height
            let y0 = (bounds.height - blockH) / 2
            if let ic = icon {
                ic.draw(in: NSRect(x: cx - iw / 2, y: y0 + ts.height + gap + yShift, width: iw, height: ih),
                        from: .zero, operation: .sourceOver, fraction: 1.0)
            }
            text.draw(at: NSPoint(x: cx - ts.width / 2, y: y0 + yShift))
        }
    }
}
