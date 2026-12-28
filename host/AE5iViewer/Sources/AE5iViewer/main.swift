import AppKit
import Foundation
import Darwin

if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--prepare-firmware" {
    let bin = URL(fileURLWithPath: CommandLine.arguments[2])
    let outDir = URL(fileURLWithPath: CommandLine.arguments[3])
    do {
        let out = try FirmwareOverlayBuilder.buildOverlay(
            bin: bin,
            runtimeDir: SimPaths.runtimeDir,
            platformDir: SimPaths.platformDir,
            toolsDir: SimPaths.unsquashfsDir,
            workDir: outDir) { msg in print("[prepare] \(msg)"); fflush(stdout) }
        print(out.path)
        exit(0)
    } catch {
        fputs("prepare failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
// 单实例锁：多个查看器同时 60Hz screendump 会严重拖慢 QEMU（开机被拖到 4~10 秒）
let viewerLockFd = open("/tmp/ae5i-viewer.lock", O_CREAT | O_RDWR, 0o666)
if viewerLockFd >= 0 && flock(viewerLockFd, LOCK_EX | LOCK_NB) != 0 {
    exit(0)
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
