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

    /// 实车 GD32 独立采样返回键：短按仅发 QKey BACK；长按 >= 1s 并保持住则挂入倒车 R 档，松手恢复。
    func backKeyPress() {
        backKeyHeld = true
        injectKeyDown(KEY_BACK)
        guard gearBeforeReverse == nil else { return }
        backLongWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.backKeyHeld, self.gearBeforeReverse == nil else { return }
            self.gearBeforeReverse = self.gearState
            self.gearState = 5
            self.refreshGearUI()
            self.pushStateNow()
            self.statusLabel.stringValue = "长按返回：进入倒车 R（松手恢复原档位）"
        }
        backLongWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func backKeyRelease() {
        backKeyHeld = false
        backLongWork?.cancel()
        backLongWork = nil
        injectKeyUp(KEY_BACK)
        if let prev = gearBeforeReverse {
            gearBeforeReverse = nil
            gearState = prev
            refreshGearUI()
            pushStateNow()
            statusLabel.stringValue = "松开返回：恢复 \(gearDisplayName(gearState))"
        }
    }

    func toggleTpms() {
        let cur = (state["tpms_on"] ?? "1") == "1"
        state["tpms_on"] = cur ? "0" : "1"
        refreshTpmsUI()
        pushStateNow()
        statusLabel.stringValue = cur ? "胎压传感器（TPMS）：已关闭" : "胎压传感器（TPMS）：已开启"
    }

    func tpmsSlidersChanged() {
        let fk = Int(round(tpmsFrontPressureSlider?.doubleValue ?? 220))
        let rk = Int(round(tpmsRearPressureSlider?.doubleValue ?? 230))
        let ft = Int(round(tpmsFrontTempSlider?.doubleValue ?? 32))
        let rt = Int(round(tpmsRearTempSlider?.doubleValue ?? 34))
        state["tpms_front_kpa"] = "\(fk)"
        state["tpms_rear_kpa"] = "\(rk)"
        state["tpms_front_c"] = "\(ft)"
        state["tpms_rear_c"] = "\(rt)"
        refreshTpmsUI()
        scheduleStatePush()
    }

    func refreshTpmsUI() {
        let on = (state["tpms_on"] ?? "1") == "1"
        let fk = Int(round(tpmsFrontPressureSlider?.doubleValue ?? Double(state["tpms_front_kpa"] ?? "220") ?? 220))
        let rk = Int(round(tpmsRearPressureSlider?.doubleValue ?? Double(state["tpms_rear_kpa"] ?? "230") ?? 230))
        let ft = Int(round(tpmsFrontTempSlider?.doubleValue ?? Double(state["tpms_front_c"] ?? "32") ?? 32))
        let rt = Int(round(tpmsRearTempSlider?.doubleValue ?? Double(state["tpms_rear_c"] ?? "34") ?? 34))
        tpmsToggleButton?.setOn(on)
        tpmsFrontReadout?.stringValue = String(format: "%.1f bar (%d kPa) · %d °C", Double(fk) / 100.0, fk, ft)
        tpmsRearReadout?.stringValue = String(format: "%.1f bar (%d kPa) · %d °C", Double(rk) / 100.0, rk, rt)
    }

    func toggleCharging() {
        let on = (state["charging"] ?? "0") != "1"
        state["charging"] = on ? "1" : "0"
        chargingButton?.setOn(on)
        pushStateNow()
        statusLabel.stringValue = on ? "充电状态：充电中（驻车 P 档显示充电动画）" : "充电状态：已断开"
    }

    func toggleFault(_ key: String, label: String) {
        let on = (state[key] ?? "0") != "1"
        state[key] = on ? "1" : "0"
        faultButtons[key]?.setOn(on)
        pushStateNow()
        statusLabel.stringValue = "故障注入：\(label) → \(on ? "触发" : "清除")"
    }

    func clearFaults() {
        for k in ["fault_mcu_uv", "fault_throttle", "fault_bms_ot",
                  "fault_sidestand", "fault_seat", "fault_tcs"] {
            state[k] = "0"
            faultButtons[k]?.setOn(false)
        }
        pushStateNow()
        statusLabel.stringValue = "故障注入：已全部清除"
    }

    @objc func customKeyClicked() {
        injectKey(KEY_CUSTOM, mode: 0, hold: 40)
        statusLabel.stringValue = String(format: "自定义按键 QKey 0x%x", KEY_CUSTOM)
    }

    // MARK: - 下 + SET 按住组合键（鼠标按住保持，松手/失焦松开）

    /// 按下：先按下「下」并保持，短暂间隔后再按住「SET」并保持（顺序不能反）；
    /// 期间不自动松开，由按钮 mouseUp 或窗口失焦触发 rescueComboUp()。
    /// - 自定义固件（zlink 皮肤 KeyService）：DOWN+SET 持续按住 >=5s 进入救砖/安全模式并确保 10086。
    /// - 原厂固件：Qt 层没有组合键判定；真机由 MCU 把 10s 组合翻成 OTA 键 KEY_OTA(0x1100232)，
    ///   Launcher 的 BaseWidget::app_key_ota 收到后再启动 p2ptoolserver。
    ///   这里在 SET 按下满 10s 时补发一次 KEY_OTA（不影响 5s 就触发的自定义固件），
    ///   随后自动发一次 wifi_p2p.connect 触发器（原厂 p2ptoolserver 还要等手机 Wi-Fi P2P 连上才监听 10086）。
    /// 关机/重开/复位时取消组合键所有延迟任务（尤其是 10s OTA 键后的 2.5s wifi_p2p connect 触发器），
    /// 避免旧回调落到下一轮开机（或误连到新启动的 p2ptoolserver）。
    func cancelRescueCombo() {
        rescueComboHeld = false
        rescueComboSetDownSent = false
        rescueComboOtaSent = false
        rescueComboGen &+= 1
        rescueComboSetDownWork?.cancel(); rescueComboSetDownWork = nil
        rescueComboReleaseWork?.cancel(); rescueComboReleaseWork = nil
        rescueComboOtaWork?.cancel(); rescueComboOtaWork = nil
        rescueComboP2pWork?.cancel(); rescueComboP2pWork = nil
        rescueComboButton?.setOn(false)
    }

    func rescueComboDown() {
        guard !rescueComboHeld else { return }
        rescueComboHeld = true
        rescueComboSetDownSent = false
        rescueComboOtaSent = false
        rescueComboGen &+= 1
        rescueComboSetDownWork?.cancel()
        rescueComboSetDownWork = nil
        rescueComboReleaseWork?.cancel()
        rescueComboReleaseWork = nil
        rescueComboOtaWork?.cancel()
        rescueComboOtaWork = nil
        rescueComboP2pWork?.cancel()
        rescueComboP2pWork = nil
        injectKeyDown(KEY_DOWN)  // 1) 先按下「下」保持住
        rescueComboButton?.setOn(true)
        statusLabel.stringValue = "按住组合键：下 已按下…（稍后按住 SET）"
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.rescueComboHeld, !self.rescueComboSetDownSent else { return }
            self.rescueComboSetDownWork = nil
            self.rescueComboSetDownSent = true
            self.injectKeyDown(KEY_SET)  // 2) 再按住「SET」（顺序不可反）
            self.statusLabel.stringValue = "按住组合键：下 + SET 保持中…（约 10 秒后松手；失焦自动松开）"
            // 3) SET 满 10 秒：补发 OTA 键（模拟 MCU 对组合键的翻译），只发一次
            let ota = DispatchWorkItem { [weak self] in
                guard let self = self, self.rescueComboHeld, self.rescueComboSetDownSent,
                      !self.rescueComboOtaSent else { return }
                self.rescueComboOtaWork = nil
                self.rescueComboOtaSent = true
                self.injectKey(KEY_OTA, mode: 0, hold: 60)
                self.statusLabel.stringValue = "按住 10 秒：已发 OTA 键 0x1100232（原厂固件 app_key_ota → 启动 p2ptoolserver）"
                // 4) 等 p2ptoolserver 起来后模拟手机 Wi-Fi P2P 连接（让它进入 listen 10086）
                let p2p = DispatchWorkItem { [weak self] in
                    guard let self = self, self.rescueComboOtaSent else { return }
                    self.rescueComboP2pWork = nil
                    self.sendTrigger(manifestID: "wifi_p2p", triggerID: "connect", arg: "",
                                     label: "模拟 Wi-Fi P2P 手机连接")
                }
                self.rescueComboP2pWork = p2p
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: p2p)
            }
            self.rescueComboOtaWork = ota
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: ota)
        }
        rescueComboSetDownWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// 松开：先松 SET 再松下；若 SET 还没到触发时间则取消定时并只松下。
    func rescueComboUp() {
        guard rescueComboHeld else { return }
        rescueComboHeld = false
        rescueComboSetDownWork?.cancel()
        rescueComboSetDownWork = nil
        rescueComboReleaseWork?.cancel()
        rescueComboReleaseWork = nil
        rescueComboOtaWork?.cancel()   // 未满 10s 松手：取消 OTA 键补发（已发出的 p2p 触发器不追回）
        rescueComboOtaWork = nil
        rescueComboButton?.setOn(false)
        if rescueComboSetDownSent {
            rescueComboSetDownSent = false
            injectKeyUp(KEY_SET)
            // keyinject 每 30ms 轮询 /tmp/sp/ae5.key，连续两次 KEY 会在同一轮询周期内互相覆盖、丢掉前一条
            // （实测 SET up 被 DOWN up 覆盖 → 固件一直以为 SET 还按着）。因此 SET 松开后隔 80ms 再松下，
            // 保证两条释放各自落进独立的轮询周期。gen 防止这 80ms 内再次按下时旧回调误松新按下的 DOWN。
            let gen = rescueComboGen
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.rescueComboGen == gen else { return }
                self.rescueComboReleaseWork = nil
                self.injectKeyUp(KEY_DOWN)
            }
            rescueComboReleaseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
        } else {
            injectKeyUp(KEY_DOWN)
        }
        statusLabel.stringValue = "组合键已松开（下 / SET）"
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
        startVehicleButton?.setOn(gearState != 0)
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
            // 真车启动/P 档键支持双向切换：行驶档再按直接挂回 P 档（切断油门并解除巡航）
            if cruiseOn { setCruise(false, push: false, reason: "挂回 P 档") }
            gearState = 0
            throttleSlider.doubleValue = 0
            throttleReturning = false
            state["throttle"] = "0"
            refreshGearUI()
            pushStateNow()
            statusLabel.stringValue = "已挂回 P 驻车档"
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
    /// 定速巡航开启时保持当前油门进度条和开度，不回零。
    func throttleEditingChanged(_ editing: Bool) {
        if editing {
            throttleReturning = false
            lastThrottleTick = Date()
        } else {
            lastThrottleTick = Date()
            if cruiseOn {
                throttleReturning = false
                let v = Int(round(throttleSlider.doubleValue))
                state["throttle"] = "\(v)"
                refreshThrottleReadout()
                pushStateNow()
                statusLabel.stringValue = "定速巡航保持油门 \(v)%（再次点击或捏刹车解除）"
            } else if gearState != 0 && throttleSlider.doubleValue > 0.5 {
                throttleReturning = true
                statusLabel.stringValue = "松开油门转把：回位中…（可随时再拧住）"
            } else {
                throttleReturning = false
            }
        }
    }

    // MARK: - 定速巡航（物理开关 → 保持油门进度条与开度；再次点击或捏刹车解除）

    func setCruise(_ on: Bool, push: Bool = true, reason: String? = nil) {
        let changed = (cruiseOn != on)
        cruiseOn = on
        state["cruise"] = on ? "1" : "0"
        cruiseButton?.setOn(on)
        if on {
            cruiseGear = gearState
            throttleReturning = false
            let v = Int(round(throttleSlider.doubleValue))
            state["throttle"] = "\(v)"
            refreshThrottleReadout()
        } else {
            cruiseGear = 0
            // 解除巡航后若滑块仍停在 >0% 且用户未拖住，平滑回零
            if gearState != 0 && throttleSlider.doubleValue > 0.5 && !(throttleSlider?.isDragging ?? false) {
                lastThrottleTick = Date()
                throttleReturning = true
            }
        }
        if push && changed { pushStateNow() }
        if !changed { return }
        if on {
            let v = Int(round(throttleSlider.doubleValue))
            let speed = Int(round(Double(telemetry["ctrl.speed_kph"] ?? "0") ?? 0))
            statusLabel.stringValue = "定速巡航开启：保持油门 \(v)%（约 \(max(10, speed)) km/h，再按或捏刹车解除）"
        } else {
            statusLabel.stringValue = "定速巡航解除\(reason.map { "（\($0)）" } ?? "")"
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

    // MARK: - 雷达 BSD 触发（左/右 · 远=黄常亮=1 / 近=红闪烁=2）

    func refreshRadarButtons() {
        let l = Int(state["bsd_left"] ?? "0") ?? 0
        let r = Int(state["bsd_right"] ?? "0") ?? 0
        radarButtons["left_far"]?.setOn(l == 1)
        radarButtons["left_near"]?.setOn(l == 2)
        radarButtons["right_far"]?.setOn(r == 1)
        radarButtons["right_near"]?.setOn(r == 2)
    }

    func setRadar(side: String, level: Int, label: String) {
        let key = side == "left" ? "bsd_left" : "bsd_right"
        let cur = Int(state[key] ?? "0") ?? 0
        let next = (cur == level) ? 0 : level
        state[key] = "\(next)"
        state["bsd_status"] = "1"
        refreshRadarButtons()
        pushStateNow()
        statusLabel.stringValue = next == 0 ? "雷达：\(label) 已关闭" : "雷达：\(label) 已触发"
    }

    func clearRadar() {
        state["bsd_left"] = "0"
        state["bsd_right"] = "0"
        state["bsd_status"] = "1"
        refreshRadarButtons()
        pushStateNow()
        statusLabel.stringValue = "雷达：已关闭全部盲区告警"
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
        // 下+SET 按住组合键：失焦立即松开（先松 SET 再松下），避免固件侧按键卡住
        if rescueComboHeld { rescueComboUp() }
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
                     "high_beam", "turn_left", "turn_right", "hazard", "ready", "auto_lamp", "cruise",
                     "charging", "bsd_left", "bsd_right", "bsd_status", "fcw", "rcw", "low_temp_warn", "abs_fault",
                     "tpms_on", "tpms_front_kpa", "tpms_rear_kpa", "tpms_front_c", "tpms_rear_c",
                     "fault_mcu_uv", "fault_throttle", "fault_bms_ot",
                     "fault_sidestand", "fault_seat", "fault_tcs"]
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
