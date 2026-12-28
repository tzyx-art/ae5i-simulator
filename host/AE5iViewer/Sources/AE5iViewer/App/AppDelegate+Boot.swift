import AppKit
import Foundation
import Darwin

// 启动/关机、固件选择与 GEMINI 格式校验、initramfs 合成、模式切换与截图。
extension AppDelegate {
    var firmwareReady: Bool { selectedBIN != nil && overlayInitrd != nil }

    func refreshLaunchControls() {
        let external = monitorAliveAtStart && !qemu.running
        let running = qemu.running || external
        stopButton?.isEnabled = qemu.running || external
        modePopup?.isEnabled = !running
        chooseBinButton?.isEnabled = !running && !overlayBuilding
        startButton?.isEnabled = !running && !overlayBuilding && firmwareReady
        startButton?.toolTip = startButton?.isEnabled == true ? "启动所选固件的 QEMU 模拟器" : "请先选择有效的 GEMINI 固件，并在关机状态点击"
        if !firmwareReady && !overlayBuilding && firmwareLabel != nil {
            firmwareLabel.stringValue = "固件：未选择"
        }
        if external {
            titleLabel?.stringValue = "外部 QEMU 查看模式"
            modeLabel?.stringValue = "模式：外部进程"
        } else if running {
            modeLabel?.stringValue = "模式：\(bootMode.title)"
        } else if !overlayBuilding {
            modeLabel?.stringValue = "模式：\(bootMode.title)"
        }
    }

    func resetForNewBoot() {
        streaming = false; shownEver = false; busy = false; previewActive = false
        previewLastIndex = -1; splashGrabbed = false; launcherDead = false
        deadBanner?.isHidden = true
        loadingLabel?.isHidden = false
        loadingLabel?.stringValue = "正在启动所选固件…\n正在等待固件用户态与首帧画面"
        imageView?.image = nil
        controlReady = false
        telemetry.removeAll()
        vcuView?.reset()
        qemuReady = false
        control.stop()
        lastQemuProbe = Date.distantPast
        lastConsoleCheck = Date.distantPast
        lastLogCheck = Date.distantPast
        try? FileManager.default.removeItem(atPath: "/tmp/sp/log/launcher-exit")
        if !qemu.running && !monitorAliveAtStart {
            statusLabel?.stringValue = "固件已就绪，点击「开机」。"
        }
    }

    func startClicked() {
        if monitorAliveAtStart && !qemu.running {
            statusLabel.stringValue = "检测到外部 QEMU，请在终端停止 run_mac.sh 后再用独立模式。"
            return
        }
        if overlayBuilding {
            statusLabel.stringValue = "固件正在解包合成，请稍候…"
            return
        }
        guard firmwareReady, let initrd = overlayInitrd, let bin = selectedBIN else {
            statusLabel.stringValue = "请先点击「选择固件…」载入有效的 GEMINI 固件，再点击「开机」。"
            refreshLaunchControls()
            return
        }
        do {
            try qemu.start(mode: bootMode, initramfs: initrd)
            resetForNewBoot()
            control.start()
            monitorAliveAtStart = false
            refreshLaunchControls()
            statusLabel.stringValue = "QEMU 已启动：\(bootMode.title) · 固件 \(bin.lastPathComponent)"
            vlog("started qemu mode=\(bootMode.rawValue) firmware=\(bin.lastPathComponent) initrd=\(initrd.path)")
        } catch {
            statusLabel.stringValue = "启动失败：\(error.localizedDescription)"
            if ProcessInfo.processInfo.environment["AE5I_AUTOSTART"] != "1" {
                showAlert("无法启动模拟器", error.localizedDescription)
            }
        }
    }

    func stopClicked() {
        control.stop()
        controlReady = false
        telemetry.removeAll()
        vcuView?.reset()
        qemu.stop()
        Monitor.disconnect()
        streaming = false; busy = false
        loadingLabel.isHidden = false
        loadingLabel.stringValue = "已关机\n点击「开机」可重新启动"
        deadBanner.isHidden = true
        imageView.image = nil
        shownEver = false
        refreshLaunchControls()
        statusLabel.stringValue = "已停止虚拟机"
    }

