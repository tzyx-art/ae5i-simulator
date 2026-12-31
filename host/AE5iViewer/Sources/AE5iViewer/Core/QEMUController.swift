import AppKit
import Foundation
import Darwin

final class QEMUController {
    private(set) var process: Process?
    private(set) var running = false

    func start(initramfs: URL, userdataDir: URL? = nil, defaultBindAll: Bool = true) throws {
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
        let fwdBind = ProcessInfo.processInfo.environment["AE5I_FWD_BIND"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (defaultBindAll ? "0.0.0.0" : "127.0.0.1")
        let fwdOffset = Int(ProcessInfo.processInfo.environment["AE5I_FWD_OFFSET"] ?? "") ?? 0
        let netUser = "user,id=net0,hostfwd=tcp:\(fwdBind):\(2222 + fwdOffset)-:22,hostfwd=tcp:\(fwdBind):\(10086 + fwdOffset)-:10086,hostfwd=tcp:\(fwdBind):\(10950 + fwdOffset)-:10950,hostfwd=tcp:\(fwdBind):\(18080 + fwdOffset)-:18080"
        var args = [qemu, "-L", SimPaths.qemuLibDir, "-M", "vexpress-a9", "-cpu", "cortex-a9",
                    "-smp", "1", "-m", "512M", "-kernel", kernel.path, "-dtb", dtb.path,
                    "-initrd", initramfs.path, "-append", append,
                    "-display", "none", "-vnc", "unix:\(SOCK_VNC)",
                    "-name", "AE5i-HMI",
                    "-monitor", "unix:\(MON),server=on,wait=off",
                    "-monitor", "unix:\(SOCK_VIEW),server=on,wait=off",
                    "-serial", "file:\(CONSOLE_LOG)",
                    "-serial", "unix:/tmp/ae5i-ser1.sock,server=on,wait=off",
                    "-serial", "unix:/tmp/ae5i-ser2.sock,server=on,wait=off",
                    // 转发 22(SSH)/10086(P2P)/10950(OTA)/18080(logd)；完全仿真版默认绑定 0.0.0.0 供真手机直连，
                    // 可通过 AE5I_FWD_BIND 与 AE5I_FWD_OFFSET=N 调整。
                    // 改用 virtio-net-device 替代板载 lan9118（PIO 寄存器搬运在 TCG 下仅 ~110 KB/s），
                    // 实测 128 MB OTA 刷机速度提升数十倍。
                    "-netdev", netUser,
                    "-device", "virtio-net-device,netdev=net0",
                    "-device", "virtio-rng-device"]
        if let ud = userdataDir {
            try fm.createDirectory(at: ud, withIntermediateDirectories: true)
            args += ["-fsdev", "local,id=userdata,path=\(ud.path),security_model=none",
                     "-device", "virtio-9p-device,fsdev=userdata,mount_tag=userdata"]
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launcher)
        p.arguments = args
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

