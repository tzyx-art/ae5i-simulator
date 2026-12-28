import AppKit
import Foundation

final class PadButton: NSButton {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    private var baseColor: NSColor = NSColor(calibratedWhite: 0.25, alpha: 1)
    private var litColor: NSColor = NSColor(calibratedWhite: 0.38, alpha: 1)

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func style(_ title: String, _ color: NSColor, fontSize: CGFloat = 11.5) {
        self.title = title
        isBordered = false
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.30).cgColor
        baseColor = color
        litColor = color.blended(withFraction: 0.28, of: .white) ?? color
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
        ]
        attributedTitle = NSAttributedString(string: title, attributes: attrs)
        setHighlight(false)
    }

    private func setHighlight(_ on: Bool) {
        layer?.backgroundColor = (on ? litColor : baseColor).cgColor
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        setHighlight(flag)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        setHighlight(true)
        onDown?()
        super.mouseDown(with: event)
        setHighlight(false)
        onUp?()
    }
}


