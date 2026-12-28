import AppKit

/// 顶栏左侧的窗口控制区：三颗玻璃圆点（关闭 / 最小化 / 缩放）。
/// 系统红绿灯挂在 28pt 高的 NSTitlebarView 里，在 fullSizeContentView 下会骑在顶栏卡片上沿、
/// 和品牌区挤在一起；隐藏系统按钮后改由这里自绘，垂直居中于顶栏并单独占一格。
final class TrafficLightsView: NSView {
    private let diameter: CGFloat = 12
    private let spacing: CGFloat = 18
    private var hovered = -1
    private var pressed = -1
    private var tracking: NSTrackingArea?

    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // 只在圆点附近接管点击，其余区域让给顶栏拖动
        dotIndex(at: convert(point, from: superview)) >= 0 ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds,
                               options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    private func centerX(_ i: Int) -> CGFloat {
        let clusterW = spacing * 2
        let start = (bounds.width - clusterW) / 2
        return start + CGFloat(i) * spacing
    }

    private func dotIndex(at p: NSPoint) -> Int {
        guard bounds.contains(p) else { return -1 }
        for i in 0..<3 {
            let c = NSPoint(x: centerX(i), y: bounds.midY)
            if hypot(p.x - c.x, p.y - c.y) <= diameter / 2 + 4 { return i }
        }
        return -1
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for i in 0..<3 {
            let r = NSRect(x: centerX(i) - 11, y: bounds.midY - 11, width: 22, height: 22)
            addCursorRect(r, cursor: .arrow)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let idx = dotIndex(at: p)
        if idx != hovered { hovered = idx; needsDisplay = true }
        switch idx {
        case 0: toolTip = "关闭"
        case 1: toolTip = "最小化"
        case 2: toolTip = "缩放"
        default: toolTip = nil
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hovered != -1 { hovered = -1; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        pressed = dotIndex(at: p)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let released = dotIndex(at: p)
        let hit = pressed
        pressed = -1
        needsDisplay = true
        guard hit >= 0, hit == released, let win = window else { return }
        switch hit {
        case 0: win.performClose(nil)
        case 1: win.miniaturize(nil)
        default: win.performZoom(nil)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        // AE5I_FORCE_ACTIVE=1 仅用于截图验收：无焦点环境下也能看到激活态配色
        let active = (window?.isKeyWindow ?? false)
            || ProcessInfo.processInfo.environment["AE5I_FORCE_ACTIVE"] == "1"
        let fills: [NSColor] = active
            ? [rgb(255, 95, 87), rgb(254, 188, 46), rgb(40, 200, 64)]
            : [rgb(209, 212, 220), rgb(209, 212, 220), rgb(209, 212, 220)]
        let strokes: [NSColor] = active
            ? [rgb(224, 68, 62), rgb(223, 161, 29), rgb(26, 168, 48)]
            : [rgb(192, 196, 206), rgb(192, 196, 206), rgb(192, 196, 206)]

        let cy = bounds.midY
        for i in 0..<3 {
            let center = NSPoint(x: centerX(i), y: cy)
            let dim: Bool = (pressed == i)
            let r = diameter / 2 - (dim ? 0.5 : 0)
            let rect = NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            let path = CGPath(ellipseIn: rect, transform: nil)
            let fill = fills[i].withAlphaComponent(dim ? 0.82 : 1.0)
            cg.saveGState()
            cg.addPath(path)
            cg.setFillColor(fill.cgColor)
            cg.fillPath()
            cg.restoreGState()
            cg.saveGState()
            cg.addPath(path)
            cg.setLineWidth(0.6)
            cg.setStrokeColor(strokes[i].withAlphaComponent(active ? 0.55 : 0.35).cgColor)
            cg.strokePath()
            cg.restoreGState()

            // 悬停时显示原生样式字形：× / − / +
            guard active, hovered == i, pressed < 0 else { continue }
            let glyph = NSColor(calibratedRed: 0.20, green: 0.10, blue: 0.08, alpha: 0.62)
            glyph.setStroke()
            let half: CGFloat = 3.2
            func line(_ a: NSPoint, _ b: NSPoint) {
                let p = NSBezierPath()
                p.move(to: a)
                p.line(to: b)
                p.lineWidth = 1.2
                p.lineCapStyle = .round
                p.stroke()
            }
            switch i {
            case 0:
                line(NSPoint(x: center.x - half, y: center.y - half), NSPoint(x: center.x + half, y: center.y + half))
                line(NSPoint(x: center.x - half, y: center.y + half), NSPoint(x: center.x + half, y: center.y - half))
            case 1:
                line(NSPoint(x: center.x - half, y: center.y), NSPoint(x: center.x + half, y: center.y))
            default:
                line(NSPoint(x: center.x - half, y: center.y), NSPoint(x: center.x + half, y: center.y))
                line(NSPoint(x: center.x, y: center.y - half), NSPoint(x: center.x, y: center.y + half))
            }
        }
    }
}
