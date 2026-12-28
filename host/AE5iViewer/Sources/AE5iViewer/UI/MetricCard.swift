import AppKit
import Foundation

/// 细进度条：显示当前值占量程的比例，随遥测实时变化。
final class ProgressBarView: NSView {
    var progress: Double = 0 {
        didSet { if progress != oldValue { needsDisplay = true } }
    }
    var accentColor: NSColor = GlassColor.coral

    override func draw(_ dirtyRect: NSRect) {
        let h = bounds.height
        let r = min(h / 2, 2.5)
        let track = NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r)
        NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.20, alpha: 0.07).setFill()
        track.fill()
        let p = max(0, min(1, progress))
        let w = bounds.width * CGFloat(p)
        guard w > 1 else { return }
        let fillRect = NSRect(x: 0, y: 0, width: max(w, h), height: h)
        let fill = NSBezierPath(roundedRect: fillRect, xRadius: r, yRadius: r)
        // 扁平：纯色填充，不做渐变
        accentColor.setFill()
        fill.fill()
    }
}

/// 遥测指标卡：磨砂玻璃卡 + 圆角图标徽章 + 小标题 + 圆角大数字（单位小一号）+ 副说明 + 底部进度条。
final class MetricCard: NSView {
    private let card: GlassCard
    private let tile: IconTileView
    private let titleLabel: NSTextField
    private let valueLabel: NSTextField
    private let subLabel: NSTextField
    private let bar = ProgressBarView()
    private let accent: NSColor

    private var lastValue = "\u{0}"
    private var lastSub = "\u{0}"
    private var lastProgress: Double? = -1

    init(frame frameRect: NSRect, title: String, symbol: String, tint: NSColor) {
        self.accent = tint
        card = GlassCard(frame: NSRect(origin: .zero, size: frameRect.size),
                         radius: GlassMetric.cardRadius, tint: NSColor(calibratedWhite: 1, alpha: 0.26))
        card.autoresizingMask = [.width, .height]
        tile = IconTileView(symbol: symbol, tint: tint, pointSize: 11.5)
        titleLabel = glassLabel(title, x: 0, y: 0, w: 10, h: 15,
                                font: glassFont(11.5, .semibold), color: GlassColor.ink3)
        valueLabel = glassLabel("—", x: 0, y: 0, w: 10, h: 42,
                                font: glassFont(30, .bold, rounded: true), color: GlassColor.ink)
        subLabel = glassLabel("等待插件遥测…", x: 0, y: 0, w: 10, h: 26,
                              font: glassFont(10.4, .medium), color: GlassColor.muted, lines: 2)
        bar.accentColor = tint
        super.init(frame: frameRect)
        addSubview(card)
        let cv = card.contentView
        cv.addSubview(tile)
        cv.addSubview(titleLabel)
        cv.addSubview(valueLabel)
        cv.addSubview(subLabel)
        cv.addSubview(bar)
        set(value: "--", sub: "等待插件遥测…", progress: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        card.frame = bounds
        let w = bounds.width, h = bounds.height
        let tileS: CGFloat = 26
        tile.frame = NSRect(x: 16, y: h - 16 - tileS, width: tileS, height: tileS)
        titleLabel.frame = NSRect(x: 16 + tileS + 9, y: h - 16 - tileS + 5.5,
                                  width: w - 32 - tileS - 9, height: 15)
        bar.frame = NSRect(x: 16, y: 9, width: w - 32, height: 4)
        subLabel.frame = NSRect(x: 16, y: 19, width: w - 32, height: 26)
        valueLabel.frame = NSRect(x: 16, y: (h + 3) / 2 - 21, width: w - 32, height: 42)
    }

    /// value 形如 "95 km/h" / "76%" / "--"；自动把数字与单位分成两级字号。
    func set(value: String, sub: String, progress: Double? = nil) {
        let normValue = value.isEmpty ? "--" : value
        let normProgress = progress.map { max(0, min(1, $0)) }
        if normValue == lastValue && sub == lastSub && normProgress == lastProgress { return }
        lastValue = normValue
        lastSub = sub
        lastProgress = normProgress

        if normValue == "--" || normValue == "—" {
            valueLabel.attributedStringValue = NSAttributedString(string: "—", attributes: [
                .font: glassFont(28, .semibold, rounded: true),
                .foregroundColor: GlassColor.faint
            ])
            subLabel.textColor = GlassColor.faint
            subLabel.stringValue = sub
        } else {
            let parts = normValue.split(separator: " ", maxSplits: 1).map(String.init)
            let number = parts.first ?? normValue
            let unit = parts.count > 1 ? parts[1] : ""
            let attr = NSMutableAttributedString(string: number, attributes: [
                .font: glassFont(30, .bold, rounded: true),
                .foregroundColor: GlassColor.ink
            ])
            if !unit.isEmpty {
                attr.append(NSAttributedString(string: " " + unit, attributes: [
                    .font: glassFont(13, .semibold, rounded: true),
                    .foregroundColor: GlassColor.muted,
                    .baselineOffset: 3
                ]))
            }
            valueLabel.attributedStringValue = attr
            subLabel.textColor = GlassColor.muted
            subLabel.stringValue = sub
        }
        bar.isHidden = (normProgress == nil)
        if let p = normProgress { bar.progress = p }
    }

    func reset() {
        lastValue = "\u{0}"
        lastSub = "\u{0}"
        lastProgress = -1
        set(value: "--", sub: "等待插件遥测…", progress: nil)
    }
}
