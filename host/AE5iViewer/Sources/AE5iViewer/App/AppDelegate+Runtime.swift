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
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self else { return }
            self.vlog("selftest throttle shot")
            self.saveFrameTo("/tmp/selftest_throttle.png", tag: "throttle")
            self.injectKey(KEY_DOWN, mode: 0, hold: 40)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.6) { [weak self] in
            guard let self = self else { return }
            let t = self.telemetry
            self.vlog("selftest telemetry speed=\(t["ctrl.speed_kph"] ?? "nil") power=\(t["ctrl.power_w"] ?? "nil") voltage=\(t["battery.voltage_v"] ?? "nil") current=\(t["battery.current_a"] ?? "nil")")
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
            consoleLabel.stringValue = lines.suffix(5).joined(separator: "\n")
            let dead = log.contains("Launcher exited")
            if dead != launcherDead {
                launcherDead = dead
                deadBanner.isHidden = !dead || vcuView.isHidden == false
                if dead {
                    vlog("detected Launcher exit in console log")
                    statusLabel.stringValue = "Launcher 已退出：屏幕停在最后一帧（真实固件模式复现固件 CFCP 二次 open 缺陷）"
                }
            }
            if streaming && !controlReady && qemu.running {
                connLabel.stringValue = "控制通道：等待固件用户态初始化串口…"
                connLabel.textColor = rgb(245, 184, 88)
            }
        }
    }

    @objc func tabChanged() {
        let dashboard = tabControl.selectedSegment == 0
        imageView.isHidden = !dashboard
        vcuView.isHidden = dashboard
        if dashboard {
            loadingLabel.isHidden = shownEver || previewActive || streaming
            deadBanner.isHidden = !launcherDead
            pumpFrameNow()
            statusLabel.stringValue = "仪表界面：左侧显示所选固件的 1024×600 真实画面"
        } else {
            loadingLabel.isHidden = true
            deadBanner.isHidden = true
            if !telemetry.isEmpty { vcuView.update(telemetry) }
            statusLabel.stringValue = "控制器 / VCU 界面：推动油门，观察霍尔 → 控制器 → 电池 → MCU 实时遥测（暂停取帧以节省 Host CPU）"
        }
    }

    func pumpFrameNow() {
        guard streaming, !busy, qemu.running else { return }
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

    func tick() {
        updateConsoleAndControl()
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
        let dashboardVisible = vcuView.isHidden
        if !dashboardVisible || window.isMiniaturized || !window.isVisible {
            return
        }
        // 与车机一致按 ~30fps 取帧（tick 33ms），避免为空闲窗口做无意义合成。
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
                    loadingLabel.isHidden = vcuView.isHidden == false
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
            loadingLabel.isHidden = vcuView.isHidden == false
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        control.stop()
        qemu.stop()
        NSApp.terminate(nil)
    }
}
