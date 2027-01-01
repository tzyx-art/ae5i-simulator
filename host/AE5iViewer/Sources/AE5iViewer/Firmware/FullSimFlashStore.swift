import CryptoKit
import Darwin
import Foundation

struct FullSimFlashRecord: Codable {
    let source: String       // "stock" | "flashed" | "reset"
    let software: String
    let sha256: String
    let timestamp: String
    let note: String
}

struct FullSimFlashState: Codable {
    var mode: String         // "full"
    var source: String       // "stock" | "flashed"
    var software: String
    var sha256: String
    var flashCount: Int
    var lastFlashedAt: String
    var history: [FullSimFlashRecord]

    var asDictionary: [String: Any] {
        [
            "mode": mode,
            "source": source,
            "software": software,
            "sha256": sha256,
            "flashCount": flashCount,
            "lastFlashedAt": lastFlashedAt,
            "history": history.map {
                [
                    "source": $0.source,
                    "software": $0.software,
                    "sha256": $0.sha256,
                    "timestamp": $0.timestamp,
                    "note": $0.note,
                ]
            },
        ]
    }
}

/// 完全仿真模式持久化 Flash / 虚拟 Bootloader 状态管理。
/// 维护 active.bin、userdata/（通过 virtio-9p 挂载进 guest /media/flash/userdata）和 flash_state.json。
final class FullSimFlashStore {
    let rootDir: URL
    let activeBinURL: URL
    let userdataDir: URL
    let stateFileURL: URL
    private(set) var state: FullSimFlashState?

    init(rootDir: URL = SimPaths.fullSimDir) {
        self.rootDir = rootDir
        self.activeBinURL = rootDir.appendingPathComponent("active.bin")
        self.userdataDir = rootDir.appendingPathComponent("userdata", isDirectory: true)
        self.stateFileURL = rootDir.appendingPathComponent("flash_state.json")
    }

    private static func isoNow() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date())
    }

    static func sha256Hex(of url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try fh.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func atomicCopy(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        let tmp = dst.deletingLastPathComponent().appendingPathComponent("." + dst.lastPathComponent + ".tmp")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: src, to: tmp)
        if fm.fileExists(atPath: dst.path) {
            _ = try fm.replaceItemAt(dst, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dst)
        }
    }

    private func save(_ st: FullSimFlashState) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(st)
        try data.write(to: stateFileURL, options: .atomic)
        self.state = st
    }

    @discardableResult
    func loadExisting() throws -> FullSimFlashState {
        let data = try Data(contentsOf: stateFileURL)
        let loaded = try JSONDecoder().decode(FullSimFlashState.self, from: data)
        self.state = loaded
        return loaded
    }

    @discardableResult
    func ensureInitialized(stockBin: URL) throws -> FullSimFlashState {
        let fm = FileManager.default
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: userdataDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: activeBinURL.path),
           let data = try? Data(contentsOf: stateFileURL),
           let loaded = try? JSONDecoder().decode(FullSimFlashState.self, from: data),
           (try? FirmwareOverlayBuilder.inspect(activeBinURL)) != nil {
            self.state = loaded
            return loaded
        }
        return try factoryReset(stockBin: stockBin, clearUserdata: false)
    }

    @discardableResult
    func applyOtaImage(packURL: URL) throws -> FullSimFlashState {
        let fm = FileManager.default
        let info = try FirmwareOverlayBuilder.inspect(packURL)
        let digest = try Self.sha256Hex(of: packURL)
        try atomicCopy(from: packURL, to: activeBinURL)
        // 清理已刷写完成的临时包（与真车 Bootloader 升级完成行为一致）
        try? fm.removeItem(at: packURL)
        let zipURL = userdataDir.appendingPathComponent("update.zip")
        try? fm.removeItem(at: zipURL)

        let now = Self.isoNow()
        var next = state ?? FullSimFlashState(
            mode: "full", source: "flashed", software: info.software,
            sha256: digest, flashCount: 0, lastFlashedAt: now, history: []
        )
        next.source = "flashed"
        next.software = info.software
        next.sha256 = digest
        next.flashCount += 1
        next.lastFlashedAt = now
        next.history.append(FullSimFlashRecord(
            source: "flashed", software: info.software, sha256: digest,
            timestamp: now, note: "OTA via 10950/10086 (\(packURL.lastPathComponent))"
        ))
        if next.history.count > 20 { next.history.removeFirst(next.history.count - 20) }
        try save(next)
        return next
    }

    @discardableResult
    func factoryReset(stockBin: URL, clearUserdata: Bool) throws -> FullSimFlashState {
        let fm = FileManager.default
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        if clearUserdata && fm.fileExists(atPath: userdataDir.path) {
            try? fm.removeItem(at: userdataDir)
        }
        try fm.createDirectory(at: userdataDir, withIntermediateDirectories: true)
        let info = try FirmwareOverlayBuilder.inspect(stockBin)
        let digest = try Self.sha256Hex(of: stockBin)
        try atomicCopy(from: stockBin, to: activeBinURL)
        let now = Self.isoNow()
        let next = FullSimFlashState(
            mode: "full",
            source: "stock",
            software: info.software,
            sha256: digest,
            flashCount: 0,
            lastFlashedAt: now,
            history: [FullSimFlashRecord(
                source: "stock", software: info.software, sha256: digest,
                timestamp: now, note: clearUserdata ? "factory reset (userdata cleared)" : "initial stock firmware"
            )]
        )
        try save(next)
        return next
    }

    static func localLANIPv4() -> String {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "127.0.0.1" }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            if (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0,
               let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    let name = String(cString: cur.pointee.ifa_name)
                    if name == "en0" || name == "en1" { return ip }
                    if fallback == nil { fallback = ip }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return fallback ?? "127.0.0.1"
    }
}
