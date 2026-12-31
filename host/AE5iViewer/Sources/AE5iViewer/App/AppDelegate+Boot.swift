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
        chooseBinButton?.isEnabled = !running && !overlayBuilding && !otaFlashing
        factoryResetButton?.isEnabled = !overlayBuilding && !otaFlashing && SimPaths.isFullSimMode
        startButton?.isEnabled = !running && !overlayBuilding && !otaFlashing && firmwareReady
        startButton?.toolTip = startButton?.isEnabled == true ? "启动所选固件的 QEMU 模拟器" : "请先选择有效的 GEMINI 固件，并在关机状态点击"
        if !firmwareReady && !overlayBuilding && firmwareLabel != nil && !SimPaths.isFullSimMode {
            firmwareLabel.stringValue = "固件：未选择"
        }
        if external {
            titleLabel?.stringValue = "外部 QEMU 查看模式"
            modeLabel?.stringValue = "模式：外部进程"
        } else if running {
            modeLabel?.stringValue = SimPaths.isFullSimMode ? "平台：AE5i · 完全仿真 · 10950 可刷写" : "平台：AE5i · 固件直跑 · 实时"
        } else {
            modeLabel?.stringValue = "平台：AE5i · Cortex-A9 单核"
        }
        refreshFullSimLabels()
    }

    func refreshFullSimLabels() {
        if SimPaths.isFullSimMode, let st = fullSimStore?.state {
            let tag = st.source == "stock" ? "出厂原厂" : "已刷入 #\(st.flashCount)"
            firmwareLabel?.stringValue = "\(tag) · \(st.software)"
        }
        if let label = lanInfoLabel {
            let ip = FullSimFlashStore.localLANIPv4()
            let off = Int(ProcessInfo.processInfo.environment["AE5I_FWD_OFFSET"] ?? "") ?? 0
            label.stringValue = "手机直连：\(ip):\(10950 + off) (OTA) · \(10086 + off) (P2P) · \(18080 + off)"
        }
    }

    func resetForNewBoot() {
        streaming = false; shownEver = false; busy = false; previewActive = false
        previewLastIndex = -1; splashGrabbed = false; launcherDead = false
        deadBanner?.isHidden = true
        loadingLabel?.isHidden = (tabControl?.selectedIndex ?? 0) != 0
        loadingLabel?.stringValue = "正在启动所选固件…\n正在等待固件用户态与首帧画面"
        imageView?.image = nil
        controlReady = false
        vnc.stop()
        vncReady = false
        vncHasFrame = false
        vncLoggedFirstFrame = false
        latestVNCFrame = nil
        vncRenderQueued = false
        cruiseOn = false
        cruiseButton?.setOn(false)
        state["cruise"] = "0"
        throttleReturning = false
        brakePulsePending = false
        brakeOffWork?.cancel()
        brakeOffWork = nil
        telemetry.removeAll()
        vcuView?.reset()
        batteryView?.reset()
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
            try qemu.start(
                initramfs: initrd,
                userdataDir: fullSimStore?.userdataDir ?? SimPaths.fullSimUserdataDir,
                defaultBindAll: true
            )
            resetForNewBoot()
            vnc.start()
            control.start()
            monitorAliveAtStart = false
            refreshLaunchControls()
            statusLabel.stringValue = SimPaths.isFullSimMode
                ? "完全仿真已启动：支持 10950 / 10086 真刷机与回滚"
                : "QEMU 已启动：AE5i 固件直跑 · \(bin.lastPathComponent)"
            vlog("started qemu firmware=\(bin.lastPathComponent) initrd=\(initrd.path) fullSim=true")
        } catch {
            statusLabel.stringValue = "启动失败：\(error.localizedDescription)"
            if ProcessInfo.processInfo.environment["AE5I_AUTOSTART"] != "1" {
                showAlert("无法启动模拟器", error.localizedDescription)
            }
        }
    }

    func stopClicked() {
        control.stop()
        vnc.stop()
        vncReady = false
        vncHasFrame = false
        latestVNCFrame = nil
        vncRenderQueued = false
        cruiseOn = false
        cruiseButton?.setOn(false)
        state["cruise"] = "0"
        throttleReturning = false
        brakePulsePending = false
        brakeOffWork?.cancel()
        brakeOffWork = nil
        controlReady = false
        telemetry.removeAll()
        vcuView?.reset()
        batteryView?.reset()
        qemu.stop()
        Monitor.disconnect()
        streaming = false; busy = false
        loadingLabel.isHidden = tabControl.selectedIndex != 0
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

    func prepareFirmwareBIN(_ url: URL, autostart: Bool? = nil) {
        overlayBuilding = true
        selectedBIN = nil
        overlayInitrd = nil
        firmwareLabel.stringValue = "固件：正在读取 \(url.lastPathComponent)…"
        refreshLaunchControls()
        let shouldAutostart = autostart ?? (ProcessInfo.processInfo.environment["AE5I_AUTOSTART"] == "1")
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
                    self.otaFlashing = false
                    self.firmwareLabel.stringValue = "固件：\(url.lastPathComponent) · \(info.software)"
                    self.statusLabel.stringValue = "固件已通过校验并准备就绪，点击「开机」运行所选固件"
                    self.refreshLaunchControls()
                    self.vlog("firmware prepared bin=\(url.path) version=\(info.software) initrd=\(out.path)")
                    if shouldAutostart {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                            guard let self = self, !self.qemu.running else { return }
                            self.vlog("autostart")
                            self.startClicked()
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.overlayBuilding = false
                    self.otaFlashing = false
                    self.selectedBIN = nil
                    self.overlayInitrd = nil
                    self.firmwareLabel.stringValue = "固件：未选择"
                    self.statusLabel.stringValue = "固件读取失败：\(error.localizedDescription)"
                    self.refreshLaunchControls()
                    self.vlog("firmware prepare failed: \(error.localizedDescription)")
                    if !shouldAutostart {
                        self.showAlert("固件不可用", error.localizedDescription)
                    }
                }
            }
        }
    }

    // MARK: - 完全仿真模式：虚拟 Bootloader 切包重启与恢复出厂

    func handleOtaFlashTriggered(filename: String) {
        guard let store = fullSimStore else {
            vlog("OTA_FLASH ignored: fullSimStore not initialized (\(filename))")
            return
        }
        guard !otaFlashing else {
            vlog("OTA_FLASH ignored: flash already in progress")
            return
        }
        otaFlashing = true
        let packURL = store.userdataDir.appendingPathComponent(filename)
        vlog("virtual bootloader: OTA_FLASH triggered file=\(packURL.path)")
        statusLabel?.stringValue = "虚拟 Bootloader：正在校验并刷写 \(filename)…"
        refreshLaunchControls()
        stopClicked()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let nextState = try store.applyOtaImage(packURL: packURL)
                self.vlog("virtual bootloader: committed active.bin version=\(nextState.software) flashCount=\(nextState.flashCount) sha256=\(nextState.sha256)")
                DispatchQueue.main.async {
                    self.statusLabel?.stringValue = "刷写成功（#\(nextState.flashCount) · \(nextState.software)），正在重启进入新固件…"
                    self.refreshFullSimLabels()
                    self.prepareFirmwareBIN(store.activeBinURL, autostart: true)
                }
            } catch {
                self.vlog("virtual bootloader: rejected \(filename): \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.otaFlashing = false
                    self.statusLabel?.stringValue = "虚拟 Bootloader 拒绝升级包：\(error.localizedDescription)（保留旧固件并重启）"
                    self.refreshLaunchControls()
                    self.startClicked()
                }
            }
        }
    }

    @objc func factoryResetClicked(clearUserdata: Bool = true) {
        guard SimPaths.isFullSimMode, let stockBin = SimPaths.bundledStockFirmware, let store = fullSimStore else { return }
        guard !otaFlashing else { return }
        otaFlashing = true
        vlog("factory reset requested (clearUserdata=\(clearUserdata))")
        statusLabel?.stringValue = "正在恢复出厂官方固件 SW.1.01.15…"
        refreshLaunchControls()
        stopClicked()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let st = try store.factoryReset(stockBin: stockBin, clearUserdata: clearUserdata)
                self.vlog("factory reset done version=\(st.software) sha256=\(st.sha256)")
                DispatchQueue.main.async {
                    self.refreshFullSimLabels()
                    self.prepareFirmwareBIN(store.activeBinURL, autostart: true)
                }
            } catch {
                self.vlog("factory reset failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.otaFlashing = false
                    self.statusLabel?.stringValue = "恢复出厂失败：\(error.localizedDescription)"
                    self.refreshLaunchControls()
                }
            }
        }
    }

    func saveScreenshotClicked() {
        if let vncData = latestVNCFrame, vncHasFrame {
            let cg = makeBGRAImage(from: vncData)
            let rep = cg.map { NSBitmapImageRep(cgImage: $0) }
            let png = rep?.representation(using: .png, properties: [:])
            let df = DateFormatter(); df.dateFormat = "yyyyMMdd-HHmmss"
            let path = NSHomeDirectory() + "/Desktop/AE5i-shot-\(df.string(from: Date())).png"
            let ok = png.map { (try? $0.write(to: URL(fileURLWithPath: path))) != nil } ?? false
            statusLabel.stringValue = ok ? "截屏已保存到桌面：\(URL(fileURLWithPath: path).lastPathComponent)" : "截屏写入失败"
            return
        }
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
