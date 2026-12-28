import AppKit
import Foundation
import QuartzCore

/// 自绘胶囊滑块：单色冷灰轨道 + 纯色 accent 填充 + 平面白色旋钮。
/// 用于控制器 / 电池参数行与油门转把，替代系统蓝条 NSSlider，保持全界面扁平毛玻璃的统一。
final class GlassSlider: NSView {
    var minValue: Double = 0
    var maxValue: Double = 100
    private var _value: Double = 0
    var accentColor: NSColor = GlassColor.coral
    var onChange: ((Double) -> Void)?
    /// 开始/结束拖动（true=按住，false=松手）；用于油门回位等物理行为。
    var onEditingChanged: ((Bool) -> Void)?
    private(set) var isDragging = false
    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.45
            needsDisplay = true
        }
    }

    var doubleValue: Double {
        get { _value }
        set {
            let clamped = min(maxValue, max(minValue, newValue))
            if _value != clamped {
                _value = clamped
                needsDisplay = true
            }
        }
    }

    private var hovering = false
    private var tracking: NSTrackingArea?

    init(minValue: Double, maxValue: Double, value: Double,
         accent: NSColor = GlassColor.coral, onChange: ((Double) -> Void)? = nil) {
        self.minValue = minValue
        self.maxValue = maxValue
        self._value = min(maxValue, max(minValue, value))
        self.accentColor = accent
        self.onChange = onChange
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
    }

    private func fraction(at event: NSEvent) -> Double {
        let p = convert(event.locationInWindow, from: nil)
        let knobR: CGFloat = 9
        let usable = max(1, bounds.width - knobR * 2)
        let f = Double((p.x - knobR) / usable)
        return min(1, max(0, f))
    }

    private func applyFraction(_ f: Double, notify: Bool) {
        let v = minValue + f * (maxValue - minValue)
        if _value != v {
            _value = v
            needsDisplay = true
            if notify { onChange?(v) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isDragging = true
        applyFraction(fraction(at: event), notify: true)
        needsDisplay = true
        onEditingChanged?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, isDragging else { return }
        applyFraction(fraction(at: event), notify: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, isDragging else { return }
        applyFraction(fraction(at: event), notify: true)
        isDragging = false
        needsDisplay = true
        onEditingChanged?(false)
    }

    override func draw(_ dirtyRect: NSRect) {
        _ = dirtyRect
        let w = bounds.width, h = bounds.height
        let knobR: CGFloat = 8.5
        let trackH: CGFloat = 6
        let usable = max(1, w - 18)
        let midY = h / 2
        let p = maxValue > minValue ? CGFloat((_value - minValue) / (maxValue - minValue)) : 0
        let trackRect = NSRect(x: 9, y: midY - trackH / 2, width: usable, height: trackH)
        let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: trackH / 2, yRadius: trackH / 2)

        // 扁平轨道：单色冷灰，无渐变
        NSColor(calibratedRed: 0.40, green: 0.46, blue: 0.60, alpha: 0.16).setFill()
        trackPath.fill()

        // 已填充段：纯 accent 色
        let fillW = usable * p
        if fillW > 0.5 {
            let fw = max(trackH, fillW)
            let fillRect = NSRect(x: 9, y: midY - trackH / 2, width: fw, height: trackH)
            let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: trackH / 2, yRadius: trackH / 2)
            accentColor.setFill()
            fillPath.fill()
        }

        // 旋钮：纯白平面圆 + 1px 细边，无投影无渐变
        let cx = 9 + usable * p
        let knobRect = NSRect(x: cx - knobR, y: midY - knobR, width: knobR * 2, height: knobR * 2)
        let knob = NSBezierPath(ovalIn: knobRect)
        NSColor.white.setFill()
        knob.fill()
        NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.22, alpha: 0.16).setStroke()
        knob.lineWidth = 1
        knob.stroke()
    }
}

/// 自绘胶囊下拉选择器：单层半透明白底 + 双箭头 + 原生 NSMenu 弹层（扁平无投影）。
/// 保留 `addItems(withTitles:)` / `selectItem(at:)` / `indexOfSelectedItem` 与 NSPopUpButton 同名接口。
final class GlassSelect: NSView {
    private(set) var items: [String] = []
    private(set) var selectedIndex: Int = 0
    var indexOfSelectedItem: Int { selectedIndex }
    var onChange: ((Int) -> Void)?
    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.46
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func addItems(withTitles titles: [String]) {
        items = titles
        selectedIndex = min(selectedIndex, max(0, titles.count - 1))
        needsDisplay = true
    }

