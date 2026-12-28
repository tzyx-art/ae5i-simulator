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

