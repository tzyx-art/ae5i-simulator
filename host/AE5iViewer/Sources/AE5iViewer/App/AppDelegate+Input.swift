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
        gearStatusLabel.stringValue = "\(name)\(suffix)"
        let dm = gearDriveMode(gearState)
        state["gear"] = "\(gearState)"
        state["drive_mode"] = "\(dm)"
        if gearState == 0 {
            throttleSlider.doubleValue = 0
            throttleReturning = false
            state["throttle"] = "0"
        }
        // 档位变化（含挂入 R / 回到 P）自动解除定速巡航。
        if cruiseOn && gearState != cruiseGear {
            setCruise(false, push: false, reason: "档位切换")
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
            pushStateNow()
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

    func expectedGearMax() -> Double {
        let maxCfg = controllerConfig["max_speed_kph"] ?? 47
        let maxRpm = controllerConfig["max_rpm"] ?? 600
        let sport = min(maxCfg, maxRpm / 12.0)
        switch gearState {
        case 4: return min(12, sport)
        case 1: return min(30, sport)
        case 2: return min(40, sport)
        case 3: return sport
        case 5: return min(7, sport)
        default: return 0
        }
    }

    func refreshThrottleReadout() {
        let thr = Int(round(throttleSlider.doubleValue))
        let maxS = expectedGearMax()
        let estS = Int(round(maxS * Double(thr) / 100.0))
        throttleValueLabel.stringValue = "\(thr)%"
        if gearState == 0 {
            throttleReadout.stringValue = "P 驻车：油门切断（按「启动」解除 P 后有效）"
        } else {
            throttleReadout.stringValue = "油门 \(thr)% → 目标 ≈ \(estS) km/h（\(gearDisplayName(gearState))，实际功率由控制器按行驶阻力计算）"
        }
    }

    @objc func throttleChanged() {
        throttleReturning = false
        lastThrottleTick = Date()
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

    /// 拖住油门 = 拧着转把不动；松手后由 tick 驱动缓慢回零（真实回位弹簧）。
    func throttleEditingChanged(_ editing: Bool) {
        if editing {
            throttleReturning = false
            lastThrottleTick = Date()
        } else {
            lastThrottleTick = Date()
            if gearState != 0 && throttleSlider.doubleValue > 0.5 {
                throttleReturning = true
                statusLabel.stringValue = "松开油门转把：回位中…（可随时再拧住）"
            } else {
                throttleReturning = false
            }
        }
    }

    // MARK: - 定速巡航（物理开关 → MCU/控制器插件，不注入 OEM 列表键）

    func setCruise(_ on: Bool, push: Bool = true, reason: String? = nil) {
        let changed = (cruiseOn != on)
        cruiseOn = on
        state["cruise"] = on ? "1" : "0"
        cruiseButton?.setOn(on)
        if on { cruiseGear = gearState } else { cruiseGear = 0 }
        if push && changed { pushStateNow() }
        if !changed { return }
        if on {
            let speed = Int(round(Double(telemetry["ctrl.speed_kph"] ?? "0") ?? 0))
            statusLabel.stringValue = "定速巡航开启：目标 \(max(10, speed)) km/h（控制器插件保持，油门可回零）"
        } else {
            statusLabel.stringValue = "定速巡航关闭\(reason.map { "（\($0)）" } ?? "")"
        }
    }

    @objc func toggleCruise() {
        if cruiseOn {
            setCruise(false, reason: "手动关闭")
            return
        }
        guard gearState != 0 else {
            statusLabel.stringValue = "定速巡航：当前 P 驻车，请先按「启动」并骑起来"
            return
        }
        guard gearState != 5, gearBeforeReverse == nil else {
            statusLabel.stringValue = "定速巡航：倒车档不可用"
            return
        }
        let speed = Double(telemetry["ctrl.speed_kph"] ?? "0") ?? 0
        guard speed >= 10.0 else {
            statusLabel.stringValue = String(format: "定速巡航：当前 %.0f km/h，需 ≥ 10 km/h 才能开启", speed)
            return
        }
        setCruise(true)
    }

    // MARK: - 左右刹车

    func refreshBrakeButtons() {
        let anyHeld = leftBrakeOn || rightBrakeOn
        leftBrakeButton?.setOn(leftBrakeOn)
        rightBrakeButton?.setOn(rightBrakeOn)
        let effective = anyHeld || brakePulsePending
        state["brake"] = effective ? "100" : "0"
    }

    /// 点击/按住刹车都立即下发 brake=100；松开立刻生效，最短保留 120ms 脉冲
    /// 以覆盖 guest 插件 50ms 轮询窗口（避免快速点按被 down/up 覆盖成 0）。
    func setBrake(left: Bool, on: Bool) {
        if on {
            brakeOffWork?.cancel()
            brakeOffWork = nil
            brakePulsePending = false
            let wasAny = leftBrakeOn || rightBrakeOn
            if left { leftBrakeOn = true } else { rightBrakeOn = true }
            if !wasAny { brakeDownAt = Date() }
            if cruiseOn { setCruise(false, push: false, reason: "刹车解除") }
            refreshBrakeButtons()
            pushStateNow()
            statusLabel.stringValue = "刹车按下（\(left ? "左" : "右")手，控制器目标速度 0）"
        } else {
            if left { leftBrakeOn = false } else { rightBrakeOn = false }
            let anyHeld = leftBrakeOn || rightBrakeOn
            if anyHeld {
                refreshBrakeButtons()
                pushStateNow()
                return
            }
            let elapsed = Date().timeIntervalSince(brakeDownAt)
            if elapsed >= 0.12 {
                brakePulsePending = false
                refreshBrakeButtons()
                pushStateNow()
                statusLabel.stringValue = "刹车松开"
            } else {
                // 点按：先让 guest 至少读到一次 brake=100，再下发松开。
                brakePulsePending = true
                refreshBrakeButtons()
                let delay = 0.12 - elapsed
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.brakeOffWork = nil
                    self.brakePulsePending = false
                    self.refreshBrakeButtons()
                    self.pushStateNow()
                    self.statusLabel.stringValue = "刹车松开"
                }
                brakeOffWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    /// 失焦/窗口切走：立即松开所有刹车、取消失控中的长按，避免按键卡住。
    func cancelHeldControlsOnFocusLoss() {
        brakeOffWork?.cancel()
        brakeOffWork = nil
        brakePulsePending = false
        let hadBrake = leftBrakeOn || rightBrakeOn || state["brake"] == "100"
        leftBrakeOn = false
        rightBrakeOn = false
        gearDownHeld = false
        gearDownLongWork?.cancel()
        gearDownLongWork = nil
        if let prev = gearBeforeReverse {
            gearBeforeReverse = nil
            gearState = prev
            refreshGearUI()
        }
        if hadBrake {
            refreshBrakeButtons()
            pushStateNow()
            statusLabel.stringValue = "窗口失焦：刹车已自动松开"
        }
    }

    @objc func leftBrakeDown() { setBrake(left: true, on: true) }
    @objc func leftBrakeUp() { setBrake(left: true, on: false) }
    @objc func rightBrakeDown() { setBrake(left: false, on: true) }
    @objc func rightBrakeUp() { setBrake(left: false, on: false) }

    // MARK: - 物理输入总线（串口 CTRL → /tmp/sp/controls）

    func pushStateNow() {
        let order = ["throttle", "brake", "gear", "drive_mode", "auto_hold", "big_light", "pos_light",
                     "high_beam", "turn_left", "turn_right", "hazard", "ready", "auto_lamp", "cruise"]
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
        lampButtons["high_beam"]?.setOn(state["high_beam"] == "1")
        lampButtons["low_beam"]?.setOn(state["big_light"] == "1" && state["high_beam"] != "1")
        lampButtons["hazard"]?.setOn(state["hazard"] == "1")
        lampButtons["turn_left"]?.setOn(state["turn_left"] == "1")
        lampButtons["turn_right"]?.setOn(state["turn_right"] == "1")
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
        refreshLampButtons(); pushStateNow()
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
        refreshLampButtons(); pushStateNow()
    }

    @objc func toggleHazard() {
        let on = state["hazard"] != "1"
        state["hazard"] = on ? "1" : "0"
        if on { state["turn_left"] = "0"; state["turn_right"] = "0" }
        refreshLampButtons(); pushStateNow()
    }
    @objc func toggleTurnLeft() {
        let on = state["turn_left"] != "1"
        state["turn_left"] = on ? "1" : "0"
        if on { state["turn_right"] = "0"; state["hazard"] = "0" }
        refreshLampButtons(); pushStateNow()
    }
    @objc func toggleTurnRight() {
        let on = state["turn_right"] != "1"
        state["turn_right"] = on ? "1" : "0"
        if on { state["turn_left"] = "0"; state["hazard"] = "0" }
        refreshLampButtons(); pushStateNow()
    }
}
