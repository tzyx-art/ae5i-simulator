import AppKit
import Foundation
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: KeyWindow!
    var imageView: NSImageView!
    var vcuView: VcuDashboardView!
    var loadingLabel: NSTextField!
    var statusLabel: NSTextField!
    var connLabel: NSTextField!
    var consoleLabel: NSTextField!
    var deadBanner: NSTextField!
    var titleLabel: NSTextField!
    var modeLabel: NSTextField!
    var tabControl: NSSegmentedControl!
    var sidebarScroll: NSScrollView!

    var startButton: ClosureButton!
    var stopButton: ClosureButton!
    var shotButton: ClosureButton!
    var chooseBinButton: ClosureButton!
    var firmwareLabel: NSTextField!
    var modePopup: NSPopUpButton!

    var throttleLabel: NSTextField!
    var throttleSlider: NSSlider!
    var throttleReadout: NSTextField!
    var leftBrakeButton: PadButton!
    var rightBrakeButton: PadButton!
    var gearStatusLabel: NSTextField!
    var gearHintLabel: NSTextField!
    var gearUpButton: PadButton!
    var gearDownButton: PadButton!
    var lampButtons: [String: PadButton] = [:]

    var timer: Timer?
    var busy = false
    let startTime = Date()
    var shownEver = false
    var lastKick = Date.distantPast
    var pendingF4: Date?
    var streaming = false
    var splashGrabbed = false
    var monitorAliveAtStart = false
    var initialLog = ""
    var lastLogCheck = Date.distantPast
    var lastConsoleCheck = Date.distantPast
    var launcherDead = false
    var qemuReady = false
    var bootMode: BootMode = .realFirmware
    var selectedBIN: URL?
    var overlayInitrd: URL?
    var overlayBuilding = false
    var previewImages: [NSImage] = []
    var previewActive = false
    var previewStart = Date()
    var previewLastIndex = -1
    var previewLoading = false
    var lastQemuProbe = Date.distantPast
    var lastFrameReadAt = Date.distantPast

    var qemu = QEMUController()

    // 串口控制通道（ttyAMA2 ↔ /tmp/ae5i-ser2.sock）：按键/车辆输入/触发器/遥测，不再注入 SSH。
    var control = SimControlClient()
    var controlReady = false
    var telemetry: [String: String] = [:]
    var triggerSeq: UInt32 = 0

    // 档位模型：原车右手档位 +/-，排序 A → 经济 → 街道 → 运动；倒车 R 为临时态。
    let gearOrder = [4, 1, 2, 3]
    let gearNames: [Int: String] = [4: "A 助力", 1: "经济 E", 2: "街道 D", 3: "运动 S", 5: "倒车 R", 0: "P 驻车"]
    var gearState = 0            // 真实车：上电默认 P 档，按「启动」解除 P
    var gearBeforeStart = 2      // 解除 P 后进入的默认档位（街道 D）
    var gearBeforeReverse: Int?
    var gearDownHeld = false
    var gearDownLongWork: DispatchWorkItem?
    var leftBrakeOn = false
    var rightBrakeOn = false

    var keySeq: UInt32 = 1
    // Host 只产生真实物理输入（开关/霍尔油门/刹车/档位/灯光）；电池/温度/ABS/TPMS 等由独立插件模型产生。
    var state: [String: String] = [
        "throttle": "0", "brake": "0", "gear": "0", "drive_mode": "1",
        "auto_hold": "0", "big_light": "1", "pos_light": "1",
        "high_beam": "0", "turn_left": "0", "turn_right": "0", "hazard": "0",
        "ready": "2", "auto_lamp": "1",
    ]
    var statePushPending = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        NSApp.setActivationPolicy(.regular)
        buildUI()
        if ProcessInfo.processInfo.environment["AE5I_START_TAB"] == "vcu" {
            tabControl.selectedSegment = 1
            tabChanged()
        }
        control.onConnected = { [weak self] in
            guard let self = self else { return }
            self.controlReady = true
            self.connLabel.stringValue = "控制通道：已连接（串口 · 按键 / 车辆输入 / 遥测）"
            self.connLabel.textColor = rgb(74, 222, 128)
            self.pushStateNow()
            self.vlog("sim control connected (serial ttyAMA2)")
        }
        control.onDisconnected = { [weak self] in
            guard let self = self else { return }
            self.controlReady = false
            self.connLabel.stringValue = "控制通道：已断开，等待重连…"
            self.connLabel.textColor = rgb(245, 184, 88)
            self.vlog("sim control disconnected")
        }
        control.onTelemetry = { [weak self] dict in
            guard let self = self else { return }
            self.telemetry = dict
            self.vcuView.update(dict)
        }
        loadPreviewImages()
        monitorAliveAtStart = Monitor.probe()
        initialLog = readBootLog()
        if monitorAliveAtStart && initialLog.contains("first_frame") { streaming = true }
        if let saved = UserDefaults.standard.object(forKey: "bootMode") as? Int, let m = BootMode(rawValue: saved) {
            bootMode = m
        }
        if let raw = ProcessInfo.processInfo.environment["AE5I_BOOT_MODE"], let v = Int(raw), let m = BootMode(rawValue: v) {
            bootMode = m
        }
        if let idx = BootMode.allCases.firstIndex(of: bootMode) {
            modePopup.selectItem(at: idx)
        }
        refreshLaunchControls()
        timer = Timer.scheduledTimer(withTimeInterval: 0.033, repeats: true) { [weak self] _ in self?.tick() }
        tick()
        if let binPath = ProcessInfo.processInfo.environment["AE5I_FIRMWARE_BIN"], !binPath.isEmpty {
            vlog("auto prepare firmware \(binPath)")
            prepareFirmwareBIN(URL(fileURLWithPath: binPath))
        } else if ProcessInfo.processInfo.environment["AE5I_AUTOSTART"] == "1" {
            vlog("autostart skipped: AE5I_FIRMWARE_BIN not set")
        }
        if ProcessInfo.processInfo.environment["AE5I_SELFTEST"] == "1" {
            runSelfTest()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        control.stop()
        qemu.stop()
    }

    func vlog(_ s: String) {
        print("[viewer] \(String(format: "%.3f", Date().timeIntervalSince1970)) \(s)")
        fflush(stdout)
    }
}
