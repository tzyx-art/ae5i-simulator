import AppKit

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
    return NSColor(calibratedRed: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: 1.0)
}

/// 瓷白毛玻璃语义色：暖白基底 + 墨色文字 + 单一珊瑚强调色，其余颜色只做语义提示。
enum GlassColor {
    // 文字阶梯
    static let ink = rgb(24, 25, 31)
    static let ink2 = rgb(62, 66, 80)
    static let ink3 = rgb(98, 103, 120)
    static let muted = rgb(132, 137, 154)
    static let faint = rgb(172, 177, 192)

    // 线与面
    static let hairline = NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.16, alpha: 0.08)
    static let hairlineStrong = NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.16, alpha: 0.14)
    static let whiteEdge = NSColor(calibratedWhite: 1, alpha: 0.86)
    static let divider = NSColor(calibratedRed: 0.10, green: 0.11, blue: 0.16, alpha: 0.07)

    // 强调色（品牌珊瑚）
    static let coral = rgb(255, 92, 76)
    static let coralHot = rgb(243, 70, 62)
    static let coralSoft = rgb(255, 142, 112)
    static let coralWash = NSColor(calibratedRed: 1.0, green: 0.36, blue: 0.30, alpha: 0.12)

    // 语义色
    static let amber = rgb(222, 138, 26)
    static let green = rgb(24, 160, 110)
    static let blue = rgb(56, 116, 236)
    static let teal = rgb(12, 146, 138)
    static let violet = rgb(124, 100, 230)
    static let slate = rgb(86, 96, 118)

    // 兼容旧配色名
    static let cardTint = NSColor(calibratedWhite: 1, alpha: 0.30)
    static let cardFillTop = NSColor(calibratedWhite: 1, alpha: 0.84)
    static let cardFillBottom = NSColor(calibratedWhite: 1, alpha: 0.64)
    static let coralDeep = rgb(236, 62, 56)
}

/// 圆角系统字体；`rounded` 用于仪表数字，带一点机械感而非玩具感。
func glassFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular, rounded: Bool = false) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    guard rounded, let desc = base.fontDescriptor.withDesign(.rounded) else { return base }
    return NSFont(descriptor: desc, size: size) ?? base
}

func glassMono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
}

/// 字距微调（用于小号全大写/分组标签）。
func glassTracked(_ text: String, _ font: NSFont, _ color: NSColor, kern: CGFloat) -> NSAttributedString {
    return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .kern: kern])
}