    @objc func chooseFirmwareClicked() {
        let panel = NSOpenPanel()
        panel.title = "选择 AE5i GEMINI 固件（BIN）"
        panel.message = "仅支持带 GEMINI 头的完整固件包；选择后会立即校验文件格式与分区边界。"
        panel.allowedFileTypes = ["bin", "BIN"]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            // 选择弹窗返回后立刻校验；错误直接弹窗说明原因，不进入合成流程。
            do {
                _ = try FirmwareOverlayBuilder.inspect(url)
                prepareFirmwareBIN(url)
            } catch {
                firmwareLabel.stringValue = "固件格式校验失败：\(url.lastPathComponent)"
                statusLabel.stringValue = "固件格式校验失败：\(error.localizedDescription)"
                vlog("firmware validation failed file=\(url.path) error=\(error.localizedDescription)")
                showAlert("固件格式校验失败", error.localizedDescription)
            }
        }
    }

    func prepareFirmwareBIN(_ url: URL) {
        overlayBuilding = true
        selectedBIN = nil
        overlayInitrd = nil
        firmwareLabel.stringValue = "固件：正在读取 \(url.lastPathComponent)…"
        refreshLaunchControls()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let info = try FirmwareOverlayBuilder.inspect(url)
                DispatchQueue.main.async {
                    self.firmwareLabel.stringValue = "固件：\(url.lastPathComponent) · \(info.software)"
                    self.statusLabel.stringValue = "正在由固件解包合成 initramfs（rootfs / spsdk / spapp）…"
                }
                let work = SimPaths.appSupportDir.appendingPathComponent("FirmwareOverlay", isDirectory: true)
                let out = try FirmwareOverlayBuilder.buildOverlay(
                    bin: url,
                    runtimeDir: SimPaths.runtimeDir,
                    platformDir: SimPaths.platformDir,
                    toolsDir: SimPaths.unsquashfsDir,
                    workDir: work
                ) { msg in
                    DispatchQueue.main.async { self.statusLabel.stringValue = msg }
                }
                DispatchQueue.main.async {
                    self.selectedBIN = url
                    self.overlayInitrd = out
                    self.overlayBuilding = false
                    self.firmwareLabel.stringValue = "固件：\(url.lastPathComponent) · \(info.software)"
                    self.statusLabel.stringValue = "固件已通过校验并准备就绪，点击「开机」运行所选固件"
                    self.refreshLaunchControls()
                    self.vlog("firmware prepared bin=\(url.path) version=\(info.software) initrd=\(out.path)")
                    if ProcessInfo.processInfo.environment["AE5I_AUTOSTART"] == "1" {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                            guard let self = self, !self.qemu.running else { return }
                            self.vlog("autostart mode=\(self.bootMode.rawValue)")
                            self.startClicked()
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.overlayBuilding = false
                    self.selectedBIN = nil
                    self.overlayInitrd = nil
                    self.firmwareLabel.stringValue = "固件：未选择"
                    self.statusLabel.stringValue = "固件读取失败：\(error.localizedDescription)"
                    self.refreshLaunchControls()
                    self.vlog("firmware prepare failed: \(error.localizedDescription)")
                    if ProcessInfo.processInfo.environment["AE5I_AUTOSTART"] != "1" {
                        self.showAlert("固件不可用", error.localizedDescription)
                    }
                }
            }
        }
    }

    @objc func modeChanged() {
        let idx = modePopup.indexOfSelectedItem
        let modes = BootMode.allCases
        if idx >= 0 && idx < modes.count {
            bootMode = modes[idx]
            UserDefaults.standard.set(bootMode.rawValue, forKey: "bootMode")
            if qemu.running {
                statusLabel.stringValue = "模式已选：\(bootMode.title)（关机后重新开机生效）"
            } else {
                statusLabel.stringValue = "模式：\(bootMode.title)"
            }
        }
    }

    func saveScreenshotClicked() {
        guard Monitor.probe() else {
            statusLabel.stringValue = "当前没有运行中的画面可截取"
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let res = readFrame() else {
                DispatchQueue.main.async { self?.statusLabel.stringValue = "截屏失败：未取得画面" }
                return
            }
            let cg = makeCGImage(from: res.pixels)
            let rep = cg.map { NSBitmapImageRep(cgImage: $0) }
            let png = rep?.representation(using: .png, properties: [:])
            let df = DateFormatter(); df.dateFormat = "yyyyMMdd-HHmmss"
            let path = NSHomeDirectory() + "/Desktop/AE5i-shot-\(df.string(from: Date())).png"
            let ok = png.map { (try? $0.write(to: URL(fileURLWithPath: path))) != nil } ?? false
            DispatchQueue.main.async {
                self?.statusLabel.stringValue = ok ? "截屏已保存到桌面：\(URL(fileURLWithPath: path).lastPathComponent)" : "截屏写入失败"
            }
        }
    }

    func showAlert(_ title: String, _ body: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body
        a.alertStyle = .warning
        a.runModal()
    }
}
