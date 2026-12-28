import AppKit
import Foundation

/// 电池包 / BMS 页面：左侧化学体系、额定电压、容量、SOC、续航、基础温度、内阻设置，
/// 右侧 2×3 指标卡展示电池插件实时遥测。参数通过串口 CFG 写入 guest battery 插件，热生效。
final class BatteryDashboardView: NSView {
    var onConfigChange: (([String: Double]) -> Void)?

    static let chemistryNames = ["磷酸铁锂 LFP", "三元锂 NCM", "铅酸"]
    /// 不同化学体系的满电 / 空电电压系数（相对额定电压）。
    static let profiles: [(full: Double, empty: Double)] = [
        (1.125, 0.8333),  // LFP: 72V 标称 ≈ 满电 81V / 空电 60V
        (1.1667, 0.875),  // NCM: 72V 标称 ≈ 满电 84V / 空电 63V
        (1.20, 0.875),    // 铅酸: 72V(6×12V) ≈ 满电 86.4V / 空电 63V
    ]

    static let defaults: [String: Double] = [
        "chemistry": 1,
        "nominal_voltage": 72,
        "full_voltage": 84,
        "empty_voltage": 63,
        "capacity_ah": 30,
        "soc_pct": 76,
        "range_km": 128,
        "internal_resistance_ohm": 0.08,
        "base_temp_c": 32,
        "temp_rise_per_amp": 0.08,
    ]

    private var popupRow: GlassPopupRow!
    private var rows: [String: GlassSliderRow] = [:]
    private var latest: [String: String] = [:]
    private var chemistry = 1
    private var config: [String: Double] = BatteryDashboardView.defaults
    private var summaryLabel: NSTextField!
    private var cards: [MetricCard] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func build() {
        let settingsCard = GlassCard(frame: NSRect(x: 0, y: 0, width: 424, height: bounds.height),
                                     radius: GlassMetric.cardRadius,
                                     tint: NSColor(calibratedWhite: 1, alpha: 0.28))
        let sc = settingsCard.contentView

        let tile = IconTileView(symbol: "battery.75", tint: GlassColor.green, pointSize: 14)
        tile.frame = NSRect(x: 16, y: 552, width: 32, height: 32)
        sc.addSubview(tile)
        sc.addSubview(glassAttrLabel(glassTracked("电池包 / BMS", glassFont(19, .bold, rounded: true),
                                                  GlassColor.ink, kern: -0.2),
                                     x: 60, y: 562, w: 280, h: 24))
        sc.addSubview(glassLabel("化学体系 · 电压 · 容量 · 实时热更新", x: 60, y: 544, w: 340, h: 15,
                                 font: glassFont(10.5, .medium), color: GlassColor.muted))
        sc.addSubview(glassAttrLabel(glassTracked("电池参数", glassFont(9.5, .semibold),
                                                  GlassColor.muted, kern: 0.6),
                                     x: 18, y: 522, w: 140, h: 14))

        let well = GlassWell(frame: NSRect(x: 10, y: 170, width: 404, height: 344))
        well.radius = GlassMetric.innerRadius
        sc.addSubview(well)

        popupRow = GlassPopupRow(title: "化学体系", items: Self.chemistryNames, selected: 1) { [weak self] idx in
            self?.chemistryChanged(idx)
        }
        popupRow.frame = NSRect(x: 14, y: 290, width: 376, height: 44)
        well.addSubview(popupRow)

        let specs: [(String, String, Double, Double, Double, String, Int)] = [
            ("nominal_voltage", "额定电压", 24, 120, 72, "V", 0),
            ("capacity_ah", "额定容量", 5, 100, 30, "Ah", 0),
            ("soc_pct", "初始 SOC", 0, 100, 76, "%", 0),
            ("range_km", "满电续航", 20, 300, 128, "km", 0),
            ("base_temp_c", "基础温度", -10, 50, 32, "°C", 0),
            ("r_mohm", "内阻", 10, 500, 80, "mΩ", 0),
        ]
        for (i, spec) in specs.enumerated() {
            let row = GlassSliderRow(key: spec.0, title: spec.1, min: spec.2, max: spec.3,
                                     value: spec.4, step: 1, unit: spec.5, decimals: spec.6) { [weak self] v in
                self?.rowChanged(spec.0, v)
            }
            row.frame = NSRect(x: 14, y: 242 - CGFloat(i) * 46, width: 376, height: 46)
            row.showsHairline = i < specs.count - 1
            well.addSubview(row)
            rows[spec.0] = row
        }

        summaryLabel = glassLabel("", x: 16, y: 100, w: 392, h: 50,
                                  font: glassFont(10.2, .medium), color: GlassColor.teal, lines: 3)
        sc.addSubview(summaryLabel)

        let lock = GlyphView(symbol: "lock.fill", tint: GlassColor.faint, pointSize: 8.5)
        lock.frame = NSRect(x: 16, y: 30, width: 12, height: 14)
        sc.addSubview(lock)
        sc.addSubview(glassLabel("platform/etc/ae5i-sim/battery.conf", x: 32, y: 30, w: 376, h: 14,
                                 font: glassMono(9), color: GlassColor.faint))
        addSubview(settingsCard)

        // 右侧实时遥测 2×3
        let meta: [(String, String, NSColor)] = [
            ("SOC / 电量", "battery.75", GlassColor.green),
            ("电池电压", "bolt.fill", GlassColor.amber),
            ("母线电流", "waveform.path.ecg", GlassColor.teal),
            ("输出功率", "bolt.horizontal.fill", GlassColor.coral),
            ("电池温度", "thermometer.medium", GlassColor.amber),
            ("可用容量", "battery.100", GlassColor.blue),
        ]
        let areaX: CGFloat = 436
        let areaW = bounds.width - areaX
        let gap: CGFloat = 12
        let cols = 2, rowCount = 3
        let cardW = (areaW - gap) / 2
        let cardH = (bounds.height - CGFloat(rowCount - 1) * gap) / CGFloat(rowCount)
        for (i, m) in meta.enumerated() {
            let col = i % cols
            let row = i / cols
            let x = areaX + CGFloat(col) * (cardW + gap)
            let yy = bounds.height - CGFloat(row + 1) * cardH - CGFloat(row) * gap
            let card = MetricCard(frame: NSRect(x: x, y: yy, width: cardW, height: cardH),
                                  title: m.0, symbol: m.1, tint: m.2)
            addSubview(card)
            cards.append(card)
        }
        syncConfig(Self.defaults)
        updateSummary()
    }

