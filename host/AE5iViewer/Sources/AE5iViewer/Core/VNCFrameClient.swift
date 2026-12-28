import Foundation
import CoreGraphics
import Darwin

/// QEMU VNC(RFB) 取帧客户端：直接从 QEMU 显示刷新通道拿增量脏矩形，
/// 不再用 HMP `screendump` 每帧写 1.8MB PPM 文件（HMP 会抢 BQL 暂停 vCPU，
/// 30fps 抓帧会把 guest 拖到很卡）。本类只请求 Raw 编码，维护一张
/// 1024×600 BGRA 本地帧缓冲，每次 FramebufferUpdate 完成后回调快照。
final class VNCFrameClient {
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?
    /// 主线程回调：完整帧 BGRA（字节序 B,G,R,X；逐行 1024*4）。
    var onFrame: ((Data) -> Void)?

    private let socketPath: String
    private let lock = NSLock()
    private var running = false
    private var fd: Int32 = -1
    private var thread: Thread?
    private var connected = false

    private(set) var width = 0
    private(set) var height = 0
    private var framebuffer = [UInt8]()
    private var scratch = [UInt8]()

    init(socketPath: String = SOCK_VNC) {
        self.socketPath = socketPath
    }

    func start() {
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        lock.unlock()
        let t = Thread { [weak self] in self?.runLoop() }
        t.name = "ae5i.vnc"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    func stop() {
        lock.lock()
        running = false
        let f = fd
        fd = -1
        lock.unlock()
        if f >= 0 {
            // runLoop 的线程持有 fd，只 shutdown 唤醒阻塞 read，由 runLoop 负责 close。
            shutdown(f, SHUT_RDWR)
        }
        thread = nil
        width = 0
        height = 0
        framebuffer.removeAll(keepingCapacity: false)
        scratch.removeAll(keepingCapacity: false)
    }

    private var isRunning: Bool {
        lock.lock(); let r = running; lock.unlock(); return r
    }

    private func setFD(_ f: Int32) {
        lock.lock(); fd = f; lock.unlock()
    }

    private func runLoop() {
        while isRunning {
            let f = connectUnix()
            if f < 0 {
                usleep(150_000)
                continue
            }
            setFD(f)
            var ok = false
            var didHandshake = false
            do {
                try handshake(f)
                didHandshake = true
                connected = true
                DispatchQueue.main.async { [weak self] in self?.onConnected?() }
                try readLoop(f)
                ok = true
            } catch {
                ok = false
                if didHandshake && self.isRunning {
                    FileHandle.standardError.write(Data("[vnc] stream ended: \(error)\n".utf8))
                }
            }
            connected = false
            lock.lock()
            if fd == f { fd = -1 }
            lock.unlock()
            close(f)
            DispatchQueue.main.async { [weak self] in self?.onDisconnected?() }
            if !ok && isRunning { usleep(150_000) }
        }
    }

    private func connectUnix() -> Int32 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard pathBytes.count <= maxLen else { return -1 }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { cptr in
                for i in 0..<pathBytes.count { cptr[i] = CChar(pathBytes[i]) }
                cptr[pathBytes.count] = 0
            }
        }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return -1 }
        var one: Int32 = 1
        _ = setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                Darwin.connect(s, sp, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            close(s)
            return -1
        }
        return s
    }

    private func sendAll(_ f: Int32, _ bytes: [UInt8]) throws {
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { raw -> Int in
                Darwin.write(f, raw.baseAddress!.advanced(by: off), bytes.count - off)
            }
            if n > 0 { off += n; continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { usleep(1000); continue }
            throw NSError(domain: "VNC", code: 1, userInfo: nil)
        }
    }

    private func recvExact(_ f: Int32, _ ptr: UnsafeMutableRawPointer, _ len: Int) throws {
        var off = 0
        while off < len {
            let n = Darwin.read(f, ptr.advanced(by: off), len - off)
            if n > 0 { off += n; continue }
            if n < 0 && (errno == EINTR) { continue }
            throw NSError(domain: "VNC", code: 2, userInfo: nil)
        }
    }

    private func recvBytes(_ f: Int32, _ len: Int) throws -> [UInt8] {
        var b = [UInt8](repeating: 0, count: len)
        try b.withUnsafeMutableBytes { raw in
            try recvExact(f, raw.baseAddress!, len)
        }
        return b
    }

    private func recvU8(_ f: Int32) throws -> UInt8 {
        var b: UInt8 = 0
        try recvExact(f, &b, 1)
        return b
    }

    private func recvU16(_ f: Int32) throws -> UInt16 {
        let b = try recvBytes(f, 2)
        return (UInt16(b[0]) << 8) | UInt16(b[1])
    }

    private func recvU32(_ f: Int32) throws -> UInt32 {
        let b = try recvBytes(f, 4)
        return (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
    }

    private func handshake(_ f: Int32) throws {
        let ver = try recvBytes(f, 12)
        guard String(bytes: ver, encoding: .ascii)?.hasPrefix("RFB ") == true else {
            throw NSError(domain: "VNC", code: 10, userInfo: nil)
        }
        try sendAll(f, Array("RFB 003.008\n".utf8))

        let nTypes = Int(try recvU8(f))
        if nTypes == 0 {
            let len = Int(try recvU32(f))
            if len > 0 { _ = try recvBytes(f, min(len, 4096)) }
            throw NSError(domain: "VNC", code: 11, userInfo: nil)
        }
        let types = try recvBytes(f, nTypes)
        guard types.contains(1) else {
            throw NSError(domain: "VNC", code: 12, userInfo: nil)
        }
        try sendAll(f, [1]) // security type None
        let sec = try recvU32(f)
        guard sec == 0 else { throw NSError(domain: "VNC", code: 13, userInfo: nil) }
        try sendAll(f, [1]) // shared session

        let w = Int(try recvU16(f))
        let h = Int(try recvU16(f))
        // QEMU 在客户机尚未配置 PL110 前会以默认 640×480 提供 VNC 画面；
        // 一旦客户端以该尺寸连上，之后固件切到 1024×600 也不会重发新尺寸。
        // 因此尺寸不匹配就断开重连，直到 QEMU 暴露真实的 1024×600 显示面。
        guard w == W, h == H else {
            throw NSError(domain: "VNC", code: 14, userInfo: nil)
        }
        let pf = try recvBytes(f, 16)
        let nameLen = Int(try recvU32(f))
        if nameLen > 0 { _ = try recvBytes(f, min(nameLen, 4096)) }
        width = w
        height = h
        framebuffer = [UInt8](repeating: 0, count: w * h * 4)
        scratch = [UInt8](repeating: 0, count: w * h * 4)

        // 客户端指定像素格式：32bpp / depth24 / little-endian / true-color
        // redShift=16 greenShift=8 blueShift=0 => 内存字节 B,G,R,0，与 CGImage noneSkipFirst|byteOrder32Little 一致。
        let setPF: [UInt8] = [
            0, 0, 0, 0,
            32, 24, 0, 1,
            0, 255, 0, 255, 0, 255,
            16, 8, 0,
            0, 0, 0
        ]
        try sendAll(f, setPF)
        // SetEncodings: 只请求 Raw(0)，避免 QEMU 默认 hextile/zlib 解码开销。
        try sendAll(f, [2, 0, 0, 1, 0, 0, 0, 0])
        _ = pf
    }

    private func requestUpdate(_ f: Int32, incremental: Bool) throws {
        let w = UInt16(width), h = UInt16(height)
        let msg: [UInt8] = [
            3, incremental ? 1 : 0,
            0, 0, 0, 0,
            UInt8(w >> 8), UInt8(w & 0xff),
            UInt8(h >> 8), UInt8(h & 0xff)
        ]
        try sendAll(f, msg)
    }

    private func readLoop(_ f: Int32) throws {
        try requestUpdate(f, incremental: false)
        while isRunning {
            let type = try recvU8(f)
            switch type {
            case 0:
                _ = try recvU8(f)
                let n = Int(try recvU16(f))
                for _ in 0..<n {
                    let x = Int(try recvU16(f))
                    let y = Int(try recvU16(f))
                    let rw = Int(try recvU16(f))
                    let rh = Int(try recvU16(f))
                    let enc = Int32(bitPattern: try recvU32(f))
                    if enc == 0 {
                        let bytes = rw * rh * 4
                        guard bytes <= scratch.count else {
                            throw NSError(domain: "VNC", code: 20, userInfo: nil)
                        }
                        try scratch.withUnsafeMutableBytes { raw in
                            try recvExact(f, raw.baseAddress!, bytes)
                        }
                        let x0 = max(0, min(x, width))
                        let y0 = max(0, min(y, height))
                        let rw0 = min(rw, width - x0)
                        let rh0 = min(rh, height - y0)
                        for row in 0..<rh0 {
                            let src = row * rw * 4
                            let dst = ((y0 + row) * width + x0) * 4
                            if src >= 0 && dst >= 0 && rw0 > 0 {
                                _ = framebuffer.withUnsafeMutableBufferPointer { fb in
                                    scratch.withUnsafeBufferPointer { sc in
                                        memcpy(fb.baseAddress! + dst, sc.baseAddress! + src, rw0 * 4)
                                    }
                                }
                            }
                        }
                    } else {
                        // 只请求了 Raw；若仍收到其它编码直接放弃本次连接重连。
                        throw NSError(domain: "VNC", code: 21, userInfo: nil)
                    }
                }
                let snapshot = Data(framebuffer)
                DispatchQueue.main.async { [weak self] in self?.onFrame?(snapshot) }
                try requestUpdate(f, incremental: true)
            case 1:
                _ = try recvU8(f)
                let n = Int(try recvU16(f))
                if n > 0 { _ = try recvBytes(f, n * 6) }
            case 2:
                break
            case 3:
                _ = try recvBytes(f, 3)
                let len = Int(try recvU32(f))
                if len > 0 { _ = try recvBytes(f, min(len, 4096)) }
            default:
                throw NSError(domain: "VNC", code: 22, userInfo: nil)
            }
        }
    }
}