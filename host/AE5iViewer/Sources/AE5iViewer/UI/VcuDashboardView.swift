import AppKit
import Foundation

/// 控制器（VCU）/ 动力域页面：左侧实时参数设置（最高车速/转速、相电流、母线电流、工作电压），
/// 右侧 2×4 指标卡展示底层插件实时遥测（油门 → 控制器 → 电池 → MCU）。
final class VcuDashboardView: NSView {
    var onConfigChange: (([String: Double]) -> Void)?

    private var rows: [String: GlassSliderRow] = [:]
    private var limitLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var latest: [String: String] = [:]
    private var cards: [MetricCard] = []

    // 默认参考 AE5i Pro 公开参数：72V / 额定 1100W / 峰值 1700W / 47km/h / 相电流 23A / 540rpm
    static let defaults: [String: Double] = [
        "max_speed_kph": 47,
        "max_rpm": 600,
        "max_phase_current_a": 23,
        "max_dc_current_a": 35,
        "working_voltage_v": 72,
    ]
    // 轮毂直驱：45 km/h ≈ 540 rpm → 12 rpm/(km/h)
    static let rpmPerKph: Double = 12.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func build() {
        // ---- 左侧参数玻璃卡 ----
        let settingsCard = GlassCard(frame: NSRect(x: 0, y: 0, width: 424, height: bounds.height),
                                     radius: GlassMetric.cardRadius,
                                     tint: NSColor(calibratedWhite: 1, alpha: 0.28))
        let sc = settingsCard.contentView

        let tile = IconTileView(symbol: "slider.horizontal.3", tint: GlassColor.coral, pointSize: 14)
        tile.frame = NSRect(x: 16, y: 552, width: 32, height: 32)
        sc.addSubview(tile)
        sc.addSubview(glassAttrLabel(glassTracked("控制器 / VCU", glassFont(19, .bold, rounded: true),
                                                  GlassColor.ink, kern: -0.2),
                                     x: 60, y: 562, w: 280, h: 24))
        sc.addSubview(glassLabel("实时写入控制器插件 · 无需重启固件", x: 60, y: 544, w: 340, h: 15,
                                 font: glassFont(10.5, .medium), color: GlassColor.muted))
        sc.addSubview(glassAttrLabel(glassTracked("控制器参数", glassFont(9.5, .semibold),
                                                  GlassColor.muted, kern: 0.6),
                                     x: 18, y: 522, w: 140, h: 14))

        let well = GlassWell(frame: NSRect(x: 10, y: 262, width: 404, height: 252))
        well.radius = GlassMetric.innerRadius
        sc.addSubview(well)

        let specs: [(String, String, Double, Double, Double, String, Int, Double)] = [
            ("max_speed_kph", "最高车速（S 档）", 25, 300, 47, "km/h", 0, 1),
            ("max_rpm", "电机最高转速", 300, 2000, 600, "rpm", 0, 10),
            ("max_phase_current_a", "相电流上限", 5, 1000, 23, "A", 0, 1),
            ("max_dc_current_a", "母线电流上限", 5, 1000, 35, "A", 0, 1),
            ("working_voltage_v", "工作电压", 36, 96, 72, "V", 0, 1),
        ]
        for (i, spec) in specs.enumerated() {
            let row = GlassSliderRow(key: spec.0, title: spec.1, min: spec.2, max: spec.3,
                                     value: spec.4, step: spec.7,
                                     unit: spec.5, decimals: spec.6) { [weak self] v in
                self?.rowChanged(spec.0, v)
            }
            row.frame = NSRect(x: 14, y: 196 - CGFloat(i) * 46, width: 376, height: 46)
            row.showsHairline = i < specs.count - 1
            well.addSubview(row)
            rows[spec.0] = row
        }

        let bolt = GlyphView(symbol: "bolt.fill", tint: GlassColor.teal, pointSize: 11.5)
        bolt.frame = NSRect(x: 16, y: 219, width: 16, height: 20)
        sc.addSubview(bolt)
        limitLabel = glassLabel("有效限速 47 km/h · 功率上限 1700W", x: 36, y: 218, w: 378, h: 22,
                                font: glassFont(11.5, .semibold, rounded: true),
                                color: GlassColor.teal)
        sc.addSubview(limitLabel)

        statusLabel = glassLabel("拖动即生效；参数来自 platform/etc/ae5i-sim/controller.conf，可被 Host 覆盖。\n油门链路：霍尔转把 → 控制器（限流/限速） → 电池/母线 → MCU 遥测 → 固件仪表。",
                                 x: 16, y: 112, w: 392, h: 64,
                                 font: glassFont(10.2, .regular), color: GlassColor.muted, lines: 4)
        sc.addSubview(statusLabel)

        let lock = GlyphView(symbol: "lock.fill", tint: GlassColor.faint, pointSize: 8.5)
        lock.frame = NSRect(x: 16, y: 30, width: 12, height: 14)
        sc.addSubview(lock)
        sc.addSubview(glassLabel("platform/etc/ae5i-sim/controller.conf", x: 32, y: 30, w: 376, h: 14,
                                 font: glassMono(9), color: GlassColor.faint))
        addSubview(settingsCard)

        // ---- 右侧实时遥测 2×4 ----
        let meta: [(String, String, NSColor)] = [
            ("车速", "speedometer", GlassColor.coral),
            ("电机功率", "bolt.fill", GlassColor.amber),
            ("电机转速", "gauge.with.dots.needle.67percent", GlassColor.blue),
            ("母线电流", "waveform.path.ecg", GlassColor.teal),
            ("相电流", "bolt.horizontal.fill", GlassColor.violet),
            ("电池", "battery.75", GlassColor.green),
            ("油门 / 刹车", "slider.horizontal.3", GlassColor.blue),
            ("温度", "thermometer.medium", GlassColor.amber),
        ]
        let areaX: CGFloat = 436
        let areaW = bounds.width - areaX
        let gap: CGFloat = 12
        let cols = 2, rowCount = 4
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

        reloadRows()
        updateLimitLabel()
    }

