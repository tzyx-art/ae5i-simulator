import AppKit
import Foundation

/// 通用硬件参数滑块行：标题 + 右对齐圆角数值 + 自绘玻璃滑块 + 细分割线。
final class GlassSliderRow: NSView {
    let key: String
    private let titleLabel: NSTextField
    private let valueLabel: NSTextField
    private let slider: GlassSlider
    private let hairline = NSView()
    private let decimals: Int
    private let unit: String
    var onChange: ((Double) -> Void)?
    private(set) var value: Double
    private var step: Double = 0

    var showsHairline: Bool = true {
        didSet { hairline.isHidden = !showsHairline }
    }

    init(key: String, title: String, min: Double, max: Double, value: Double,
         step: Double = 1, unit: String = "", decimals: Int = 0,
         onChange: @escaping (Double) -> Void) {
        self.key = key
        self.unit = unit
        self.decimals = decimals
        self.value = value
        self.onChange = onChange
        self.step = step
        titleLabel = glassLabel(title, x: 0, y: 0, w: 220, h: 17,
                                font: glassFont(11.5, .semibold), color: GlassColor.ink)
        valueLabel = glassLabel("", x: 0, y: 0, w: 160, h: 17,
                                font: glassFont(12, .semibold, rounded: true), color: GlassColor.ink, align: .right)
        slider = GlassSlider(minValue: min, maxValue: max, value: value, accent: GlassColor.coral)
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 50))

        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = GlassColor.hairline.cgColor
        addSubview(titleLabel)
        addSubview(valueLabel)
        addSubview(slider)
        addSubview(hairline)
        slider.onChange = { [weak self] v in self?.sliderMoved(v) }
        updateLabel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let w = bounds.width
        titleLabel.frame = NSRect(x: 0, y: bounds.height - 19, width: w - 150, height: 17)
        valueLabel.frame = NSRect(x: w - 150, y: bounds.height - 19, width: 150, height: 17)
        slider.frame = NSRect(x: 0, y: 1, width: w, height: 24)
        hairline.frame = NSRect(x: 0, y: 0, width: w, height: 1)
    }

    func setValue(_ v: Double, notify: Bool = false) {
        value = v
        slider.doubleValue = v
        updateLabel()
        if notify { onChange?(v) }
    }

    private func sliderMoved(_ raw: Double) {
        var v = raw
        if step > 0 { v = (v / step).rounded() * step }
        value = v
        if slider.doubleValue != v { slider.doubleValue = v }
        updateLabel()
        onChange?(v)
    }

    private func updateLabel() {
        let num = String(format: "%.\(decimals)f", value)
        let ps = NSMutableParagraphStyle()
        ps.alignment = .right
        let attr = NSMutableAttributedString(string: num, attributes: [
            .font: glassFont(12.5, .semibold, rounded: true),
            .foregroundColor: GlassColor.ink,
            .paragraphStyle: ps
        ])
        if !unit.isEmpty {
            attr.append(NSAttributedString(string: " " + unit, attributes: [
                .font: glassFont(10.5, .semibold, rounded: true),
                .foregroundColor: GlassColor.muted,
                .paragraphStyle: ps
            ]))
        }
        valueLabel.attributedStringValue = attr
    }
}

/// 通用下拉参数行（电池化学体系等枚举项）。
final class GlassPopupRow: NSView {
    private let titleLabel: NSTextField
    private let hairline = NSView()
    let popup: GlassSelect
    var onChange: ((Int) -> Void)?
    var showsHairline: Bool = true {
        didSet { hairline.isHidden = !showsHairline }
    }

    init(title: String, items: [String], selected: Int, onChange: @escaping (Int) -> Void) {
        self.onChange = onChange
        titleLabel = glassLabel(title, x: 0, y: 0, w: 160, h: 16,
                                font: glassFont(11.5, .semibold), color: GlassColor.ink)
        popup = GlassSelect(frame: .zero)
        popup.addItems(withTitles: items)
        popup.selectItem(at: max(0, min(items.count - 1, selected)))
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 44))
        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = GlassColor.hairline.cgColor
        addSubview(titleLabel)
        addSubview(popup)
        addSubview(hairline)
        popup.onChange = { [weak self] idx in self?.onChange?(idx) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let w = bounds.width
        titleLabel.frame = NSRect(x: 0, y: (bounds.height - 16) / 2 + 1, width: w - 200, height: 16)
        popup.frame = NSRect(x: w - 190, y: 6, width: 190, height: 32)
        hairline.frame = NSRect(x: 0, y: 0, width: w, height: 1)
    }
}
