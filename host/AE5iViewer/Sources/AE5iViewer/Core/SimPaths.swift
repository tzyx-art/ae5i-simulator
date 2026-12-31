import Foundation

struct SimPaths {
    static let fm = FileManager.default
    static var exeDir: URL { URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent() }
    static var resourceDir: URL {
        if let r = Bundle.main.resourceURL, fm.fileExists(atPath: r.appendingPathComponent("vm/zImage").path) { return r }
        return exeDir
    }
    static func envPath(_ key: String) -> String? {
        guard let v = ProcessInfo.processInfo.environment[key], !v.isEmpty else { return nil }
        return v
    }
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }
    static var vmDir: URL {
        if let v = envPath("AE5I_SIM_VM_DIR") { return URL(fileURLWithPath: v) }
        let res = resourceDir
        let sub = res.appendingPathComponent("vm")
        if fm.fileExists(atPath: sub.appendingPathComponent("zImage").path) { return sub }
        return res
    }
    /// 纯模拟器运行时（init + libae5i_sim_core + 插件 + triggers），不包含任何固件应用层。
    static var runtimeDir: URL {
        if let v = envPath("AE5I_SIM_RUNTIME_DIR") { return URL(fileURLWithPath: v) }
        let res = resourceDir.appendingPathComponent("sim-runtime")
        if fm.fileExists(atPath: res.appendingPathComponent("init").path) { return res }
        return repoRoot.appendingPathComponent("build/guest/rootfs")
    }
    /// 模拟器平台文件（fakeprop / ipcshim / etc/ae5i-sim 插件默认配置），不包含固件应用层，也不含模拟器注入 SSH。
    static var platformDir: URL {
        if let v = envPath("AE5I_SIM_PLATFORM_DIR") { return URL(fileURLWithPath: v) }
        let res = resourceDir.appendingPathComponent("platform")
        if fm.fileExists(atPath: res.appendingPathComponent("etc/__properties__.bin").path) { return res }
        return repoRoot.appendingPathComponent("platform")
    }
    /// 插件触发器按钮清单（由 guest/plugins/*/manifest.json 构建时复制到 triggers/）。
    static var triggersDir: URL {
        let r = runtimeDir.appendingPathComponent("triggers")
        if fm.fileExists(atPath: r.path) { return r }
        return resourceDir.appendingPathComponent("sim-runtime/triggers")
    }
    static var appIconPath: String {
        let res = resourceDir.appendingPathComponent("AppIcon.icns").path
        return fm.fileExists(atPath: res) ? res : ""
    }
    static var frameworksDir: URL {
        if let v = envPath("AE5I_SIM_FRAMEWORKS_DIR") { return URL(fileURLWithPath: v) }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks")
        if fm.fileExists(atPath: bundled.appendingPathComponent("qemu-arm-softmmu.framework").path) { return bundled }
        return URL(fileURLWithPath: "/Applications/UTM.app/Contents/Frameworks")
    }
    static var qemuLauncher: String {
        if let v = envPath("AE5I_SIM_QEMU_LAUNCHER"), fm.isExecutableFile(atPath: v) { return v }
        let bundled = frameworksDir.appendingPathComponent("QEMULauncher").path
        if fm.isExecutableFile(atPath: bundled) { return bundled }
        let local = exeDir.appendingPathComponent("QEMULauncher").path
        if fm.isExecutableFile(atPath: local) { return local }
        return bundled
    }
    static var qemuBinaryInFramework: String {
        frameworksDir.appendingPathComponent("qemu-arm-softmmu.framework/Versions/A/qemu-arm-softmmu").path
    }
    static var qemuLibDir: String {
        if let v = envPath("AE5I_SIM_QEMU_LIB_DIR") { return v }
        let r = resourceDir.appendingPathComponent("qemu")
        if fm.fileExists(atPath: r.path) { return r.path }
        return "/Applications/UTM.app/Contents/Resources/qemu"
    }
    static var unsquashfsDir: URL {
        if let v = envPath("AE5I_SIM_TOOLS_DIR") { return URL(fileURLWithPath: v) }
        let r = resourceDir.appendingPathComponent("tools")
        if fm.fileExists(atPath: r.appendingPathComponent("unsquashfs").path) { return r }
        return URL(fileURLWithPath: "/opt/homebrew/bin")
    }
    static var appSupportDir: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let d = base.appendingPathComponent("AE5iSimulator", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    /// 完全仿真版内置官方原厂固件（空壳版返回 nil）。可通过 AE5I_FULL_SIM_STOCK_BIN 覆盖调试。
    static var bundledStockFirmware: URL? {
        if let v = envPath("AE5I_FULL_SIM_STOCK_BIN"), fm.fileExists(atPath: v) {
            return URL(fileURLWithPath: v)
        }
        if let res = Bundle.main.resourceURL {
            let p = res.appendingPathComponent("firmware/stock.bin")
            if fm.fileExists(atPath: p.path) { return p }
        }
        return nil
    }
    static var isFullSimMode: Bool { bundledStockFirmware != nil }
    static var fullSimDir: URL {
        let d: URL
        if let v = envPath("AE5I_FULL_SIM_DIR") {
            d = URL(fileURLWithPath: v, isDirectory: true)
        } else {
            d = appSupportDir.appendingPathComponent("FullSim", isDirectory: true)
        }
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var fullSimActiveBin: URL { fullSimDir.appendingPathComponent("active.bin") }
    static var fullSimUserdataDir: URL {
        let d = fullSimDir.appendingPathComponent("userdata", isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var fullSimStateFile: URL { fullSimDir.appendingPathComponent("flash_state.json") }
}