    private func reloadRows() {
        for (k, row) in rows {
            if let v = Self.defaults[k] { row.setValue(v) }
        }
    }

    private func rowChanged(_ key: String, _ value: Double) {
        onConfigChange?([key: value])
        updateLimitLabel()
    }

    private func updateLimitLabel() {
        let maxSpeed = rows["max_speed_kph"]?.value ?? 47
        let maxRpm = rows["max_rpm"]?.value ?? 600
        let byRpm = maxRpm / Self.rpmPerKph
        let effective = min(maxSpeed, byRpm)
        let maxPhase = rows["max_phase_current_a"]?.value ?? 23
        let maxDc = rows["max_dc_current_a"]?.value ?? 35
        let voltage = rows["working_voltage_v"]?.value ?? 72
        let omegaMax = maxRpm * 2.0 * .pi / 60.0
        let powerLimit = min(voltage * maxDc, maxPhase * omegaMax / 0.85)
        if effective < maxSpeed - 0.5 {
            limitLabel.stringValue = String(format: "限速 %.0f km/h（转速上限 %.0f）· 功率 %.0fW", effective, byRpm, powerLimit)
        } else {
            limitLabel.stringValue = String(format: "有效限速 %.0f km/h · 功率上限 %.0fW", effective, powerLimit)
        }
    }

