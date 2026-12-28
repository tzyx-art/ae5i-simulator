import AppKit
import Foundation
import Darwin

// 启动日志轮询、HMP 取帧、SSH 状态通道与自测。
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
        vlog("selftest scheduled (waits for sshReady+streaming)")
        waitSelftestReady()
    }

    func waitSelftestReady() {
        guard qemu.running, sshReady, streaming else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitSelftestReady() }
            return
        }
        vlog("selftest ready sshReady=true streaming=true")
        if gearState == 0 {
            startOrReleasePark()
            vlog("selftest released P -> gear=\(gearState)")
        }
        throttleSlider.doubleValue = 60
        throttleChanged()
        vlog("selftest throttle=60 gear=\(gearState)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.vlog("selftest throttle shot")
            self?.saveFrameTo("/tmp/selftest_throttle.png", tag: "throttle")
            self?.injectKey(KEY_DOWN, mode: 0, hold: 40)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) { [weak self] in
            self?.saveFrameTo("/tmp/selftest_key.png", tag: "key")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.6) { [weak self] in
            self?.injectKey(KEY_BACK, mode: 0, hold: 40)  // 返回首页，避免后续换挡截图停在功能页
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.2) { [weak self] in
            self?.vlog("selftest gearDown press")
            self?.gearDownPress()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.2) { [weak self] in
            guard let self = self else { return }
            self.vlog("selftest long-press gear=\(self.gearState) expect=5")
            self.saveFrameTo("/tmp/selftest_reverse.png", tag: "reverse")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 11.4) { [weak self] in
            guard let self = self else { return }
            self.vlog("selftest pre-release gear=\(self.gearState) expect=5")
            self.gearDownRelease()
            self.vlog("selftest release gear=\(self.gearState) expect=2")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12.5) { [weak self] in
            guard let self = self else { return }
            self.throttleSlider.doubleValue = 0
            self.throttleChanged()
            self.vlog("selftest done")
        }
    }

    // MARK: - 日志/取帧

    func readBootLog() -> String {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: CONSOLE_LOG)) else { return "" }
        return String(data: d, encoding: .utf8) ?? ""
    }

    func updateConsoleAndSSH() {
        let now = Date()
        if now.timeIntervalSince(lastConsoleCheck) >= 0.4 {
            lastConsoleCheck = now
            let log = readBootLog()
            let lines = log.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            consoleLabel.stringValue = lines.suffix(4).joined(separator: "\n")
            let dead = log.contains("Launcher exited")
            if dead != launcherDead {
                launcherDead = dead
                deadBanner.isHidden = !dead
                if dead {
                    vlog("detected Launcher exit in console log")
                    statusLabel.stringValue = "Launcher 已退出：屏幕停在最后一帧（真实固件模式复现固件 CFCP 二次 open 缺陷）"
                }
            }
        }
        if now.timeIntervalSince(lastSSHCheck) >= 0.5 {
            lastSSHCheck = now
            if streaming && qemu.running {
                // 提前把两条常驻 SSH 管道都拉起；0 0 0 0 会被 keyinject 忽略，只用于预热连接。
                if !keyWriter.isAlive { _ = keyWriter.send("0 0 0 0") }
                if !stateWriter.isAlive { _ = stateWriter.send("throttle=0") }
            }
            let alive = keyWriter.isAlive && stateWriter.isAlive
            if alive != sshReady {
                sshReady = alive
                connLabel.stringValue = alive ? "SSH 控制：已连接（按键 + CFCP 状态/油门）" : "SSH 控制：连接中…"
                connLabel.textColor = alive ? rgb(74, 222, 128) : rgb(245, 184, 88)
                if alive { pushStateNow() }
            }
        }
    }

    func tick() {
        updateConsoleAndSSH()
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
                    loadingLabel.isHidden = false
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
            loadingLabel.isHidden = false
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        qemu.stop()
        NSApp.terminate(nil)
    }
}
