import AppKit
import Foundation

// 仅在 AE5I_UITEST=1 时运行：用合成 NSEvent 直接驱动真实按钮/滑块视图，
// 验证启动解 P、油门回位、定速巡航保持、刹车即时触发/失焦取消以及 VNC 画面刷新延迟。
extension AppDelegate {
    private func fmt(_ v: Double, _ decimals: Int = 0) -> String {
        String(format: "%.\(decimals)f", v)
    }

    func runUITest() {
        vlog("uitest scheduled")
        waitUITestReady()
    }

    private func waitUITestReady() {
        guard qemu.running, controlReady, streaming, vncHasFrame,
              let d = latestVNCFrame, !isBlackBGRA(d) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitUITestReady() }
            return
        }
        vlog("uitest ready frames=\(vncFrameSeq)")
        if ProcessInfo.processInfo.environment["AE5I_SCROLLTEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.consoleScrollTest() }
            return
        }
        if ProcessInfo.processInfo.environment["AE5I_LAMPTEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.lamptestBegin() }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.uitestStart() }
    }

    private func lamptestBegin() {
        lamptestNext(name: "turn_left", key: "turn_left", button: lampButtons["turn_left"], settleTo: "0")
    }

    private func lamptestNext(name: String, key: String, button: PadButton?, settleTo: String) {
        guard let button = button else { return }
        let baseline = latestVNCFrame
        let t0 = Date()
        sendPad(button, down: true)
        sendPad(button, down: false)
        vlog("lamptest \(name) first click state=\(state[key] ?? "nil")")
        var maxDiff = 0
        var polls = 0
        func sample() {
            polls += 1
            let d = frameDiff(baseline, latestVNCFrame, region: nil, threshold: 100000)
            if d > maxDiff { maxDiff = d }
            if Date().timeIntervalSince(t0) < 2.0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { sample() }
            } else {
                saveLatestVNC("/tmp/lamptest_\(name)_on.png")
                vlog("lamptest \(name) on visual maxSampledDiff=\(maxDiff) polls=\(polls)")
                // 关闭回到基线
                sendPad(button, down: true)
                sendPad(button, down: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self = self else { return }
                    self.vlog("lamptest \(name) off state=\(self.state[key] ?? "nil")")
                    switch name {
                    case "turn_left": self.lamptestNext(name: "turn_right", key: "turn_right", button: self.lampButtons["turn_right"], settleTo: "0")
                    case "turn_right": self.lamptestNext(name: "hazard", key: "hazard", button: self.lampButtons["hazard"], settleTo: "0")
                    default:
                        self.vlog("lamptest done")
                        NSApp.terminate(nil)
                    }
                }
            }
        }
        let work = DispatchWorkItem { sample() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func mouseEvent(_ type: NSEvent.EventType, at p: NSPoint) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    }

    private func sendPad(_ button: PadButton, down: Bool) {
        let p = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        guard let ev = mouseEvent(down ? .leftMouseDown : .leftMouseUp, at: p) else { return }
        if down { button.mouseDown(with: ev) } else { button.mouseUp(with: ev) }
    }

    private func sliderPoint(_ slider: GlassSlider, fraction: CGFloat) -> NSPoint {
        let usable = max(1, slider.bounds.width - 18)
        let p = NSPoint(x: 9 + usable * fraction, y: slider.bounds.midY)
        return slider.convert(p, to: nil)
    }

    private func saveLatestVNC(_ path: String) {
        guard let d = latestVNCFrame, let cg = makeBGRAImage(from: d),
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }

    private func uitestStart() {
        let baseline = latestVNCFrame
        let t0 = Date()
        let gear0 = gearState
        sendPad(startVehicleButton, down: true)
        sendPad(startVehicleButton, down: false)
        let sg = state["gear"] ?? "nil"
        vlog("uitest start down gear \(gear0)->\(gearState) stateGear=\(sg) status=\(statusLabel.stringValue)")
        waitVisualChange(baseline: baseline, t0: t0, tag: "start", region: nil, threshold: 1500) { [weak self] ms, diff in
            self?.vlog("uitest start visualChange ms=\(self?.fmt(ms) ?? "") diff=\(diff)")
            self?.uitestThrottle()
        }
    }

    /// 比较最新 VNC 帧与动作前基线；整屏按 4 字节采样，指定区域按像素比较。
    private func frameDiff(_ a: Data?, _ b: Data?, region: CGRect?, threshold: Int) -> Int {
        guard let a = a, let b = b, a.count == b.count, a.count >= W * H * 4 else { return 0 }
        var count = 0
        if let r = region {
            let x0 = max(0, Int(r.minX)), x1 = min(W, Int(r.maxX))
            let y0 = max(0, Int(r.minY)), y1 = min(H, Int(r.maxY))
            a.withUnsafeBytes { pa in b.withUnsafeBytes { pb in
                let baseA = pa.bindMemory(to: UInt8.self).baseAddress!, baseB = pb.bindMemory(to: UInt8.self).baseAddress!
                for y in y0..<y1 {
                    let row = y * W * 4
                    for x in x0..<x1 {
                        let i = row + x * 4
                        if baseA[i] != baseB[i] || baseA[i+1] != baseB[i+1] || baseA[i+2] != baseB[i+2] {
                            count += 1
                            if count >= threshold { return }
                        }
                    }
                }
            }}
        } else {
            a.withUnsafeBytes { pa in b.withUnsafeBytes { pb in
                let baseA = pa.bindMemory(to: UInt8.self).baseAddress!, baseB = pb.bindMemory(to: UInt8.self).baseAddress!
                var i = 0
                while i + 3 < a.count {
                    if baseA[i] != baseB[i] || baseA[i+1] != baseB[i+1] || baseA[i+2] != baseB[i+2] {
                        count += 1
                        if count >= threshold { break }
                    }
                    i += 16
                }
            }}
        }
        return count
    }

    private func waitVisualChange(baseline: Data?, t0: Date, tag: String, region: CGRect?, threshold: Int,
                                  deadline: TimeInterval = 2.5, done: @escaping (Double, Int) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            guard let self = self else { return }
            let d = self.frameDiff(baseline, self.latestVNCFrame, region: region, threshold: threshold)
            if d >= threshold {
                done(Date().timeIntervalSince(t0) * 1000.0, d)
            } else if Date().timeIntervalSince(t0) > deadline {
                self.vlog("uitest \(tag) visualChange timeout diff=\(d)")
                done(Date().timeIntervalSince(t0) * 1000.0, d)
            } else {
                self.waitVisualChange(baseline: baseline, t0: t0, tag: tag, region: region, threshold: threshold, deadline: deadline, done: done)
            }
        }
    }

    private func uitestThrottle() {
        let down = sliderPoint(throttleSlider, fraction: 0.6)
        if let ev = mouseEvent(.leftMouseDown, at: down) { throttleSlider.mouseDown(with: ev) }
        let thr0 = throttleSlider.doubleValue
        let st = state["throttle"] ?? "nil"
        vlog("uitest throttle drag value=\(fmt(thr0)) state=\(st) gear=\(gearState)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            guard let self = self else { return }
            let sp = self.telemetry["ctrl.speed_kph"] ?? "nil"
            let pw = self.telemetry["ctrl.power_w"] ?? "nil"
            let can = (Double(sp) ?? 0) >= 10
            self.vlog("uitest throttle speed=\(sp) power=\(pw) canCruise=\(can)")
            let baseline = self.latestVNCFrame
            let t0 = Date()
            self.sendPad(self.cruiseButton, down: true)
            self.sendPad(self.cruiseButton, down: false)
            let cr = self.state["cruise"] ?? "nil"
            let tg = self.telemetry["ctrl.cruise_speed_kph"] ?? "nil"
            self.vlog("uitest cruise click on=\(self.cruiseOn) stateCruise=\(cr) target=\(tg)")
            self.waitVisualChange(baseline: baseline, t0: t0, tag: "cruise",
                                  region: CGRect(x: 360, y: 400, width: 300, height: 90), threshold: 20, deadline: 1.5) { ms, diff in
                self.vlog("uitest cruise visualChange ms=\(self.fmt(ms)) diff=\(diff)")
                self.uitestReleaseThrottle()
            }
        }
    }

    private func uitestReleaseThrottle() {
        let up = sliderPoint(throttleSlider, fraction: 0.6)
        if let ev = mouseEvent(.leftMouseUp, at: up) { throttleSlider.mouseUp(with: ev) }
        vlog("uitest throttle release returning=\(throttleReturning) slider=\(fmt(throttleSlider.doubleValue, 1))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            self.vlog("uitest throttle spring +0.5s slider=\(self.fmt(self.throttleSlider.doubleValue, 1)) returning=\(self.throttleReturning)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) { [weak self] in
            guard let self = self else { return }
            let sl = self.fmt(self.throttleSlider.doubleValue, 1)
            let sp = self.telemetry["ctrl.speed_kph"] ?? "nil"
            let tg = self.telemetry["ctrl.cruise_speed_kph"] ?? "nil"
            self.vlog("uitest throttle spring +3.7s slider=\(sl) returning=\(self.throttleReturning) cruise=\(self.cruiseOn) speed=\(sp) target=\(tg) frames=\(self.vncFrameSeq)")
            self.saveLatestVNC("/tmp/uitest_cruise.png")
            self.uitestBrake()
        }
    }

    private func uitestBrake() {
        let t0 = Date()
        sendPad(leftBrakeButton, down: true)
        let br = state["brake"] ?? "nil"
        vlog("uitest brake down immediateState=\(br) afterMs=\(fmt(Date().timeIntervalSince(t0) * 1000, 1))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self else { return }
            let sp = self.telemetry["ctrl.speed_kph"] ?? "nil"
            let tg = self.telemetry["ctrl.cruise_speed_kph"] ?? "nil"
            self.vlog("uitest brake +1.2s braked speed=\(sp) target=\(tg) cruise=\(self.cruiseOn) active=\(self.telemetry["ctrl.cruise_active"] ?? "nil")")
            self.sendPad(self.leftBrakeButton, down: false)
            let br2 = self.state["brake"] ?? "nil"
            self.vlog("uitest brake up state=\(br2)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self else { return }
                self.sendPad(self.rightBrakeButton, down: true)
                let before = self.state["brake"] ?? "nil"
                self.cancelHeldControlsOnFocusLoss()
                let after = self.state["brake"] ?? "nil"
                self.vlog("uitest focusloss brake \(before)->\(after) left=\(self.leftBrakeOn) right=\(self.rightBrakeOn)")
                self.vlog("uitest done frames=\(self.vncFrameSeq)")
                NSApp.terminate(nil)
            }
        }
    }

    /// 自测底部运行日志滚轮：构造真实 scrollWheel NSEvent 直接投递给窗口（绕过系统辅助功能权限），
    /// 验证上滚后偏移减小、再下滚回到底部跟随。
    func consoleScrollTest() {
        guard let sv = consoleScrollView, let tv = consoleTextView else {
            vlog("scrolltest no console scroll view")
            NSApp.terminate(nil)
            return
        }
        let before = sv.contentView.bounds.origin.y
        let contentH = tv.frame.height
        let visibleH = sv.contentSize.height
        vlog("scrolltest before offset=\(fmt(before,1)) content=\(fmt(contentH,1)) visible=\(fmt(visibleH,1))")
        guard contentH > visibleH + 10 else {
            vlog("scrolltest FAIL not scrollable")
            NSApp.terminate(nil)
            return
        }
        let centerWin = sv.convert(NSPoint(x: sv.bounds.midX, y: sv.bounds.midY), to: nil)
        let screenPt = window.convertPoint(toScreen: centerWin)
        let screenH = NSScreen.screens.first?.frame.height ?? 1080
        let cgPt = CGPoint(x: screenPt.x, y: screenH - screenPt.y)

        func sendWheel(_ dy: Int32) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                   wheel1: dy, wheel2: 0, wheel3: 0) else { return }
            cg.location = cgPt
            if let ev = NSEvent(cgEvent: cg) {
                sv.scrollWheel(with: ev)
            }
        }
        sendWheel(120)
        sendWheel(120)
        sendWheel(120)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self else { return }
            let up = sv.contentView.bounds.origin.y
            let atBottomAfterUp = (up + sv.contentSize.height >= tv.frame.height - 12)
            self.vlog("scrolltest after wheel-up offset=\(self.fmt(up,1)) atBottom=\(atBottomAfterUp)")
            sendWheel(-160)
            sendWheel(-160)
            sendWheel(-160)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                let down = sv.contentView.bounds.origin.y
                let atBottom = (down + sv.contentSize.height >= tv.frame.height - 12)
                self.vlog("scrolltest after wheel-down offset=\(self.fmt(down,1)) bottom=\(atBottom)")
                let pass = up < before - 5 && !atBottomAfterUp && atBottom
                self.vlog("scrolltest \(pass ? "PASS" : "FAIL")")
                NSApp.terminate(nil)
            }
        }
    }

}
