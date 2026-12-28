import AppKit
import Foundation

// OEM QKey 注入、档位/倒车/油门与车辆状态控制。
extension AppDelegate {
    // MARK: - 按键注入

    func injectKey(_ key: Int, mode: Int, hold: Int = 0) {
        keySeq &+= 1
        let line = "\(keySeq) \(key) \(mode) \(hold)"
        if !keyWriter.send(line) {
            statusLabel.stringValue = "SSH 未就绪，按键未发送（等待模拟器启动）"
            return
        }
        statusLabel.stringValue = String(format: "注入 QKey 0x%x mode=%d hold=%d", key, mode, hold)
    }

    func injectKeyDown(_ key: Int) { injectKey(key, mode: 1) }
    func injectKeyUp(_ key: Int) { injectKey(key, mode: 2) }

    @objc func sendCustomKeyClicked() {
        var s = customKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("0x") { s.removeFirst(2) }
        guard let key = Int(s, radix: 16), key > 0 else {
            statusLabel.stringValue = "自定义 QKey 无效：\(customKeyField.stringValue)"
            return
        }
        injectKey(key, mode: 0, hold: 40)
    }

    @objc func otaComboClicked() {
        statusLabel.stringValue = "OTA 组合键：按下 ▼ + SET，保持 5 秒…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            self.injectKeyDown(KEY_DOWN)
            usleep(300_000)
            self.injectKeyDown(KEY_SET)
            usleep(5_000_000)
            self.injectKeyUp(KEY_SET)
            self.injectKeyUp(KEY_DOWN)
            DispatchQueue.main.async { self.statusLabel.stringValue = "OTA 组合键已松开" }
        }
    }

    func sendMonitorKey(_ name: String, label: String? = nil) {
        let shown = label ?? name
        statusLabel.stringValue = "键盘发送：\(shown) (\(name))"
        window.makeKey()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = Monitor.command("sendkey \(name) 30", waitMs: 150) != nil
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.statusLabel.stringValue = ok ? "键盘发送：\(shown) (\(name))" : "键盘发送失败（监视器未就绪）：\(name)"
                if self.streaming && !self.busy { self.tick() }
            }
        }
    }

    // MARK: - 档位 / 倒车 / 油门

    func gearDisplayName(_ g: Int) -> String { gearNames[g] ?? "未知" }

    func refreshGearUI() {
        let rev = gearState == 5
        let base = rev ? (gearBeforeReverse ?? 2) : gearState
        let name = gearDisplayName(gearState)
        let suffix = rev ? "（松手恢复 \(gearDisplayName(base))）" : ""
        gearStatusLabel.stringValue = "当前档位：\(name)\(suffix)"
        let dm = gearDriveMode(gearState)
        state["gear"] = "\(gearState)"
        state["drive_mode"] = "\(dm)"
        scheduleStatePush()
        refreshThrottleReadout()
    }

    func gearDriveMode(_ g: Int) -> Int {
        switch g {
        case 4: return 0
        case 1: return 0
        case 2: return 1
        case 3: return 2
        case 5: return gearBeforeReverse.map { gearDriveMode($0) } ?? 1
        default: return 1
        }
    }

    func gearStep(_ delta: Int) {
        guard gearBeforeReverse == nil else { return }
        guard let idx = gearOrder.firstIndex(of: gearState) else {
            gearState = 2; refreshGearUI(); return
        }
        let next = min(gearOrder.count - 1, max(0, idx + delta))
        if next != idx {
            gearState = gearOrder[next]
            refreshGearUI()
            statusLabel.stringValue = "档位切换：\(gearDisplayName(gearState))"
        }
    }

    func gearDownPress() {
        if gearBeforeReverse != nil { return }
        gearDownHeld = true
        gearDownLongWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.gearDownHeld, self.gearBeforeReverse == nil else { return }
            self.gearBeforeReverse = self.gearState
            self.gearState = 5
            self.refreshGearUI()
            self.statusLabel.stringValue = "长按档位 −：进入倒车 R（松手恢复原档位）"
        }
        gearDownLongWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    func gearDownRelease() {
        gearDownHeld = false
        gearDownLongWork?.cancel()
        gearDownLongWork = nil
        if let prev = gearBeforeReverse {
            gearBeforeReverse = nil
            gearState = prev
            refreshGearUI()
            statusLabel.stringValue = "松开档位 −：恢复 \(gearDisplayName(gearState))"
        } else {
            gearStep(-1)
        }
    }

    func expectedGearMax() -> (Double, Double) {
        switch gearState {
        case 4: return (12, 600)
        case 1: return (30, 2500)
        case 2: return (55, 5000)
        case 3: return (95, 12000)
        case 5: return (7, 500)
        default: return (0, 0)
        }
    }

    func refreshThrottleReadout() {
        let thr = Int(round(throttleSlider.doubleValue))
        let (maxS, maxP) = expectedGearMax()
        let estS = Int(round(maxS * Double(thr) / 100.0))
        let estP = Int(round(maxP * Double(thr) / 100.0))
        throttleLabel.stringValue = "油门转把（霍尔 → 控制器 → MCU → 仪表）：\(thr)%"
        throttleReadout.stringValue = "油门 \(thr)% → 目标 ≈ \(estS) km/h · \(estP) W（\(gearDisplayName(gearState))）"
    }

    @objc func throttleChanged() {
        let v = Int(round(throttleSlider.doubleValue))
        state["throttle"] = "\(v)"
        refreshThrottleReadout()
        scheduleStatePush()
    }

    func setBrake(_ on: Bool) {
        state["brake"] = on ? "100" : "0"
        brakeButton.style(on ? "刹车中" : "刹车", on ? rgb(185, 28, 28) : rgb(100, 116, 139))
        scheduleStatePush()
        statusLabel.stringValue = on ? "刹车按下（控制器目标速度 0）" : "刹车松开"
    }

    func applyQuickScenario(_ name: String) {
        switch name {
        case "静止":
            throttleSlider.doubleValue = 0; state["throttle"] = "0"
            setBrake(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.setBrake(false) }
            statusLabel.stringValue = "场景：静止（油门 0 + 刹车减速）"
        case "城市 25":
            gearState = 2; gearBeforeReverse = nil
            throttleSlider.doubleValue = 50; state["throttle"] = "50"
            state["brake"] = "0"
            refreshGearUI(); refreshThrottleReadout(); scheduleStatePush()
            statusLabel.stringValue = "场景：城市街道 25 km/h（D 档 50% 油门）"
        case "高速 80":
            gearState = 3; gearBeforeReverse = nil
            throttleSlider.doubleValue = 84; state["throttle"] = "84"
            state["brake"] = "0"
            refreshGearUI(); refreshThrottleReadout(); scheduleStatePush()
            statusLabel.stringValue = "场景：高速 80 km/h（S 档 84% 油门）"
        case "低电量":
            state["battery"] = "12"; state["bms"] = "12"
            batterySlider.doubleValue = 12; batteryLabel.stringValue = "电量 12 %"
            state["range"] = "20"; rangeSlider.doubleValue = 20; rangeLabel.stringValue = "续航 20 km"
            scheduleStatePush()
            statusLabel.stringValue = "场景：低电量 12% / 续航 20 km"
        default: break
        }
    }

    // MARK: - 其他车辆状态

    func pushStateNow() {
        let order = ["throttle", "brake", "battery", "bms", "range", "gear", "drive_mode",
                     "voltage", "current", "motor_temp", "battery_temp", "odo", "trip",
                     "trip_h", "trip_min", "auto_hold", "big_light", "pos_light",
                     "high_beam", "turn_left", "turn_right", "hazard", "ready", "tcs", "auto_lamp"]
        let line = order.compactMap { k in state[k].map { "\(k)=\($0)" } }.joined(separator: " ")
        _ = stateWriter.send(line)
    }

    func scheduleStatePush() {
        guard !statePushPending else { return }
        statePushPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self = self else { return }
            self.statePushPending = false
            self.pushStateNow()
        }
    }

    @objc func batteryChanged() {
        let v = Int(round(batterySlider.doubleValue))
        state["battery"] = "\(v)"; state["bms"] = "\(v)"
        batteryLabel.stringValue = "电量 \(v) %"
        scheduleStatePush()
    }

    @objc func rangeChanged() {
        let v = Int(round(rangeSlider.doubleValue))
        state["range"] = "\(v)"
        rangeLabel.stringValue = "续航 \(v) km"
        scheduleStatePush()
    }

    func refreshLampButtons() {
        func set(_ key: String, _ on: Bool, _ title: String, _ onColor: NSColor, _ offColor: NSColor) {
            guard let b = lampButtons[key] else { return }
            b.style(on ? "\(title) ✓" : title, on ? onColor : offColor, fontSize: 10.5)
        }
        set("high_beam", state["high_beam"] == "1", "远光", rgb(202, 138, 4), rgb(100, 116, 139))
        set("hazard", state["hazard"] == "1", "双闪", rgb(220, 38, 38), rgb(100, 116, 139))
        set("turn_left", state["turn_left"] == "1", "左转向", rgb(217, 119, 6), rgb(100, 116, 139))
        set("turn_right", state["turn_right"] == "1", "右转向", rgb(217, 119, 6), rgb(100, 116, 139))
    }

    @objc func toggleHighBeam() {
        state["high_beam"] = (state["high_beam"] == "1") ? "0" : "1"
        refreshLampButtons(); scheduleStatePush()
    }
    @objc func toggleHazard() {
        let on = state["hazard"] != "1"
        state["hazard"] = on ? "1" : "0"
        if on { state["turn_left"] = "0"; state["turn_right"] = "0" }
        refreshLampButtons(); scheduleStatePush()
    }
    @objc func toggleTurnLeft() {
        let on = state["turn_left"] != "1"
        state["turn_left"] = on ? "1" : "0"
        if on { state["turn_right"] = "0"; state["hazard"] = "0" }
        refreshLampButtons(); scheduleStatePush()
    }
    @objc func toggleTurnRight() {
        let on = state["turn_right"] != "1"
        state["turn_right"] = on ? "1" : "0"
        if on { state["turn_left"] = "0"; state["hazard"] = "0" }
        refreshLampButtons(); scheduleStatePush()
    }

}
