import AppKit
import Foundation

// OEM QKey 注入、档位/倒车/启动解 P/油门/左右刹车/灯光、物理输入总线与插件触发器。
extension AppDelegate {
    // MARK: - 按键注入（串口控制通道 KEY → /tmp/sp/ae5.key）

    func injectKey(_ key: Int, mode: Int, hold: Int = 0) {
        keySeq &+= 1
        let line = "KEY \(keySeq) \(key) \(mode) \(hold)"
        guard controlReady, control.send(line) else {
            statusLabel.stringValue = "控制通道未就绪，按键未发送（等待固件初始化 / 串口连接）"
            return
        }
        statusLabel.stringValue = String(format: "注入 QKey 0x%x mode=%d hold=%d", key, mode, hold)
    }

    func injectKeyDown(_ key: Int) { injectKey(key, mode: 1) }
    func injectKeyUp(_ key: Int) { injectKey(key, mode: 2) }

    @objc func customKeyClicked() {
        injectKey(KEY_CUSTOM, mode: 0, hold: 40)
        statusLabel.stringValue = String(format: "自定义按键 QKey 0x%x", KEY_CUSTOM)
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

    // MARK: - 启动解除 P 档 / 档位 / 倒车 / 油门

    func gearDisplayName(_ g: Int) -> String { gearNames[g] ?? "未知" }

    func refreshGearUI() {
        let rev = gearState == 5
        let base = rev ? (gearBeforeReverse ?? 2) : gearState
        let name = gearDisplayName(gearState)
        let suffix = rev ? "（松手恢复 \(gearDisplayName(base))）" : (gearState == 0 ? "（按「启动」解除 P 档）" : "")
        gearStatusLabel.stringValue = "当前档位：\(name)\(suffix)"
        let dm = gearDriveMode(gearState)
        state["gear"] = "\(gearState)"
        state["drive_mode"] = "\(dm)"
        if gearState == 0 {
            throttleSlider.doubleValue = 0
            state["throttle"] = "0"
        }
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

    @objc func startOrReleasePark() {
        if gearBeforeReverse != nil { return }
        if gearState == 0 {
            gearState = gearBeforeStart
            refreshGearUI()
            statusLabel.stringValue = "启动：解除 P 档 → \(gearDisplayName(gearState))"
        } else {
            statusLabel.stringValue = "已启动，当前 \(gearDisplayName(gearState))"
        }
    }

    func gearStep(_ delta: Int) {
        guard gearBeforeReverse == nil else { return }
        if gearState == 0 {
            statusLabel.stringValue = "当前 P 驻车，请先按右手「启动（解除 P 档）」"
            return
        }
        guard let idx = gearOrder.firstIndex(of: gearState) else {
            gearState = gearBeforeStart; refreshGearUI(); return
        }
        let next = min(gearOrder.count - 1, max(0, idx + delta))
        if next != idx {
            gearState = gearOrder[next]
            refreshGearUI()
            statusLabel.stringValue = "档位切换：\(gearDisplayName(gearState))"
        }
    }

    @objc func gearUpClicked() { gearStep(+1) }

    @objc func gearDownPress() {
        if gearState == 0 {
            statusLabel.stringValue = "当前 P 驻车，请先按右手「启动（解除 P 档）」"
            return
        }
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

    @objc func gearDownRelease() {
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
        if gearState == 0 {
            throttleReadout.stringValue = "P 驻车：油门切断（按「启动」解除 P 后有效）"
        } else {
            throttleReadout.stringValue = "油门 \(thr)% → 目标 ≈ \(estS) km/h · \(estP) W（\(gearDisplayName(gearState))）"
        }
    }

    @objc func throttleChanged() {
        if gearState == 0 {
            throttleSlider.doubleValue = 0
            state["throttle"] = "0"
            refreshThrottleReadout()
            scheduleStatePush()
            statusLabel.stringValue = "P 驻车：请先按右手「启动（解除 P 档）」再拧油门"
            return
        }
        let v = Int(round(throttleSlider.doubleValue))
        state["throttle"] = "\(v)"
        refreshThrottleReadout()
        scheduleStatePush()
    }

    // MARK: - 左右刹车

    func refreshBrakeButtons() {
        let on = leftBrakeOn || rightBrakeOn
        leftBrakeButton?.style(leftBrakeOn ? "左刹车 ✓ 刹车中" : "左刹车",
                               leftBrakeOn ? rgb(185, 28, 28) : rgb(100, 116, 139))
        rightBrakeButton?.style(rightBrakeOn ? "右刹车 ✓ 刹车中" : "右刹车",
                                rightBrakeOn ? rgb(185, 28, 28) : rgb(100, 116, 139))
        state["brake"] = on ? "100" : "0"
    }

    func setBrake(left: Bool, on: Bool) {
        if left { leftBrakeOn = on } else { rightBrakeOn = on }
        refreshBrakeButtons()
        scheduleStatePush()
        let any = leftBrakeOn || rightBrakeOn
        statusLabel.stringValue = any ? "刹车按下（\(left ? "左" : "右")手，控制器目标速度 0）" : "刹车松开"
    }

    @objc func leftBrakeDown() { setBrake(left: true, on: true) }
    @objc func leftBrakeUp() { setBrake(left: true, on: false) }
    @objc func rightBrakeDown() { setBrake(left: false, on: true) }
    @objc func rightBrakeUp() { setBrake(left: false, on: false) }

    // MARK: - 物理输入总线（串口 CTRL → /tmp/sp/controls）

    func pushStateNow() {
        let order = ["throttle", "brake", "gear", "drive_mode", "auto_hold", "big_light", "pos_light",
                     "high_beam", "turn_left", "turn_right", "hazard", "ready", "auto_lamp"]
        let line = "CTRL " + order.compactMap { k in state[k].map { "\(k)=\($0)" } }.joined(separator: " ")
        _ = control.send(line)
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

    // MARK: - 插件触发器（manifest.json 动态按钮 → TRIGGER → 插件 on_trigger）

    func sendTrigger(manifestID: String, triggerID: String, arg: String, label: String) {
        triggerSeq &+= 1
        let line = "TRIGGER \(triggerSeq) \(manifestID) \(triggerID) \(arg)"
        guard controlReady, control.send(line) else {
            statusLabel.stringValue = "控制通道未就绪，触发器未发送：\(label)"
            return
        }
        statusLabel.stringValue = "插件触发器 → \(label)（插件 \(manifestID).\(triggerID)）"
    }

    // MARK: - 灯光

    func refreshLampButtons() {
        func set(_ key: String, _ on: Bool, _ title: String, _ onColor: NSColor, _ offColor: NSColor) {
            guard let b = lampButtons[key] else { return }
            b.style(on ? "\(title) ✓" : title, on ? onColor : offColor, fontSize: 10.5)
        }
        let high = state["high_beam"] == "1"
        let low = state["big_light"] == "1" && !high
        // 未点亮时也保留各自的深色底，不再统一变灰融进背景。
        set("high_beam", high, "远光", rgb(245, 158, 11), rgb(105, 72, 18))
        set("low_beam", low, "近光", rgb(234, 179, 8), rgb(102, 86, 16))
        set("hazard", state["hazard"] == "1", "双闪", rgb(239, 68, 68), rgb(116, 34, 48))
        set("turn_left", state["turn_left"] == "1", "左转向灯", rgb(234, 88, 12), rgb(112, 78, 24))
        set("turn_right", state["turn_right"] == "1", "右转向灯", rgb(234, 88, 12), rgb(112, 78, 24))
    }

    /// 远光/近光按真实开关逻辑：远光需近光点亮；近光点亮时关闭远光。
    @objc func toggleHighBeam() {
        let on = state["high_beam"] != "1"
        if on {
            state["high_beam"] = "1"
            state["big_light"] = "1"
            statusLabel.stringValue = "灯光：远光开启"
        } else {
            state["high_beam"] = "0"
            state["big_light"] = "0"
            statusLabel.stringValue = "灯光：关闭"
        }
        refreshLampButtons(); scheduleStatePush()
    }

    @objc func toggleLowBeam() {
        let lowOn = state["big_light"] == "1" && state["high_beam"] != "1"
        if lowOn {
            state["big_light"] = "0"
            state["high_beam"] = "0"
            statusLabel.stringValue = "灯光：关闭"
        } else {
            state["big_light"] = "1"
            state["high_beam"] = "0"
            statusLabel.stringValue = "灯光：近光开启"
        }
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
