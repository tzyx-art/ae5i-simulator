import AppKit
import Foundation

/// 实体按键风格按钮（保留按下/松开双回调，用于左右手按键、刹车、换挡长按）。
final class PadButton: NSButton {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    private var baseColor: NSColor = NSColor(calibratedWhite: 0.25, alpha: 1)
    private var litColor: NSColor = NSColor(calibratedWhite: 0.38, alpha: 1)
    private var titleText: String = ""
    private var titleFont: NSFont = .systemFont(ofSize: 11.5, weight: .semibold)

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var isEnabled: Bool {
        didSet { applyVisual(highlighted: false) }
    }

    func style(_ title: String, _ color: NSColor, fontSize: CGFloat = 11.5) {
        self.title = title
        titleText = title
        titleFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        isBordered = false
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.18).cgColor
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 3
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        baseColor = color
        litColor = color.blended(withFraction: 0.30, of: .white) ?? color
        applyVisual(highlighted: false)
    }

    private func applyVisual(highlighted: Bool) {
        guard wantsLayer else { return }
        let color: NSColor
        if !isEnabled {
            color = baseColor.blended(withFraction: 0.62, of: NSColor(calibratedWhite: 0.18, alpha: 1)) ?? baseColor
        } else {
            color = highlighted ? litColor : baseColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = color.cgColor
        CATransaction.commit()
        let alpha: CGFloat = isEnabled ? 1.0 : 0.55
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white.withAlphaComponent(alpha),
            .font: titleFont,
        ]
        attributedTitle = NSAttributedString(string: titleText, attributes: attrs)
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        applyVisual(highlighted: flag)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        window?.makeKey()
        applyVisual(highlighted: true)
        onDown?()
        super.mouseDown(with: event)
        applyVisual(highlighted: false)
        onUp?()
    }
}