    /// 由 Host 在重连/重启后同步当前参数到控件显示。
    func syncConfig(_ cfg: [String: Double]) {
        for (k, v) in cfg { rows[k]?.setValue(v) }
        updateLimitLabel()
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

        let gear = Int(round(d("ctrl.gear", d("switch.gear", 0))))
        let gearName: String
        switch gear {
        case 4: gearName = "A 助力"
        case 1: gearName = "E 经济"
        case 2: gearName = "D 街道"
        case 3: gearName = "S 运动"
        case 5: gearName = "R 倒车"
        default: gearName = "P 驻车"
        }
        let maxPower = max(d("ctrl.max_power_w", 0), 1)
        let speed = d("ctrl.speed_kph", 0)
        let power = d("ctrl.power_w", 0)
        let limit = d("ctrl.max_speed_limit_kph", d("ctrl.max_speed_kph", 0))
        let rpm = d("ctrl.rpm", 0)
        let phase = d("ctrl.phase_current_a", 0)
        let phaseMax = d("ctrl.max_phase_current_a", 0)
        let torque = d("ctrl.torque_nm", 0)
        let dc = d("ctrl.dc_current_a", 0)
        let dcMax = d("ctrl.max_dc_current_a", 0)
        let uwork = d("ctrl.working_voltage_v", 0)
        let battV = d("battery.voltage_v", 0)
        let battA = d("battery.current_a", 0)
        let soc = d("battery.soc_pct", 0)
        let thr = d("hall.throttle_pct", 0)
        let hallV = d("hall.throttle_v", 0)
        let brake = d("hall.brake_pct", 0)
        let battTemp = d("battery.temp_c", 0)
        let ctrlTemp = d("sensor.controller_c", 0)
        let motorTemp = d("sensor.motor_c", 0)
        let rpmMax = max(1, rows["max_rpm"]?.value ?? 600)

        let values: [(String, String, Double?)] = [
            (has("ctrl.speed_kph") ? "\(i0(speed)) km/h" : "--",
             "档位 \(gearName) · 有效限速 \(i0(limit)) km/h",
             has("ctrl.speed_kph") && limit > 0 ? speed / limit : nil),
            (has("ctrl.power_w") ? "\(i0(power)) W" : "--",
             String(format: "峰值上限 %.0f W · 负载 %.0f%%", maxPower, min(100, abs(power) / maxPower * 100)),
             has("ctrl.power_w") ? abs(power) / maxPower : nil),
            (has("ctrl.rpm") ? "\(i0(rpm)) rpm" : "--",
             String(format: "扭矩 %.1f N·m · 步进平滑", torque),
             has("ctrl.rpm") ? rpm / rpmMax : nil),
            (has("ctrl.dc_current_a") ? "\(f1(dc)) A" : "--",
             dcMax > 0 ? String(format: "母线上限 %.0f A · 工作电压 %.0f V", dcMax, uwork) : "等待控制器参数",
             has("ctrl.dc_current_a") && dcMax > 0 ? dc / dcMax : nil),
            (has("ctrl.phase_current_a") ? "\(f1(phase)) A" : "--",
             phaseMax > 0 ? String(format: "相电流上限 %.0f A", phaseMax) : "等待控制器参数",
             has("ctrl.phase_current_a") && phaseMax > 0 ? phase / phaseMax : nil),
            (has("battery.voltage_v") ? "\(f1(battV)) V" : "--",
             String(format: "母线 %.1f A · SOC %.0f%%", battA, soc),
             has("battery.soc_pct") ? soc / 100 : nil),
            ("\(i0(thr))%", String(format: "霍尔 %.2f V · 刹车 %.0f%%", hallV, brake),
             has("hall.throttle_pct") ? thr / 100 : nil),
            (has("battery.temp_c") ? "\(f1(battTemp)) °C" : "--",
             String(format: "控制器 %.1f °C · 电机 %.1f °C", ctrlTemp, motorTemp),
             has("battery.temp_c") ? (battTemp + 10) / 80 : nil),
        ]
        for (idx, item) in values.enumerated() where idx < cards.count {
            cards[idx].set(value: item.0, sub: item.1, progress: item.2)
        }
    }

    func reset() {
        latest.removeAll()
        for c in cards { c.reset() }
    }
}
