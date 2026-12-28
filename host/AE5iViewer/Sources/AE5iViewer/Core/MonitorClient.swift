import AppKit
import CoreGraphics
import Foundation
import Darwin

enum Monitor {
    static let client = HMPClient(path: SOCK_VIEW)
    static func probe() -> Bool { client.probe() }
    static func disconnect() { client.disconnect() }
    static func command(_ cmd: String, waitMs: UInt32 = 200) -> String? {
        let isShot = cmd.hasPrefix("screendump")
        let timeout = isShot ? max(Int(waitMs), 500) : max(Int(waitMs), 250)
        return client.command(cmd, timeoutMs: timeout)
    }
}

let frameLock = NSLock()
func readFrame() -> (pixels: Data, black: Bool)? {
    frameLock.lock()
    defer { frameLock.unlock() }
    let fm = FileManager.default
    if !fm.fileExists(atPath: MON) { return nil }
    try? fm.removeItem(atPath: SHOT)
    guard Monitor.command("screendump \(SHOT)", waitMs: 500) != nil else { return nil }
    var data: Data? = nil
    for _ in 0..<20 {
        if let d = try? Data(contentsOf: URL(fileURLWithPath: SHOT)), d.count > 1_800_000 { data = d; break }
        usleep(1000)
    }
    guard let d = data else { return nil }
    var idx = d.startIndex
    for _ in 0..<3 {
        guard let nl = d[idx...].firstIndex(of: 10) else { return nil }
        idx = d.index(after: nl)
    }
    let px = d.subdata(in: idx..<d.endIndex)
    guard px.count >= W * H * 3 else { return nil }
    var nonzero = 0, i = 0, samples = 0
    while i < px.count && samples < 800 {
        if px[px.startIndex + i] != 0 { nonzero += 1 }
        i += 1009; samples += 1
    }
    return (px, nonzero < 15)
}

func makeCGImage(from rgb: Data, width: Int = W, height: Int = H) -> CGImage? {
    guard let provider = CGDataProvider(data: rgb as CFData) else { return nil }
    let space = CGColorSpaceCreateDeviceRGB()
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24,
                   bytesPerRow: width * 3, space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}

/// 常驻 SSH 写管道：主机侧每按一次键/拖一次滑块只往 stdin 写一行，避免反复起 ssh 进程。
