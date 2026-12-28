import AppKit
import Foundation

/// 控制器（VCU）/ 后台数据界面：展示底层插件信号（油门、控制器、电池、温度、ABS/TCS、TPMS、通知）。
/// 位于左侧主画面区域，与默认仪表界面通过顶部分段控件切换；显示该页时 Host 停止抓取 framebuffer，降低软件自身占用。
final class VcuDashboardView: NSView {
    private struct Card {
        let card: GlassCard
        let value: NSTextField
        let sub: NSTextField
        var lastValue: String = "\u{0}"
        var lastSub: String = "\u{0}"
    }
    private var cards: [Card] = []
    private var latest: [String: String] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildsCards()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildsCards() {
        let cols = 3, rows = 4
        let gap: CGFloat = 12
        let cardW = (bounds.width - CGFloat(cols - 1) * gap) / CGFloat(cols)
        let cardH = (bounds.height - CGFloat(rows - 1) * gap) / CGFloat(rows)
        let titles = ["车速", "电机功率", "电池电压", "母线电流", "控制器输出", "油门 / 刹车",
                      "电池 SOC / 续航", "电池 / 环境温度", "电机 / 控制器温度", "ABS / TCS",
                      "胎压 / 胎温", "iPhone 通知"]
        for i in 0..<(cols * rows) {
            let col = i % cols
            let row = i / cols
            let x = CGFloat(col) * (cardW + gap)
            let y = bounds.height - CGFloat(row + 1) * cardH - CGFloat(row) * gap
            let card = GlassCard(frame: NSRect(x: x, y: y, width: cardW, height: cardH),
                                 radius: 18, tint: NSColor(calibratedRed: 0.10, green: 0.22, blue: 0.42, alpha: 0.30))
            let cv = card.contentView

            let title = glassLabel(titles[i].uppercased(), x: 16, y: cardH - 30, w: cardW - 32, h: 16,
                                   font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                                   color: rgb(148, 163, 184))
            cv.addSubview(title)

            let value = glassLabel("--", x: 16, y: 46, w: cardW - 32, h: 40,
                                   font: NSFont.monospacedDigitSystemFont(ofSize: 27, weight: .bold),
                                   color: .white)
            cv.addSubview(value)

            let sub = glassLabel("等待插件遥测…", x: 16, y: 14, w: cardW - 32, h: 30,
                                 font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
                                 color: rgb(148, 163, 184), lines: 2)
            cv.addSubview(sub)

            addSubview(card)
            cards.append(Card(card: card, value: value, sub: sub))
        }
    }

