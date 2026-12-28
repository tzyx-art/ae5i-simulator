import AppKit
import Foundation
import Darwin

// 启动/关机、固件 BIN 解包覆盖层、模式与截图。
extension AppDelegate {
    // MARK: - 启动/关机/固件/模式

    func refreshLaunchControls() {
        let external = monitorAliveAtStart && !qemu.running
        let running = qemu.running || external
        startButton.isEnabled = !running && !overlayBuilding
        stopButton.isEnabled = qemu.running || external
        modePopup.isEnabled = !running
        chooseBinButton.isEnabled = !running && !overlayBuilding
        if external {
            titleLabel.stringValue = "正在查看外部运行的 QEMU（run_mac.sh）"
            modeLabel.stringValue = "模式：外部进程，由 run_mac.sh 决定"
        } else if running {
            modeLabel.stringValue = "模式：\(bootMode.title)"
        }
    }

    func resetForNewBoot() {
        streaming = false; shownEver = false; busy = false; previewActive = false
        previewLastIndex = -1; splashGrabbed = false; launcherDead = false
        deadBanner.isHidden = true
        loadingLabel.isHidden = false
        loadingLabel.stringValue = "正在启动 AE5i 虚拟机…\n约 2 秒，请稍候"
        imageView.image = nil
        sshReady = false
        qemuReady = false
        keyWriter.stop(); stateWriter.stop()
        lastQemuProbe = Date.distantPast
        lastConsoleCheck = Date.distantPast
        lastLogCheck = Date.distantPast
        lastSSHCheck = Date.distantPast
        try? FileManager.default.removeItem(atPath: "/tmp/sp/log/launcher-exit")
        if !qemu.running && !monitorAliveAtStart {
            statusLabel.stringValue = "选择固件与模式后点击「开机」。"
        }
    }

    func startClicked() {
        if monitorAliveAtStart && !qemu.running {
            statusLabel.stringValue = "检测到外部 QEMU，请在终端停止 run_mac.sh 后再用独立模式。"
            return
        }
        if overlayBuilding {
            statusLabel.stringValue = "固件 BIN 正在解包，请稍候…"
            return
        }
        let base = SimPaths.vmDir.appendingPathComponent("initramfs.cpio")
        let initrd = overlayInitrd ?? base
        do {
            try qemu.start(mode: bootMode, initramfs: initrd)
            resetForNewBoot()
            monitorAliveAtStart = false
            refreshLaunchControls()
            statusLabel.stringValue = "QEMU 已启动：\(bootMode.title)\(selectedBIN != nil ? " · 固件 \(selectedBIN!.lastPathComponent)" : "")"
            vlog("started qemu mode=\(bootMode.rawValue) initrd=\(initrd.path)")
        } catch {
            statusLabel.stringValue = "启动失败：\(error.localizedDescription)"
            showAlert("无法启动模拟器", error.localizedDescription)
        }
    }

    func stopClicked() {
        qemu.stop()
        keyWriter.stop(); stateWriter.stop()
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

    func chooseBINClicked() {
        let panel = NSOpenPanel()
        panel.title = "选择 AE5i GEMINI 固件 BIN"
        panel.allowedFileTypes = ["bin", "BIN", "zip"]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            prepareFirmwareBIN(url)
        }
    }

    func prepareFirmwareBIN(_ url: URL) {
        overlayBuilding = true
        selectedBIN = nil
        overlayInitrd = nil
        firmwareLabel.stringValue = "固件：正在检查 \(url.lastPathComponent)…"
        refreshLaunchControls()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let info = try FirmwareOverlayBuilder.inspect(url)
                DispatchQueue.main.async {
                    self.firmwareLabel.stringValue = "固件：\(url.lastPathComponent) · \(info.software)"
                    self.statusLabel.stringValue = "正在解包固件 \(info.software)（spsdk/spapp）…"
                }
                let work = SimPaths.appSupportDir.appendingPathComponent("FirmwareOverlay", isDirectory: true)
                let base = SimPaths.vmDir.appendingPathComponent("initramfs.cpio")
                let out = try FirmwareOverlayBuilder.buildOverlay(bin: url, baseInitramfs: base,
                                                                  toolsDir: SimPaths.unsquashfsDir,
                                                                  workDir: work) { msg in
                    DispatchQueue.main.async { self.statusLabel.stringValue = msg }
                }
                DispatchQueue.main.async {
                    self.selectedBIN = url
                    self.overlayInitrd = out
                    self.overlayBuilding = false
                    self.firmwareLabel.stringValue = "固件：\(url.lastPathComponent) · \(info.software)"
                    self.statusLabel.stringValue = "固件覆盖层就绪，选择模式后点击「开机」"
                    self.refreshLaunchControls()
                }
            } catch {
                DispatchQueue.main.async {
                    self.overlayBuilding = false
                    self.firmwareLabel.stringValue = "固件：内置模拟系统"
                    self.statusLabel.stringValue = "固件读取失败：\(error.localizedDescription)"
                    self.refreshLaunchControls()
                    self.showAlert("固件 BIN 不可用", error.localizedDescription)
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
