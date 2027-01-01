import AppKit
import Foundation
import Darwin

// 启动日志轮询、HMP 取帧、串口控制/遥测状态与自测。
extension AppDelegate {
    func saveFrameTo(_ path: String, tag: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let res = readFrame(), let cg = makeCGImage(from: res.pixels) else {
                DispatchQueue.main.async { self?.vlog("selftest \(tag) frame-failed") }
                return
            }
            let rep = NSBitmapImageRep(cgImage: cg)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
            DispatchQueue.main.async { self?.vlog("selftest \(tag) frame-saved \(path)") }
        }
    }

    func runSelfTest() {
        vlog("selftest scheduled (waits for controlReady+streaming)")
        waitSelftestReady()
    }

    func waitSelftestReady() {
        guard qemu.running, controlReady, streaming else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitSelftestReady() }
            return
        }
        vlog("selftest ready controlReady=true streaming=true")
        if gearState == 0 {
            startOrReleasePark()
            vlog("selftest released P -> gear=\(gearState)")
        }
        throttleSlider.doubleValue = 60
        throttleChanged()
        vlog("selftest throttle=60 gear=\(gearState)")
        if ProcessInfo.processInfo.environment["AE5I_SELFTEST_CFG"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self else { return }
                self.vlog("selftest applying controller/battery config")
                self.controllerConfigChanged(["max_speed_kph": 45, "max_rpm": 560,
                                              "max_phase_current_a": 20, "max_dc_current_a": 30,
                                              "working_voltage_v": 72])
                self.batteryConfigChanged(["chemistry": 0, "nominal_voltage": 72, "full_voltage": 81,
                                           "empty_voltage": 60, "capacity_ah": 40, "soc_pct": 50,
                                           "range_km": 90, "internal_resistance_ohm": 0.12,
                                           "base_temp_c": 28, "temp_rise_per_amp": 0.08])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.4) { [weak self] in
                guard let self = self else { return }
                let t = self.telemetry
                self.vlog("selftest cfg telemetry limit=\(t["ctrl.max_speed_limit_kph"] ?? "nil") rpmMax=\(t["ctrl.max_rpm"] ?? "nil") phaseMax=\(t["ctrl.max_phase_current_a"] ?? "nil") dcMax=\(t["ctrl.max_dc_current_a"] ?? "nil") chem=\(t["battery.chemistry"] ?? "nil") cap=\(t["battery.capacity_ah"] ?? "nil") fullV=\(t["battery.full_voltage"] ?? "nil") soc=\(t["battery.soc_pct"] ?? "nil")")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self else { return }
            self.vlog("selftest throttle shot")
            self.saveFrameTo("/tmp/selftest_throttle.png", tag: "throttle")
            self.injectKey(KEY_DOWN, mode: 0, hold: 40)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.6) { [weak self] in
            guard let self = self else { return }
            let t = self.telemetry
            self.vlog("selftest telemetry speed=\(t["ctrl.speed_kph"] ?? "nil") power=\(t["ctrl.power_w"] ?? "nil") voltage=\(t["battery.voltage_v"] ?? "nil") current=\(t["battery.current_a"] ?? "nil") limit=\(t["ctrl.max_speed_limit_kph"] ?? "nil") cap=\(t["battery.capacity_ah"] ?? "nil")")
            self.sendTrigger(manifestID: "iphone_notify", triggerID: "notify", arg: "自测通知", label: "模拟通知")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.4) { [weak self] in
            guard let self = self else { return }
            self.saveFrameTo("/tmp/selftest_key.png", tag: "key")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self = self else { return }
            let t = self.telemetry
            self.vlog("selftest trigger telemetry phone_notify=\(t["phone.notify_count"] ?? "nil")")
            self.injectKey(KEY_BACK, mode: 0, hold: 40)  // 返回首页，避免后续换挡截图停在功能页
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.6) { [weak self] in
            self?.vlog("selftest gearDown press")
            self?.gearDownPress()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.6) { [weak self] in
            guard let self = self else { return }
            self.vlog("selftest long-press gear=\(self.gearState) expect=5")
            self.saveFrameTo("/tmp/selftest_reverse.png", tag: "reverse")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 11.8) { [weak self] in
            guard let self = self else { return }
            self.vlog("selftest pre-release gear=\(self.gearState) expect=5")
            self.gearDownRelease()
            self.vlog("selftest release gear=\(self.gearState) expect=2")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12.8) { [weak self] in
            guard let self = self else { return }
            self.throttleSlider.doubleValue = 0
            self.throttleChanged()
            self.vlog("selftest done")
        }
    }

    // MARK: - 控制器 / 电池插件参数下发

    func controllerConfigChanged(_ delta: [String: Double]) {
        for (k, v) in delta { controllerConfig[k] = v }
        vcuView?.syncConfig(controllerConfig)
        refreshThrottleReadout()
        scheduleConfigSend(plugin: "controller")
    }

    func batteryConfigChanged(_ cfg: [String: Double]) {
        batteryConfig = cfg
        batteryView?.syncConfig(batteryConfig)
        scheduleConfigSend(plugin: "battery")
    }

    func pushAllConfig() {
        configSendWork.values.forEach { $0.cancel() }
        configSendWork.removeAll()
        configSendGen["controller", default: 0] += 1
        configSendGen["battery", default: 0] += 1
        sendConfigWithRetry(plugin: "controller", generation: configSendGen["controller"] ?? 0)
        sendConfigWithRetry(plugin: "battery", generation: configSendGen["battery"] ?? 0)
    }

    /// 滑块连续拖动时合并下发：停止变化 120ms 后再发；每份配置间隔重发 3 次，
    /// 避免 guest 单核忙碌时串口 RX 偶发丢行导致 Host 显示与插件状态不一致。
    private func scheduleConfigSend(plugin: String) {
        configSendWork[plugin]?.cancel()
        let gen = (configSendGen[plugin] ?? 0) + 1
        configSendGen[plugin] = gen
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.configSendGen[plugin] == gen else { return }
            self.configSendWork[plugin] = nil
            self.sendConfigWithRetry(plugin: plugin, generation: gen)
        }
        configSendWork[plugin] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func sendConfigWithRetry(plugin: String, generation: Int) {
        let values = plugin == "controller" ? controllerConfig : batteryConfig
        sendConfig(plugin: plugin, values: values)
        for delay in [0.45, 1.1] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self,
                      self.controlReady,
                      self.configSendGen[plugin] == generation else { return }
                let latest = plugin == "controller" ? self.controllerConfig : self.batteryConfig
                self.sendConfig(plugin: plugin, values: latest)
            }
        }
    }

    private func sendConfig(plugin: String, values: [String: Double]) {
        guard controlReady else { return }
        let pairs = values.keys.sorted().map { key -> String in
            let v = values[key] ?? 0
            return String(format: "%@=%.4f", key, v)
        }.joined(separator: " ")
        guard !pairs.isEmpty else { return }
        _ = control.send("CFG \(plugin) \(pairs)")
    }

    // MARK: - 日志/取帧/控制状态

    func readBootLog() -> String {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: CONSOLE_LOG)) else { return "" }
        return String(data: d, encoding: .utf8) ?? ""
    }

    func updateConsoleAndControl() {
        let now = Date()
        if now.timeIntervalSince(lastConsoleCheck) >= 0.4 {
            lastConsoleCheck = now
            let log = readBootLog()
            let lines = log.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            let consoleText = lines.suffix(500).joined(separator: "\n")
            if consoleText != lastConsoleText, let scroll = consoleScrollView, let tv = consoleTextView {
                let clip = scroll.contentView
                let wasAtBottom = lastConsoleText.isEmpty
                    || (clip.bounds.origin.y + clip.bounds.height >= tv.frame.height - 12)
                tv.string = consoleText
                if let lm = tv.layoutManager, let tc = tv.textContainer {
                    lm.ensureLayout(for: tc)
                    let used = lm.usedRect(for: tc)
                    let width = max(scroll.contentSize.width, 1)
                    let height = max(scroll.contentSize.height, used.height + 6)
                    tv.frame = NSRect(x: 0, y: 0, width: width, height: height)
                }
                if wasAtBottom { tv.scrollToEndOfDocument(nil) }
                lastConsoleText = consoleText
            }
            let exits = log.components(separatedBy: "Launcher exited").count - 1
            if exits != launcherExitCount {
                launcherExitCount = exits
                vlog("launcher exit count=\(exits)")
            }
            /* 只认 init 给 Launcher 打的专属标记（其它服务崩满不会误报 Launcher crash loop） */
            let loopDisabled = log.contains("Launcher crash loop disabled")
            if loopDisabled != launcherCrashLoop {
                launcherCrashLoop = loopDisabled
                if loopDisabled { vlog("launcher crash loop disabled by init (5th crash within 4min after 4 restarts)") }
            }
            /* 以最近一次事件为准：exit 晚于最近一次 started Launcher 才算“当前已退出”，
             * 避免瞬态崩溃重启成功后仍一直显示已退出 */
            let lastExit = log.range(of: "Launcher exited", options: .backwards)?.lowerBound
            let lastStart = log.range(of: "started Launcher", options: .backwards)?.lowerBound
            let dead: Bool
            if let le = lastExit {
                dead = (lastStart == nil) || (le > lastStart!)
            } else {
                dead = false
            }
            if dead != launcherDead {
                launcherDead = dead
                deadBanner.isHidden = !dead || tabControl.selectedIndex != 0
                if dead {
                    vlog("detected Launcher exit in console log")
                    statusLabel.stringValue = "Launcher 已退出：屏幕停在最后一帧（所选固件自身缺陷，模拟器原样保留）"
                }
            }
            if streaming && !controlReady && qemu.running {
                connLabel.stringValue = "控制通道：等待固件用户态初始化串口…"
                connLabel.textColor = GlassColor.amber
            }
        }
    }

    @objc func tabChanged() {
        let segment = tabControl.selectedIndex
        let dashboard = segment == 0
        let controllerTab = segment == 1
        imageView.isHidden = !dashboard
        screenBackdrop?.isHidden = !dashboard
        vcuView.isHidden = !controllerTab
        batteryView?.isHidden = segment != 2
        if dashboard {
            loadingLabel.isHidden = shownEver || previewActive || streaming
            deadBanner.isHidden = !launcherDead
            if vncHasFrame { renderLatestVNCFrame() } else { pumpFrameNow() }
            statusLabel.stringValue = "仪表界面：左侧显示所选固件的 1024×600 真实画面"
        } else if controllerTab {
            loadingLabel.isHidden = true
            deadBanner.isHidden = true
            if !telemetry.isEmpty { vcuView.update(telemetry) }
            statusLabel.stringValue = "控制器界面：左侧设置限速 / 相电流 / 母线电流 / 工作电压，右侧观察霍尔 → 控制器 → 电池 → MCU 实时遥测"
        } else {
            loadingLabel.isHidden = true
            deadBanner.isHidden = true
            if !telemetry.isEmpty { batteryView?.update(telemetry) }
            statusLabel.stringValue = "电池界面：设置化学体系 / 额定电压 / 容量 / SOC / 续航，右侧观察电池插件实时输出"
        }
    }

    func pumpFrameNow() {
        guard streaming, !busy, qemu.running else { return }
        if vncReady || vncHasFrame { renderLatestVNCFrame(); return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = readFrame()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.busy = false
                self.handle(res)
            }
        }
    }

    // MARK: - VNC 增量帧通道

    /// VNCFrameClient 主线程回调：只保存最新快照并合并渲染请求，
    /// 避免 QEMU 短时间连发多个 FramebufferUpdate 时主线程堆积大量 NSImage。
    func receiveVNCFrame(_ data: Data) {
        vncFrameSeq &+= 1
        lastVNCFrameAt = Date()
        if !vncLoggedFirstFrame {
            vncLoggedFirstFrame = true
            let nz = data.reduce(0) { $0 + ($1 != 0 ? 1 : 0) }
            vlog("vnc first frame bytes=\(data.count) nonzero=\(nz) black=\(isBlackBGRA(data))")
        }
        latestVNCFrame = data
        vncHasFrame = true
        guard !vncRenderQueued else { return }
        vncRenderQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.vncRenderQueued = false
            self.renderLatestVNCFrame()
        }
    }

    /// 把最新 VNC 帧直接画到仪表页（BGRA → CGImage，无磁盘、无 PPM 解析）。
    func renderLatestVNCFrame() {
        guard tabControl.selectedIndex == 0,
              let data = latestVNCFrame, vncHasFrame else { return }
        if isBlackBGRA(data) {
            if !shownEver {
                loadingLabel.isHidden = false
            }
            return
        }
        shownEver = true
        loadingLabel.isHidden = true
        if let cg = makeBGRAImage(from: data) {
            imageView.image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(W), height: CGFloat(H)))
        }
    }

    /// 油门转把回位弹簧：松手后 ~3.3 秒线性回零；期间允许用户再次拖住。
    func stepThrottleReturn() {
        guard throttleReturning || throttleSlider?.isDragging == true else {
            lastThrottleTick = Date()
            return
        }
        let now = Date()
        let dt = min(0.1, max(0, now.timeIntervalSince(lastThrottleTick)))
        lastThrottleTick = now
        if throttleSlider.isDragging { return }
        if cruiseOn {
            throttleReturning = false
            return
        }
        if gearState == 0 {
            throttleReturning = false
            throttleSlider.doubleValue = 0
            state["throttle"] = "0"
            refreshThrottleReadout()
            return
        }
        let v = max(0, throttleSlider.doubleValue - dt * 30.0)
        throttleSlider.doubleValue = v
        if v <= 0.01 {
            throttleSlider.doubleValue = 0
            throttleReturning = false
            state["throttle"] = "0"
            refreshThrottleReadout()
            pushStateNow()
            statusLabel.stringValue = cruiseOn ? "油门已回到 0%（定速巡航保持目标车速）" : "油门已回到 0%"
        } else {
            state["throttle"] = "\(Int(round(v)))"
            refreshThrottleReadout()
            scheduleStatePush()
        }
    }

    func tick() {
        updateConsoleAndControl()
        stepThrottleReturn()
        if !qemu.running && !monitorAliveAtStart { return }
        let now0 = Date()
        if now0.timeIntervalSince(lastQemuProbe) >= 0.25 {
            lastQemuProbe = now0
            let alive = Monitor.probe()
            if alive != qemuReady { qemuReady = alive }
        }
        if busy { return }
        if previewActive { updateBootPreview() }
        if !streaming {
            let now = Date()
            guard now.timeIntervalSince(lastLogCheck) >= 0.03 else { return }
            lastLogCheck = now
            let log = readBootLog()
            let trusted = monitorAliveAtStart || !log.isEmpty
            guard trusted else { return }
            if log.contains("first_frame") {
                if previewActive || !shownEver { vlog("first_frame -> live streaming") }
                previewActive = false
                streaming = true
                if vncHasFrame { renderLatestVNCFrame() }
            } else if log.contains("bootanim_start") {
                if !previewActive && !splashGrabbed { startBootPreview() }
                return
            } else if log.contains("bootlogo_done") && !splashGrabbed && !previewActive {
                splashGrabbed = true
                busy = true
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let res = readFrame()
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.busy = false
                        if let res = res, !res.black, let cg = makeCGImage(from: res.pixels) {
                            self.shownEver = true
                            self.loadingLabel.isHidden = true
                            self.imageView.image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(W), height: CGFloat(H)))
                        }
                    }
                }
                return
            } else {
                return
            }
        }
        // 软件性能优化：控制器/VCU 页可见或窗口不可见时，不抓取 1024×600 framebuffer。
        let dashboardVisible = tabControl.selectedIndex == 0
        if !dashboardVisible || window.isMiniaturized || !window.isVisible {
            return
        }
        // 正常路径：VNC 增量帧由 VNCFrameClient 主动回调，tick 不再发 HMP screendump，
        // 避免每帧 1.8MB PPM 写盘 + 暂停 vCPU（之前界面卡顿的根因）。
        if vncReady || vncHasFrame {
            return
        }
        // 兼容外部旧 QEMU（没有 -vnc）：退回 HMP 30fps 取帧。
        let now = Date()
        guard now.timeIntervalSince(lastFrameReadAt) >= 0.030 else { return }
        lastFrameReadAt = now
        busy = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = readFrame()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.busy = false
                self.handle(res)
            }
        }
    }

    func handle(_ res: (pixels: Data, black: Bool)?) {
        let now = Date()
        if let res = res {
            if res.black {
                if !shownEver {
                    loadingLabel.isHidden = tabControl.selectedIndex != 0
                    if now.timeIntervalSince(startTime) > 25, now.timeIntervalSince(lastKick) > 6 {
                        _ = Monitor.command("sendkey f1 100", waitMs: 12)
                        lastKick = now
                        pendingF4 = now.addingTimeInterval(2.0)
                        statusLabel.stringValue = "等待仪表首帧重绘…"
                    }
                }
                if let f4 = pendingF4, now >= f4 { _ = Monitor.command("sendkey f4 100", waitMs: 12); pendingF4 = nil }
            } else {
                shownEver = true
                loadingLabel.isHidden = true
                if let cg = makeCGImage(from: res.pixels) {
                    let img = NSImage(cgImage: cg, size: NSSize(width: CGFloat(W), height: CGFloat(H)))
                    imageView.image = img
                }
                if pendingF4 != nil { _ = Monitor.command("sendkey f4 100", waitMs: 12); pendingF4 = nil }
            }
        } else if !shownEver {
            loadingLabel.isHidden = tabControl.selectedIndex != 0
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        control.stop()
        qemu.stop()
        NSApp.terminate(nil)
    }
}