    func update(_ telemetry: [String: String]) {
        latest = telemetry
        func d(_ key: String, _ fallback: Double = 0) -> Double {
            guard let s = telemetry[key], let v = Double(s) else { return fallback }
            return v
        }
        func intStr(_ v: Double) -> String { String(format: "%.0f", v) }
        func one(_ v: Double) -> String { String(format: "%.1f", v) }
        func has(_ key: String) -> Bool { telemetry[key] != nil }

        let gear = Int(round(d("switch.gear", 0)))
        let gearName: String
        switch gear {
        case 4: gearName = "A 助力"
        case 1: gearName = "E 经济"
        case 2: gearName = "D 街道"
        case 3: gearName = "S 运动"
        case 5: gearName = "R 倒车"
        default: gearName = "P 驻车"
        }

        let soc = d("battery.soc_pct", 0)
        let range = d("battery.range_km", 0)
        let speed = d("ctrl.speed_kph", 0)
        let power = d("ctrl.power_w", 0)
        let maxPower = max(d("ctrl.max_power_w", 0), 1)
        let voltage = d("battery.voltage_v", 0)
        let current = d("battery.current_a", 0)
        let rpm = d("ctrl.rpm", 0)
        let phase = d("ctrl.phase_current_a", 0)
        let torque = d("ctrl.torque_nm", 0)
        let throttle = d("hall.throttle_pct", 0)
        let hallV = d("hall.throttle_v", 0)
        let brake = d("hall.brake_pct", 0)
        let battTemp = d("battery.temp_c", 0)
        let ambient = d("sensor.ambient_c", 0)
        let motorTemp = d("sensor.motor_c", 0)
        let ctrlTemp = d("sensor.controller_c", 0)
        let absFault = d("chassis.abs_fault", 0) > 0.5
        let absOff = d("chassis.abs_off", 0) > 0.5
        let absActive = d("chassis.abs_active", 0) > 0.5
        let tcsOn = d("chassis.tcs_enabled", 1) > 0.5
        let tcsActive = d("chassis.tcs_active", 0) > 0.5
        let fkpa = d("tpms.front_kpa", 0)
        let rkpa = d("tpms.rear_kpa", 0)
        let ftemp = d("tpms.front_c", 0)
        let rtemp = d("tpms.rear_c", 0)
        let notifyCount = Int(round(d("phone.notify_count", 0)))
        let callActive = d("phone.call_active", 0) > 0.5

        let absText = absFault ? "ABS 故障" : (absOff ? "ABS 关闭" : (absActive ? "ABS 介入" : "ABS 正常"))
        let tcsText = tcsOn ? (tcsActive ? "TCS 介入中" : "TCS 开启") : "TCS 关闭"

        var values: [(String, String)] = []
        values.append((has("ctrl.speed_kph") ? "\(intStr(speed)) km/h" : "--", "档位 \(gearName) · 限速 \(intStr(d("ctrl.max_speed_kph"))) km/h"))
        values.append((has("ctrl.power_w") ? "\(intStr(power)) W" : "--", String(format: "目标/max %.0f W · 负载 %.0f%%", maxPower, min(100, abs(power) / maxPower * 100))))
        values.append((has("battery.voltage_v") ? "\(one(voltage)) V" : "--", "SOC \(intStr(soc))% · 续航 \(intStr(range)) km"))
        values.append((has("battery.current_a") ? "\(one(current)) A" : "--", String(format: "电池功率 %.0f W · 内阻压降 %.2f V", power, abs(current) * 0.08)))
        values.append((has("ctrl.rpm") ? "\(intStr(rpm)) rpm" : "--", "相电流 \(one(phase)) A · 扭矩 \(one(torque)) N·m"))
        values.append(("\(intStr(throttle))%", String(format: "霍尔 %.2f V · 刹车 %.0f%%", hallV, brake)))
        values.append(("\(intStr(soc))%", "续航 \(intStr(range)) km · 电池 \(one(voltage)) V"))
        values.append(("\(one(battTemp)) ℃", "环境 \(one(ambient)) ℃ · 电机 \(one(motorTemp)) ℃"))
        values.append(("\(one(motorTemp)) ℃", "控制器 \(one(ctrlTemp)) ℃ · 环境 \(one(ambient)) ℃"))
        values.append((absText, "\(tcsText) · 制动 \(intStr(brake))%"))
        values.append(("\(intStr(fkpa))/\(intStr(rkpa)) kPa", "胎温 前 \(one(ftemp)) ℃ · 后 \(one(rtemp)) ℃（配置默认值）"))
        values.append((callActive ? "来电中" : "通知 \(notifyCount) 条", "右侧「插件触发器」模拟通知/来电/挂断"))

        for (i, pair) in values.enumerated() where i < cards.count {
            if cards[i].lastValue != pair.0 {
                cards[i].lastValue = pair.0
                cards[i].value.stringValue = pair.0
            }
            if cards[i].lastSub != pair.1 {
                cards[i].lastSub = pair.1
                cards[i].sub.stringValue = pair.1
            }
        }
    }

    func reset() {
        latest.removeAll()
        for i in cards.indices {
            cards[i].lastValue = "\u{0}"
            cards[i].lastSub = "\u{0}"
            cards[i].value.stringValue = "--"
            cards[i].sub.stringValue = "等待插件遥测…"
        }
    }
}