    func selectItem(at index: Int) {
        guard index >= 0, index < items.count else { return }
        selectedIndex = index
        needsDisplay = true
    }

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
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !items.isEmpty else { return }
        let menu = NSMenu(title: "")
        menu.autoenablesItems = false
        for (i, title) in items.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(menuPicked(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = (i == selectedIndex) ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
    }

    @objc private func menuPicked(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx != selectedIndex else { return }
        selectedIndex = idx
        needsDisplay = true
        onChange?(idx)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = CGPath(roundedRect: r, cornerWidth: 10, cornerHeight: 10, transform: nil)

        // 扁平白底：单层半透明填充 + 1px 细边，无渐变无投影
        cg.saveGState()
        cg.addPath(path)
        cg.setFillColor((hovering ? NSColor(calibratedWhite: 1, alpha: 0.86)
                                  : NSColor(calibratedWhite: 1, alpha: 0.66)).cgColor)
        cg.fillPath()
        cg.restoreGState()

        cg.saveGState()
        cg.addPath(path)
        cg.setLineWidth(1)
        cg.setStrokeColor(GlassColor.hairlineStrong.cgColor)
        cg.strokePath()
        cg.restoreGState()

        let title = items.isEmpty ? "—" : items[max(0, min(items.count - 1, selectedIndex))]
        let attrs: [NSAttributedString.Key: Any] = [
            .font: glassFont(11.5, .medium),
            .foregroundColor: GlassColor.ink
        ]
        let text = NSAttributedString(string: title, attributes: attrs)
        let ts = text.size()
        text.draw(in: NSRect(x: 12, y: (bounds.height - ts.height) / 2, width: bounds.width - 38, height: ts.height + 2))

        if let img = GlassSymbol.image("chevron.up.chevron.down", pointSize: 9, weight: .semibold)?.tinted(GlassColor.ink3) {
            let s = img.size
            img.draw(in: NSRect(x: bounds.width - s.width - 11, y: (bounds.height - s.height) / 2, width: s.width, height: s.height),
                     from: .zero, operation: .sourceOver, fraction: 1.0)
        }
    }
}

/// 自绘玻璃分段页签：扁平冷灰凹槽 + 纯白选中胶囊 + SF Symbol 图标（无投影无渐变）。
final class GlassTabBar: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    struct Tab {
        let title: String
        let symbol: String
    }

    let tabs: [Tab]
    var selectedIndex: Int = 0 {
        didSet { needsDisplay = true }
    }
    var onSelect: ((Int) -> Void)?
    private var hoveringIndex: Int? {
        didSet { if hoveringIndex != oldValue { needsDisplay = true } }
    }
    private var tracking: NSTrackingArea?

    init(frame frameRect: NSRect, tabs: [Tab]) {
        self.tabs = tabs
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    private func index(at point: NSPoint) -> Int? {
        guard bounds.contains(point), !tabs.isEmpty else { return nil }
        let innerX = point.x - 4
        let segW = (bounds.width - 8) / CGFloat(tabs.count)
        guard innerX >= 0, segW > 0 else { return nil }
        return max(0, min(tabs.count - 1, Int(innerX / segW)))
    }

    override func mouseMoved(with event: NSEvent) {
        hoveringIndex = index(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        hoveringIndex = index(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        hoveringIndex = nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let idx = index(at: convert(event.locationInWindow, from: nil)) else { return }
        if idx != selectedIndex {
            selectedIndex = idx
            onSelect?(idx)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        // 扁平冷灰凹槽：单色平涂 + 1px 细边
        let containerRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let container = CGPath(roundedRect: containerRect, cornerWidth: containerRect.height / 2,
                               cornerHeight: containerRect.height / 2, transform: nil)
        cg.saveGState()
        cg.addPath(container)
        cg.setFillColor(NSColor(calibratedRed: 0.40, green: 0.46, blue: 0.60, alpha: 0.12).cgColor)
        cg.fillPath()
        cg.restoreGState()
        cg.saveGState()
        cg.addPath(container)
        cg.setLineWidth(1)
        cg.setStrokeColor(GlassColor.hairline.cgColor)
        cg.strokePath()
        cg.restoreGState()

        let segW = (bounds.width - 8) / CGFloat(max(1, tabs.count))
        let pillRect = NSRect(x: 4 + CGFloat(selectedIndex) * segW, y: 4, width: segW, height: bounds.height - 8)
        let pill = CGPath(roundedRect: pillRect, cornerWidth: pillRect.height / 2,
                          cornerHeight: pillRect.height / 2, transform: nil)
        // 选中胶囊：纯白平涂 + 1px 细边，无投影无渐变
        cg.saveGState()
        cg.addPath(pill)
        cg.setFillColor(NSColor(calibratedWhite: 1, alpha: 0.94).cgColor)
        cg.fillPath()
        cg.restoreGState()
        cg.saveGState()
        cg.addPath(pill)
        cg.setLineWidth(1)
        cg.setStrokeColor(GlassColor.hairline.cgColor)
        cg.strokePath()
        cg.restoreGState()

        // 各分段内容
        for (i, tab) in tabs.enumerated() {
            let selected = (i == selectedIndex)
            let hovered = !selected && hoveringIndex == i
            let rect = NSRect(x: 4 + CGFloat(i) * segW, y: 4, width: segW, height: bounds.height - 8)
            let textColor: NSColor = selected ? GlassColor.ink : (hovered ? GlassColor.ink2 : GlassColor.ink3)
            let iconColor: NSColor = selected ? GlassColor.coral : (hovered ? GlassColor.ink2 : GlassColor.muted)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: glassFont(12, selected ? .semibold : .medium),
                .foregroundColor: textColor
            ]
            let text = NSAttributedString(string: tab.title, attributes: attrs)
            let ts = text.size()
            var icon: NSImage?
            if !tab.symbol.isEmpty {
                icon = GlassSymbol.image(tab.symbol, pointSize: 12, weight: .semibold)?.tinted(iconColor)
            }
            let iw = icon?.size.width ?? 0
            let gap: CGFloat = icon != nil ? 5 : 0
            let total = iw + gap + ts.width
            var x = rect.minX + (rect.width - total) / 2
            if let ic = icon {
                ic.draw(in: NSRect(x: x, y: rect.minY + (rect.height - ic.size.height) / 2,
                                   width: ic.size.width, height: ic.size.height),
                        from: .zero, operation: .sourceOver, fraction: 1.0)
                x += ic.size.width + gap
            }
            text.draw(at: NSPoint(x: x, y: rect.minY + (rect.height - ts.height) / 2))
        }
    }
}
