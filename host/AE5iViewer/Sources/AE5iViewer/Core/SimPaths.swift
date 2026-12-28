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
    static var vmDir: URL {
        if let v = envPath("AE5I_SIM_VM_DIR") { return URL(fileURLWithPath: v) }
        let res = resourceDir
        let sub = res.appendingPathComponent("vm")
        if fm.fileExists(atPath: sub.appendingPathComponent("zImage").path) { return sub }
        return res
    }
    /// 纯模拟器运行时（init + libae5i_sim_core + 插件），不包含任何固件应用层。
    static var runtimeDir: URL {
        if let v = envPath("AE5I_SIM_RUNTIME_DIR") { return URL(fileURLWithPath: v) }
        let res = resourceDir.appendingPathComponent("sim-runtime")
        if fm.fileExists(atPath: res.appendingPathComponent("init").path) { return res }
        // 开发环境回退到仓库 build/guest/rootfs
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return repo.appendingPathComponent("build/guest/rootfs")
    }
    /// 模拟器平台文件（dropbear / fakeprop / ipcshim / authorized_keys），同样不包含固件应用层。
    static var platformDir: URL {
        if let v = envPath("AE5I_SIM_PLATFORM_DIR") { return URL(fileURLWithPath: v) }
        let res = resourceDir.appendingPathComponent("platform")
        if fm.fileExists(atPath: res.appendingPathComponent("bin/dropbear").path) { return res }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return repo.appendingPathComponent("platform")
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
    static var sshKeyPath: String {
        let saved = appSupportDir.appendingPathComponent("sim_ed25519")
        if fm.fileExists(atPath: saved.path) { return saved.path }
        let bundled = resourceDir.appendingPathComponent("sim_ed25519")
        if fm.fileExists(atPath: bundled.path) {
            try? fm.copyItem(at: bundled, to: saved)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: saved.path)
            if fm.fileExists(atPath: saved.path) { return saved.path }
        }
        return NSHomeDirectory() + "/.ssh/ae5i_qemu_ed25519"
    }
}

