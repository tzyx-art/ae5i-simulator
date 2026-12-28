import AppKit
import Foundation
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: KeyWindow!
    var imageView: NSImageView!
    var loadingLabel: NSTextField!
    var statusLabel: NSTextField!
    var connLabel: NSTextField!
    var consoleLabel: NSTextField!
    var deadBanner: NSTextField!
    var titleLabel: NSTextField!
    var modeLabel: NSTextField!

    var startButton: PadButton!
    var stopButton: PadButton!
    var shotButton: PadButton!
    var chooseBinButton: PadButton!
    var firmwareLabel: NSTextField!
    var modePopup: NSPopUpButton!

    var throttleLabel: NSTextField!
    var throttleSlider: NSSlider!
    var throttleReadout: NSTextField!
    var brakeButton: PadButton!
    var gearStatusLabel: NSTextField!
    var gearHintLabel: NSTextField!
    var gearUpButton: PadButton!
    var gearDownButton: PadButton!
    var batteryLabel: NSTextField!
    var batterySlider: NSSlider!
    var rangeLabel: NSTextField!
    var rangeSlider: NSSlider!
    var lampButtons: [String: PadButton] = [:]
    var customKeyField: NSTextField!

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
    var lastSSHCheck = Date.distantPast
    var sshReady = false
    var launcherDead = false
    var qemuReady = false
    var bootMode: BootMode = .compatible
    var selectedBIN: URL?
    var overlayInitrd: URL?
    var overlayBuilding = false
    var previewImages: [NSImage] = []
    var previewActive = false
    var previewStart = Date()
    var previewLastIndex = -1
    var previewLoading = false
    var lastQemuProbe = Date.distantPast

    var qemu = QEMUController()

    // 档位模型：原车右手档位 +/-，排序 A → 经济 → 街道 → 运动；倒车 R 为临时态。
    let gearOrder = [4, 1, 2, 3]
    let gearNames: [Int: String] = [4: "A 助力", 1: "经济 E", 2: "街道 D", 3: "运动 S", 5: "倒车 R", 0: "P 驻车"]
    var gearState = 2
    var gearBeforeReverse: Int?
    var gearDownHeld = false
    var gearDownLongWork: DispatchWorkItem?

    // 按键与车辆状态通道（guest 上由 libae5_keyinject / libcfcp_driver_sim 读取）
    lazy var keyWriter = PersistentSSHWriter(
        name: "key",
        remoteCommand: #"while IFS= read -r line; do printf '%s\n' "$line" > /tmp/sp/ae5.key; done"#)
    lazy var stateWriter = PersistentSSHWriter(
        name: "state",
        remoteCommand: #"while IFS= read -r line; do printf '%s\n' "$line" > /tmp/sp/cfcp_state; done"#)
    var keySeq: UInt32 = 1
    var state: [String: String] = [
        "throttle": "0", "brake": "0",
        "battery": "76", "bms": "76", "range": "128", "gear": "2", "drive_mode": "1",
        "voltage": "720", "current": "50", "motor_temp": "41", "battery_temp": "32",
        "odo": "2609000", "trip": "100", "trip_h": "0", "trip_min": "25",
        "auto_hold": "0", "big_light": "1", "pos_light": "1",
        "high_beam": "0", "turn_left": "0", "turn_right": "0", "hazard": "0",
        "ready": "2", "tcs": "1", "auto_lamp": "1",
    ]
    var statePushPending = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        buildUI()
        loadPreviewImages()
        monitorAliveAtStart = Monitor.probe()
        initialLog = readBootLog()
        if monitorAliveAtStart && initialLog.contains("first_frame") { streaming = true }
        if let saved = UserDefaults.standard.object(forKey: "bootMode") as? Int, let m = BootMode(rawValue: saved) {
            bootMode = m
        }
        if let idx = BootMode.allCases.firstIndex(of: bootMode) {
            modePopup.selectItem(at: idx)
        }
        refreshLaunchControls()
        timer = Timer.scheduledTimer(withTimeInterval: 0.033, repeats: true) { [weak self] _ in self?.tick() }
        tick()
        if ProcessInfo.processInfo.environment["AE5I_AUTOSTART"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self = self, !self.qemu.running else { return }
                self.vlog("autostart mode=\(self.bootMode.rawValue)")
                self.startClicked()
            }
        }
        if ProcessInfo.processInfo.environment["AE5I_SELFTEST"] == "1" {
            runSelfTest()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        keyWriter.stop(); stateWriter.stop()
        qemu.stop()
    }

    func vlog(_ s: String) {
        print("[viewer] \(String(format: "%.3f", Date().timeIntervalSince1970)) \(s)")
        fflush(stdout)
    }

}
