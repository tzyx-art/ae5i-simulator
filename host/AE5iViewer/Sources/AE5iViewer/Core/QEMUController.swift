import AppKit
import Foundation
import Darwin

final class QEMUController {
    private(set) var process: Process?
    private(set) var running = false

    func start(initramfs: URL) throws {
        stop()
        let fm = FileManager.default
        for p in [MON, SOCK_VIEW, SOCK_VNC, "/tmp/ae5i-ser1.sock", "/tmp/ae5i-ser2.sock", "/tmp/ae5i-view.pid"] {
            try? fm.removeItem(atPath: p)
        }
        try? fm.removeItem(atPath: CONSOLE_LOG)
        // Host 控制/遥测走串口 2（ttyAMA2 ↔ /tmp/ae5i-ser2.sock），不再注入 SSH/dropbear。
        let launcher = SimPaths.qemuLauncher
        let qemu = SimPaths.qemuBinaryInFramework
        let vm = SimPaths.vmDir
        guard fm.isExecutableFile(atPath: launcher) else {
            throw NSError(domain: "AE5i", code: 1, userInfo: [NSLocalizedDescriptionKey: "缺少 QEMULauncher：\(launcher)"])
        }
        guard fm.fileExists(atPath: qemu) else {
            throw NSError(domain: "AE5i", code: 2, userInfo: [NSLocalizedDescriptionKey: "缺少 qemu-arm-softmmu：\(qemu)"])
        }
        let kernel = vm.appendingPathComponent("zImage")
        let dtb = vm.appendingPathComponent("vexpress-v2p-ca9.dtb")
        guard fm.fileExists(atPath: kernel.path), fm.fileExists(atPath: dtb.path),
              fm.fileExists(atPath: initramfs.path) else {
            throw NSError(domain: "AE5i", code: 3, userInfo: [NSLocalizedDescriptionKey: "虚拟机内核/DTB/initramfs 不完整"])
        }
        // 始终原样运行所选固件（qcfcpsim=1：保留固件自身 CFCP 行为）；
        // 界面上的按键/油门/巡航只修改物理插件（switch/hall/controller/battery）的值。
        // 不再使用 -icount：虚拟时钟跟着真实墙钟走，控制器加减速、50ms 轮询与实车同速，
        // 同时避免 sleep=off 下空闲循环白烧一个宿主 CPU 核。
        let append = "console=ttyAMA0,115200 root=/dev/ram rdinit=/init printk.time=1 qwait_scale=0 quiet loglevel=0 qzui=0 qearly=0 qcfcpsim=1"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launcher)
        p.arguments = [qemu, "-L", SimPaths.qemuLibDir, "-M", "vexpress-a9", "-cpu", "cortex-a9",
                       "-smp", "1", "-m", "512M", "-kernel", kernel.path, "-dtb", dtb.path,
                       "-initrd", initramfs.path, "-append", append,
                       "-display", "none", "-vnc", "unix:\(SOCK_VNC)",
                       "-name", "AE5i-HMI",
                       "-monitor", "unix:\(MON),server=on,wait=off",
                       "-monitor", "unix:\(SOCK_VIEW),server=on,wait=off",
                       "-serial", "file:\(CONSOLE_LOG)",
                       "-serial", "unix:/tmp/ae5i-ser1.sock,server=on,wait=off",
                       "-serial", "unix:/tmp/ae5i-ser2.sock,server=on,wait=off",
                       // 仅提供网卡；22 端口完全由固件用户态 sshd 决定，模拟器不再注入 SSH 服务。
                       // 若固件自身启动 sshd，可从 Host 用 127.0.0.1:2222 连接。
                       "-net", "nic,model=lan9118", "-net", "user,hostfwd=tcp:127.0.0.1:2222-:22",
                       "-device", "virtio-rng-device"]
        var env = ProcessInfo.processInfo.environment
        env["DYLD_FRAMEWORK_PATH"] = SimPaths.frameworksDir.path
        env["DYLD_LIBRARY_PATH"] = SimPaths.frameworksDir.path
        p.environment = env
        let logPath = "/tmp/ae5i-qemu.log"
        fm.createFile(atPath: logPath, contents: nil)
        if let fh = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) {
            p.standardOutput = fh
            p.standardError = fh
        }
        try p.run()
        process = p
        running = true
    }

    func stop() {
        guard let p = process, p.isRunning else { running = false; process = nil; return }
        p.terminate()
        let deadline = Date().addingTimeInterval(1.5)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        p.waitUntilExit()
        process = nil
        running = false
        Monitor.disconnect()
    }
}

