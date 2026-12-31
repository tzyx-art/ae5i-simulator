import AppKit
import Foundation

// 本地 HTTP 调试接口 + 结构化日志：供 AI/脚本排查固件故障。
// 端点（均加 /api 前缀也可用）：
//   GET  /health                  存活状态
//   GET  /state                   运行状态、Host 物理输入 state、遥测、配置、固件信息
//   GET  /telemetry               仅 guest 遥测 key=value
//   GET  /logs?source=all|host|console|qemu&lines=200&grep=xxx
//   GET  /screenshot.png          最新 VNC 仪表帧 PNG
//   POST /input                   注入物理输入：{"action":"turn_left"} 或 {"state":{"throttle":"60","turn_left":"1"}}
//   POST /config                  修改控制器/电池插件参数：{"plugin":"controller","values":{"max_speed_kph":80}}
extension AppDelegate {
    func resetHostLog() {
        hostLogLock.lock()
        hostLogLines.removeAll(keepingCapacity: true)
        hostLogLock.unlock()
        try? "".write(toFile: HOST_LOG_PATH, atomically: true, encoding: .utf8)
    }

    func appendHostLog(_ line: String) {
        hostLogLock.lock()
        hostLogLines.append(line)
        if hostLogLines.count > 4000 { hostLogLines.removeFirst(hostLogLines.count - 4000) }
        hostLogLock.unlock()
        if let data = (line + "\n").data(using: .utf8) {
            if let fh = FileHandle(forWritingAtPath: HOST_LOG_PATH) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: URL(fileURLWithPath: HOST_LOG_PATH))

            }
        }
    }

    func startDebugServer() {
        let port = debugServer.start(preferredPort: 19353) { [weak self] req in
            guard let self = self else { return DebugHTTPResponse.text("shutting down\n", status: 503) }
            return self.handleDebugHTTP(req)
        }
        if let port = port {
            vlog("debug http server listening on 127.0.0.1:\(port) (GET /state /logs /screenshot.png; POST /input)")
        } else {
            vlog("debug http server failed to bind 127.0.0.1:19353..19364")
        }
    }

    private func normalizedDebugPath(_ p: String) -> String {
        if p == "/api" { return "/" }
        if p.hasPrefix("/api/") { return String(p.dropFirst(4)) }
        return p
    }

    private func tailLines(path: String, maxLines: Int, grep: String?) -> [String] {
        guard maxLines > 0, let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let maxBytes: UInt64 = 512 * 1024
        let end = fh.seekToEndOfFile()
        let start = end > maxBytes ? end - maxBytes : 0
        fh.seek(toFileOffset: start)
        var data = fh.readDataToEndOfFile()
        if start > 0, let nl = data.firstIndex(of: 0x0A) {
            data = data[data.index(after: nl)...]
        }
        var lines = String(data: data, encoding: .utf8)?
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\r")) } ?? []
        if let g = grep?.lowercased(), !g.isEmpty {
            lines = lines.filter { $0.lowercased().contains(g) }
        }
        if lines.count > maxLines { lines = Array(lines.suffix(maxLines)) }
        return lines
    }

    private func debugSnapshot() -> [String: Any] {
        var out: [String: Any] = [:]
        let snap: () -> Void = { [self] in
            var s: [String: Any] = [:]
            s["qemuRunning"] = qemu.running
            if let p = qemu.process { s["qemuPid"] = Int(p.processIdentifier) }
            s["streaming"] = streaming
            s["controlReady"] = controlReady
            s["vncReady"] = vncReady
            s["vncHasFrame"] = vncHasFrame
            s["vncFrameSeq"] = vncFrameSeq
            s["uptimeSec"] = Int(Date().timeIntervalSince(startTime))
            if let bin = selectedBIN { s["firmware"] = bin.lastPathComponent }
            s["firmwareOverlay"] = overlayInitrd?.path ?? ""
            s["overlayBuilding"] = overlayBuilding
            s["fullSimMode"] = SimPaths.isFullSimMode
            s["otaFlashing"] = otaFlashing
            s["lanIP"] = FullSimFlashStore.localLANIPv4()
            if let fs = fullSimStore?.state { s["flashState"] = fs.asDictionary }
            s["selectedTab"] = tabControl?.selectedIndex ?? -1
            s["status"] = statusLabel?.stringValue ?? ""
            s["gearState"] = gearState
            s["gearBeforeReverse"] = gearBeforeReverse ?? -1
            s["cruiseOn"] = cruiseOn
            s["leftBrakeOn"] = leftBrakeOn
            s["rightBrakeOn"] = rightBrakeOn
            s["throttleSlider"] = throttleSlider?.doubleValue ?? 0
            s["throttleReturning"] = throttleReturning
            s["state"] = state
            s["telemetry"] = telemetry
            s["controllerConfig"] = controllerConfig
            s["batteryConfig"] = batteryConfig
            s["debugPort"] = Int(debugServer.port)
            if let sv = consoleScrollView, let tv = consoleTextView {
                let visible = sv.contentSize.height
                let content = tv.frame.height
                let offset = sv.contentView.bounds.origin.y
                s["consoleVisibleHeight"] = Double(visible)
                s["consoleContentHeight"] = Double(content)
                s["consoleOffsetY"] = Double(offset)
                s["consoleScrollable"] = content > visible + 1
                s["consoleAtBottom"] = offset + visible >= content - 12
            }
            out = s
        }
        if Thread.isMainThread { snap() } else { DispatchQueue.main.sync(execute: snap) }
        return out
    }

    func handleDebugHTTP(_ req: DebugHTTPRequest) -> DebugHTTPResponse {
        let path = normalizedDebugPath(req.path)
        if req.method == "GET" && (path == "/" || path == "/health") {
            return DebugHTTPResponse.json([
                "ok": true,
                "service": "ae5i-simulator-debug",
                "port": Int(debugServer.port),
                "endpoints": ["/state", "/telemetry", "/logs", "/screenshot.png", "/flash_state", "POST /input", "POST /config", "POST /fault", "POST /factory_reset"]
            ])
        }
        if req.method == "GET" && (path == "/state" || path == "/status") {
            return DebugHTTPResponse.json(debugSnapshot())
        }
        if req.method == "GET" && path == "/telemetry" {
            var tel: [String: String] = [:]
            let read: () -> Void = { tel = self.telemetry }
            if Thread.isMainThread { read() } else { DispatchQueue.main.sync(execute: read) }
            return DebugHTTPResponse.json(["telemetry": tel])
        }
        if req.method == "GET" && path == "/logs" {
            let source = (req.query["source"] ?? "all").lowercased()
            let lines = min(2000, max(1, Int(req.query["lines"] ?? "200") ?? 200))
            let grep = req.query["grep"]
            if source == "all" {
                let host = tailLines(path: HOST_LOG_PATH, maxLines: lines, grep: grep)
                let console = tailLines(path: CONSOLE_LOG, maxLines: lines, grep: grep)
                let qemu = tailLines(path: "/tmp/ae5i-qemu.log", maxLines: lines, grep: grep)
                return DebugHTTPResponse.json([
                    "sources": ["host": host, "console": console, "qemu": qemu],
                    "lines": lines,
                    "grep": grep ?? ""
                ])
            }
            let p: String
            switch source {
            case "host": p = HOST_LOG_PATH
            case "console": p = CONSOLE_LOG
            case "qemu": p = "/tmp/ae5i-qemu.log"
            default: return DebugHTTPResponse.json(["error": "unknown source \(source)"], status: 400)
            }
            let arr = tailLines(path: p, maxLines: lines, grep: grep)
            return DebugHTTPResponse.json(["source": source, "count": arr.count, "lines": arr])
        }
        if req.method == "GET" && (path == "/screenshot.png" || path == "/screenshot") {
            var frame: Data?
            let read: () -> Void = { if self.vncHasFrame { frame = self.latestVNCFrame } }
            if Thread.isMainThread { read() } else { DispatchQueue.main.sync(execute: read) }
            guard let d = frame, let cg = makeBGRAImage(from: d),
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                return DebugHTTPResponse.text("no frame yet\n", status: 503)
            }
            return DebugHTTPResponse(status: 200, reason: "OK", contentType: "image/png", body: png)
        }
        if req.method == "POST" && path == "/config" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let plugin = obj["plugin"] as? String, (plugin == "controller" || plugin == "battery") else {
                return DebugHTTPResponse.json(["error": "body: {\"plugin\":\"controller|battery\",\"values\":{...}}"], status: 400)
            }
            guard let rawValues = obj["values"] as? [String: Any], !rawValues.isEmpty else {
                return DebugHTTPResponse.json(["error": "missing values object"], status: 400)
            }
            var delta: [String: Double] = [:]
            for (k, raw) in rawValues {
                if let d = raw as? Double { delta[k] = d }
                else if let i = raw as? Int { delta[k] = Double(i) }
                else if let s = raw as? String, let d = Double(s) { delta[k] = d }
            }
            var result: [String: Any] = ["ok": true, "plugin": plugin, "applied": delta]
            let apply: () -> Void = { [self] in
                if plugin == "controller" {
                    controllerConfigChanged(delta)
                    result["config"] = controllerConfig
                } else {
                    var cfg = batteryConfig
                    for (k, v) in delta { cfg[k] = v }
                    batteryConfigChanged(cfg)
                    result["config"] = batteryConfig
                }
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.sync(execute: apply) }
            return DebugHTTPResponse.json(result)
        }
        if req.method == "GET" && path == "/flash_state" {
            var body: [String: Any] = ["fullSimMode": SimPaths.isFullSimMode]
            let read: () -> Void = {
                body["otaFlashing"] = self.otaFlashing
                body["lanIP"] = FullSimFlashStore.localLANIPv4()
                if let fs = self.fullSimStore?.state { body["flashState"] = fs.asDictionary }
            }
            if Thread.isMainThread { read() } else { DispatchQueue.main.sync(execute: read) }
            return DebugHTTPResponse.json(body)
        }
        if req.method == "POST" && path == "/factory_reset" {
            guard SimPaths.isFullSimMode else {
                return DebugHTTPResponse.json(["ok": false, "error": "not in full-sim mode"], status: 400)
            }
            var clearUserdata = true
            if let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
               let c = obj["clear_userdata"] as? Bool {
                clearUserdata = c
            }
            let kick: () -> Void = { [self] in self.factoryResetClicked(clearUserdata: clearUserdata) }
            if Thread.isMainThread { kick() } else { DispatchQueue.main.sync(execute: kick) }
            return DebugHTTPResponse.json(["ok": true, "clear_userdata": clearUserdata])
        }
        if req.method == "POST" && path == "/fault" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let cmd = obj["cmd"] as? String,
                  ["kill_launcher", "restart_launcher", "crash_loop"].contains(cmd) else {
                return DebugHTTPResponse.json(["error": "body: {\"cmd\":\"kill_launcher|restart_launcher|crash_loop\"}"], status: 400)
            }
            var ok = false
            let sendIt: () -> Void = { [self] in
                ok = self.control.sendFault(cmd)
            }
            if Thread.isMainThread { sendIt() } else { DispatchQueue.main.sync(execute: sendIt) }
            return DebugHTTPResponse.json(["ok": ok, "cmd": cmd], status: ok ? 200 : 503)
        }
        if req.method == "POST" && path == "/input" {
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] else {
                return DebugHTTPResponse.json(["error": "body must be JSON object"], status: 400)
            }
            var result: [String: Any] = ["ok": true, "applied": []]
            let apply: () -> Void = { [self] in
                var applied: [String] = []
                if let action = obj["action"] as? String {
                    applied.append("action:\(action)")
                    switch action {
                    case "start": startOrReleasePark()
                    case "cruise": toggleCruise()
                    case "turn_left": toggleTurnLeft()
                    case "turn_right": toggleTurnRight()
                    case "hazard": toggleHazard()
                    case "high_beam": toggleHighBeam()
                    case "low_beam": toggleLowBeam()
                    case "gear_up": gearUpClicked()
                    case "gear_down": gearDownPress(); gearDownRelease()
                    case "brake_left_down": leftBrakeDown()
                    case "brake_left_up": leftBrakeUp()
                    case "brake_right_down": rightBrakeDown()
                    case "brake_right_up": rightBrakeUp()
                    case "focus_loss": cancelHeldControlsOnFocusLoss()
                    default: result["warning"] = "unknown action \(action)"
                    }
                }
                if let patch = obj["state"] as? [String: Any] {
                    let allowed = ["throttle", "brake", "gear", "drive_mode", "auto_hold", "big_light", "pos_light",
                                   "high_beam", "turn_left", "turn_right", "hazard", "ready", "auto_lamp", "cruise",
                                   "charging", "bsd_left", "bsd_right", "bsd_status", "fcw", "rcw", "low_temp_warn", "abs_fault"]
                    for (k, raw) in patch where allowed.contains(k) {
                        let v: String
                        if let d = raw as? Double { v = String(Int(d.rounded())) } else if let i = raw as? Int { v = "\(i)" } else { v = "\(raw)" }
                        if k == "throttle" {
                            throttleReturning = false
                            throttleSlider.doubleValue = Double(v) ?? 0
                            state[k] = "\(Int(round(throttleSlider.doubleValue)))"
                            refreshThrottleReadout()
                        } else if k == "gear" {
                            gearState = min(5, max(0, Int(v) ?? 0))
                            refreshGearUI()
                        } else if k == "cruise" {
                            setCruise(v == "1", push: false)
                        } else {
                            state[k] = v
                        }
                        if k == "brake" {
                            let on = (Int(v) ?? 0) > 0
                            leftBrakeOn = on
                            rightBrakeOn = false
                            brakePulsePending = false
                            refreshBrakeButtons()
                        } else if ["high_beam", "big_light", "pos_light", "hazard", "turn_left", "turn_right"].contains(k) {
                            refreshLampButtons()
                        }
                        applied.append("state:\(k)=\(state[k] ?? "")")
                    }
                    pushStateNow()
                }
                if obj["action"] == nil && obj["state"] == nil {
                    result["warning"] = "provide action or state"
                }
                result["applied"] = applied
                result["status"] = statusLabel?.stringValue ?? ""
                result["state"] = state
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.sync(execute: apply) }
            return DebugHTTPResponse.json(result)
        }
        return DebugHTTPResponse.json(["error": "not found", "path": path, "method": req.method], status: 404)
    }
}