    private func chemistryChanged(_ idx: Int) {
        chemistry = max(0, min(Self.chemistryNames.count - 1, idx))
        let nominal = rows["nominal_voltage"]?.value ?? 72
        let p = Self.profiles[chemistry]
        config["chemistry"] = Double(chemistry)
        config["nominal_voltage"] = nominal
        config["full_voltage"] = (nominal * p.full).rounded()
        config["empty_voltage"] = (nominal * p.empty).rounded()
        emit()
    }

    private func rowChanged(_ key: String, _ value: Double) {
        switch key {
        case "r_mohm":
            config["internal_resistance_ohm"] = value / 1000.0
        case "nominal_voltage":
            let p = Self.profiles[chemistry]
            config["nominal_voltage"] = value
            config["full_voltage"] = (value * p.full).rounded()
            config["empty_voltage"] = (value * p.empty).rounded()
        default:
            config[key] = value
        }
        emit()
    }

    private func emit() {
        updateSummary()
        onConfigChange?(config)
    }

    private func updateSummary() {
        let nominal = config["nominal_voltage"] ?? 72
        let full = config["full_voltage"] ?? 84
        let empty = config["empty_voltage"] ?? 63
        let cap = config["capacity_ah"] ?? 30
        let cname = Self.chemistryNames[max(0, min(Self.chemistryNames.count - 1, Int(config["chemistry"] ?? 1)))]
        let kwh = nominal * cap / 1000.0
        summaryLabel.stringValue = String(format: "%@ · 标称 %.0f V / 满电 %.0f V / 空电 %.0f V\n额定 %.0f Ah（约 %.2f kWh）· 参数写入 /tmp/sp/config/battery.conf",
                                          cname, nominal, full, empty, cap, kwh)
    }

