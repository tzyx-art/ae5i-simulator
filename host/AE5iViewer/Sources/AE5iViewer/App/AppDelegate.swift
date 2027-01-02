import AppKit
import Foundation
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: KeyWindow!
    var imageView: NSImageView!
    var screenBackdrop: ScreenBackdropView!
    var vcuView: VcuDashboardView!
    var batteryView: BatteryDashboardView!
    var loadingLabel: NSTextField!
    var statusLabel: NSTextField!
    var connLabel: NSTextField!
    var consoleScrollView: ConsoleScrollView!
    var consoleTextView: ConsoleTextView!
    var lastConsoleText = ""
    var deadBanner: NSTextField!
    var titleLabel: NSTextField!
    var modeLabel: NSTextField!
    var tabControl: GlassTabBar!
    var trafficLights: TrafficLightsView?
    var sidebarScroll: NSScrollView!

    var startButton: ClosureButton!
    var stopButton: ClosureButton!
    var shotButton: ClosureButton!
    var chooseBinButton: ClosureButton!
    var firmwareLabel: NSTextField!

    var throttleLabel: NSTextField!
    var throttleValueLabel: NSTextField!
    var throttleSlider: GlassSlider!
    var throttleReadout: NSTextField!
    var leftBrakeButton: PadButton!
    var rightBrakeButton: PadButton!
    var gearStatusLabel: NSTextField!
    var gearHintLabel: NSTextField!
    var gearUpButton: PadButton!
    var gearDownButton: PadButton!
    var startVehicleButton: PadButton!
    var cruiseButton: PadButton!
    var lampButtons: [String: PadButton] = [:]
    var radarButtons: [String: PadButton] = [:]
    var faultButtons: [String: PadButton] = [:]
    var chargingButton: PadButton?

    var timer: Timer?
    var busy = false
    var vncLoggedFirstFrame = false
    var vncFrameSeq = 0
    var lastVNCFrameAt = Date.distantPast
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
    var launcherExitCount = 0
    var launcherCrashLoop = false
    var qemuReady = false
    var selectedBIN: URL?
    var overlayInitrd: URL?
    var overlayBuilding = false
    var fullSimStore: FullSimFlashStore?
    var otaFlashing = false
    var lanInfoLabel: NSTextField?
    var previewImages: [NSImage] = []
    var previewActive = false
    var previewStart = Date()
    var previewLastIndex = -1
    var previewLoading = false
    var lastQemuProbe = Date.distantPast
    var lastFrameReadAt = Date.distantPast

    // VNC 增量帧通道（性能关键路径）：QEMU 显示刷新 → RFB Raw 脏矩形 → 本地 BGRA 帧缓冲。
    var vnc = VNCFrameClient(socketPath: SOCK_VNC)
    var vncReady = false
    var vncHasFrame = false
    var latestVNCFrame: Data?
    var vncRenderQueued = false

    var qemu = QEMUController()
    // 本地调试 HTTP 服务 + Host 日志环形缓冲（AI 可通过 127.0.0.1:19353 拉取日志/状态/截图）
    let debugServer = DebugHTTPServer()
    let hostLogLock = NSLock()
    var hostLogLines: [String] = []

    // 串口控制通道（ttyAMA2 ↔ /tmp/ae5i-ser2.sock）：按键/车辆输入/触发器/遥测，不再注入 SSH。
    var control = SimControlClient()
    var controlReady = false
    var telemetry: [String: String] = [:]
    var triggerSeq: UInt32 = 0
    // 控制器/电池插件运行时参数（Host 为唯一编辑入口，连接/重连时整体下发到 guest 插件）。
    var controllerConfig: [String: Double] = VcuDashboardView.defaults
    var batteryConfig: [String: Double] = BatteryDashboardView.defaults
    var configSendWork: [String: DispatchWorkItem] = [:]
    var configSendGen: [String: Int] = [:]

    // 档位模型：原车右手档位 +/-，排序 A → 经济 → 街道 → 运动；倒车 R 为临时态。
    let gearOrder = [4, 1, 2, 3]
    let gearNames: [Int: String] = [4: "A 助力", 1: "经济 E", 2: "街道 D", 3: "运动 S", 5: "倒车 R", 0: "P 驻车"]
    var gearState = 0            // 真实车：上电默认 P 档，按「启动」解除 P
    var gearBeforeStart = 2      // 解除 P 后进入的默认档位（街道 D）
    var gearBeforeReverse: Int?
    var gearDownHeld = false
    var gearDownLongWork: DispatchWorkItem?
    var backKeyHeld = false
    var backLongWork: DispatchWorkItem?
    // 下 + SET 按住组合键（鼠标按住期间保持；松手/失焦松开；先按下再按住 SET，顺序不可反）
    var rescueComboHeld = false
    var rescueComboSetDownSent = false
    var rescueComboSetDownWork: DispatchWorkItem?
    var rescueComboReleaseWork: DispatchWorkItem?
    var rescueComboGen = 0
    var rescueComboButton: PadButton?
    // 原厂固件：下+SET 保持 10s 后，由底层（真机是 MCU）产生 OTA 键 KEY_OTA(0x1100232) → app_key_ota
    // → 启动 p2ptoolserver。Qt 层注入不到那个翻译，这里在满 10s 时补发一次 KEY_OTA 模拟。
    var rescueComboOtaSent = false
    var rescueComboOtaWork: DispatchWorkItem?
    var rescueComboP2pWork: DispatchWorkItem?
    var leftBrakeOn = false
    var rightBrakeOn = false

    var tpmsToggleButton: PadButton?
    var tpmsFrontPressureSlider: GlassSlider?
    var tpmsRearPressureSlider: GlassSlider?
    var tpmsFrontTempSlider: GlassSlider?
    var tpmsRearTempSlider: GlassSlider?
    var tpmsFrontReadout: NSTextField?
    var tpmsRearReadout: NSTextField?

    var keySeq: UInt32 = 1
    // Host 只产生真实物理输入（开关/霍尔油门/刹车/档位/灯光）；电池/温度/ABS/TPMS 等由独立插件模型产生。
    var state: [String: String] = [
        "throttle": "0", "brake": "0", "gear": "0", "drive_mode": "1",
        "auto_hold": "0", "big_light": "1", "pos_light": "1",
        "high_beam": "0", "turn_left": "0", "turn_right": "0", "hazard": "0",
        "ready": "2", "auto_lamp": "1", "cruise": "0",
        "tpms_on": "1", "tpms_front_kpa": "220", "tpms_rear_kpa": "230",
        "tpms_front_c": "32", "tpms_rear_c": "34",
    ]
    // 定速巡航：物理开关 → switches/controller 插件 → CFCP cruise_shock_level + CruiseControl 灯。
    var cruiseOn = false
    var cruiseGear = 0
    // 油门转把松手后自动回零（真实转把回位弹簧）；巡航由控制器插件保持目标车速。
    var throttleReturning = false
    var lastThrottleTick = Date()
    // 刹车点按最短脉冲，避免 <50ms 的 down/up 被 guest 50ms 轮询漏掉。
    var brakePulsePending = false
    var brakeDownAt = Date.distantPast
    var brakeOffWork: DispatchWorkItem?

    var statePushPending = false
    // 当前固件实时 TCP 监听端口（guest qinit 每 500ms 扫 /proc/net/tcp{,6} 后经 ttyAMA2 上报 PORTS ...）。
    // listenPortsKnown=false 表示本轮开机后还没收到第一次上报（状态栏显示“检测中”）。
    var listenPorts: [Int] = []
    var listenPortsKnown = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        resetHostLog()
        NSApp.setActivationPolicy(.regular)
        buildUI()
        if let tab = ProcessInfo.processInfo.environment["AE5I_START_TAB"] {
            let idx = (tab == "vcu" || tab == "controller") ? 1 : (tab == "battery" ? 2 : 0)
            tabControl.selectedIndex = idx
            tabChanged()
        }
        control.onConnected = { [weak self] in
            guard let self = self else { return }
            self.controlReady = true
            self.connLabel.stringValue = "控制通道：已连接（串口 · 按键 / 车辆输入 / 遥测）"
            self.connLabel.textColor = GlassColor.green
            self.pushAllConfig()
            self.pushStateNow()
            self.vlog("sim control connected (serial ttyAMA2)")
        }
        control.onDisconnected = { [weak self] in
            guard let self = self else { return }
            self.controlReady = false
            self.connLabel.stringValue = "控制通道：已断开，等待重连…"
            self.connLabel.textColor = GlassColor.amber
            self.listenPorts = []
            self.listenPortsKnown = false
            self.refreshLaunchControls()
            self.vlog("sim control disconnected")
        }
        control.onPorts = { [weak self] ports in
            guard let self = self else { return }
            if !self.listenPortsKnown || self.listenPorts != ports {
                self.listenPortsKnown = true
                self.listenPorts = ports
                let desc = ports.isEmpty ? "none" : ports.map(String.init).joined(separator: " ")
                self.vlog("listen ports: \(desc)")
                self.refreshLaunchControls()
            }
        }
        control.onTelemetry = { [weak self] dict in
            guard let self = self else { return }
            self.telemetry = dict
            self.vcuView.update(dict)
            self.batteryView?.update(dict)
        }
        control.onOtaFlash = { [weak self] fname in
            self?.handleOtaFlashTriggered(filename: fname)
        }
        loadPreviewImages()
        monitorAliveAtStart = Monitor.probe()
        initialLog = readBootLog()
        if monitorAliveAtStart && initialLog.contains("first_frame") { streaming = true }
        vnc.onConnected = { [weak self] in
            guard let self = self else { return }
            self.vncReady = true
            self.vlog("vnc frame stream connected (RFB raw updates)")
        }
        vnc.onDisconnected = { [weak self] in
            guard let self = self else { return }
            self.vncReady = false
            self.vncHasFrame = false
            self.latestVNCFrame = nil
        }
        vnc.onFrame = { [weak self] data in
            self?.receiveVNCFrame(data)
        }
        refreshLaunchControls()
        timer = Timer.scheduledTimer(withTimeInterval: 0.033, repeats: true) { [weak self] _ in self?.tick() }
        tick()
        let store = FullSimFlashStore(rootDir: SimPaths.fullSimDir)
        try? FileManager.default.createDirectory(at: store.rootDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: store.userdataDir, withIntermediateDirectories: true)
        fullSimStore = store
        if let binPath = ProcessInfo.processInfo.environment["AE5I_FIRMWARE_BIN"], !binPath.isEmpty {
            vlog("auto prepare firmware \(binPath)")
            prepareFirmwareBIN(URL(fileURLWithPath: binPath))
        } else if FileManager.default.fileExists(atPath: store.activeBinURL.path),
                  (try? FirmwareOverlayBuilder.inspect(store.activeBinURL)) != nil {
            do {
                let fs = try store.loadExisting()
                vlog("resumed persisted firmware version=\(fs.software) flashCount=\(fs.flashCount) dir=\(store.rootDir.path)")
                refreshFullSimLabels()
                prepareFirmwareBIN(store.activeBinURL, autostart: ProcessInfo.processInfo.environment["AE5I_AUTOSTART"] == "1")
            } catch {
                vlog("failed to load flash state for active.bin: \(error.localizedDescription)")
            }
        } else if ProcessInfo.processInfo.environment["AE5I_AUTOSTART"] == "1" {
            vlog("autostart skipped: AE5I_FIRMWARE_BIN not set")
        }
        if ProcessInfo.processInfo.environment["AE5I_SELFTEST"] == "1" {
            runSelfTest()
        }
        if ProcessInfo.processInfo.environment["AE5I_UITEST"] == "1" {
            runUITest()
        }
        startDebugServer()
    }

    func applicationWillTerminate(_ notification: Notification) {
        debugServer.stop()
        control.stop()
        vnc.stop()
        qemu.stop()
    }

    func vlog(_ s: String) {
        let line = "[viewer] \(String(format: "%.3f", Date().timeIntervalSince1970)) \(s)"
        print(line)
        fflush(stdout)
        appendHostLog(line)
    }
}