    func syncConfig(_ cfg: [String: Double]) {
        config = cfg
        let c = Int(cfg["chemistry"] ?? 1)
        chemistry = max(0, min(Self.chemistryNames.count - 1, c))
        popupRow.popup.selectItem(at: chemistry)
        rows["nominal_voltage"]?.setValue(cfg["nominal_voltage"] ?? 72)
        rows["capacity_ah"]?.setValue(cfg["capacity_ah"] ?? 30)
        rows["soc_pct"]?.setValue(cfg["soc_pct"] ?? 76)
        rows["range_km"]?.setValue(cfg["range_km"] ?? 128)
        rows["base_temp_c"]?.setValue(cfg["base_temp_c"] ?? 32)
        rows["r_mohm"]?.setValue((cfg["internal_resistance_ohm"] ?? 0.08) * 1000.0)
        updateSummary()
    }

    func update(_ telemetry: [String: String]) {
        latest = telemetry
        func d(_ key: String, _ fallback: Double = 0) -> Double {
            guard let s = telemetry[key], let v = Double(s) else { return fallback }
            return v
        }
        func has(_ key: String) -> Bool { telemetry[key] != nil }
        func i0(_ v: Double) -> String { String(format: "%.0f", v) }
        func f1(_ v: Double) -> String { String(format: "%.1f", v) }

        let soc = d("battery.soc_pct", 0)
        let v = d("battery.voltage_v", 0)
        let a = d("battery.current_a", 0)
        let p = d("battery.power_w", 0)
        let temp = d("battery.temp_c", 0)
        let range = d("battery.range_km", 0)
        let cap = has("battery.capacity_ah") ? d("battery.capacity_ah", 30) : (config["capacity_ah"] ?? 30)
        let nominal = has("battery.nominal_voltage") ? d("battery.nominal_voltage", 72) : (config["nominal_voltage"] ?? 72)
        let full = has("battery.full_voltage") ? d("battery.full_voltage", 84) : (config["full_voltage"] ?? 84)
        let empty = has("battery.empty_voltage") ? d("battery.empty_voltage", 63) : (config["empty_voltage"] ?? 63)
        let chemIdx = has("battery.chemistry") ? Int(round(d("battery.chemistry", 1))) : Int(config["chemistry"] ?? 1)
        let cname = Self.chemistryNames[max(0, min(Self.chemistryNames.count - 1, chemIdx))]
        let remainAh = cap * soc / 100.0

        let values: [(String, String, Double?)] = [
            (has("battery.soc_pct") ? "\(i0(soc))%" : "--",
             "续航 \(i0(range)) km · 电池包 \(cname)",
             has("battery.soc_pct") ? soc / 100 : nil),
            (has("battery.voltage_v") ? "\(f1(v)) V" : "--",
             String(format: "标称 %.0f V · 满 %.0f V · 空 %.0f V", nominal, full, empty),
             has("battery.voltage_v") && full > empty ? (v - empty) / (full - empty) : nil),
            (has("battery.current_a") ? "\(f1(a)) A" : "--",
             String(format: "控制器母线电流 · 功率 %.0f W", p),
             has("battery.current_a") ? abs(a) / 100 : nil),
            (has("battery.power_w") ? "\(i0(p)) W" : "--",
             p < -1 ? "能量回收（负功率）" : "放电输出功率",
             has("battery.power_w") ? abs(p) / 4000 : nil),
            (has("battery.temp_c") ? "\(f1(temp)) °C" : "--",
             String(format: "基础 %.0f °C · 内阻 %.0f mΩ", config["base_temp_c"] ?? 32, (config["internal_resistance_ohm"] ?? 0.08) * 1000),
             has("battery.temp_c") ? (temp + 10) / 70 : nil),
            (has("battery.soc_pct") ? String(format: "%.1f Ah", remainAh) : "--",
             String(format: "额定 %.0f Ah · %.2f kWh", cap, capacity_kwh(cap: cap, nominal: nominal)),
             has("battery.soc_pct") ? soc / 100 : nil),
        ]
        for (idx, item) in values.enumerated() where idx < cards.count {
            cards[idx].set(value: item.0, sub: item.1, progress: item.2)
        }
    }

    private func capacity_kwh(cap: Double, nominal: Double) -> Double { cap * nominal / 1000.0 }

    func reset() {
        latest.removeAll()
        for c in cards { c.reset() }
    }
}
