import AppKit
import Foundation
import Darwin

final class HMPClient {
    let path: String
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var rx = Data()
    private let prompt = Data("(qemu) ".utf8)

    init(path: String) { self.path = path }

    private func closeLocked() {
        if fd >= 0 { close(fd); fd = -1 }
        rx.removeAll(keepingCapacity: false)
    }

    private func drainResponseLocked(timeoutMs: Int) -> String? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var tmp = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            if let r = rx.range(of: prompt) {
                let resp = String(data: rx.subdata(in: rx.startIndex..<r.lowerBound), encoding: .utf8) ?? ""
                rx.removeSubrange(rx.startIndex..<r.upperBound)
                return resp
            }
            let n = recv(fd, &tmp, tmp.count, MSG_DONTWAIT)
            if n > 0 { rx.append(contentsOf: tmp[0..<n]); continue }
            if n == 0 { closeLocked(); return nil }
            if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { closeLocked(); return nil }
            usleep(500)
        }
        return nil
    }

    private func connectLocked(timeoutMs: Int = 800) -> Bool {
        if fd >= 0 { return true }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        if s < 0 { return false }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            path.utf8CString.withUnsafeBytes { src in
                dst.copyBytes(from: UnsafeRawBufferPointer(rebasing: src.prefix(dst.count)))
            }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if rc != 0 { close(s); return false }
        fd = s
        rx.removeAll(keepingCapacity: false)
        if drainResponseLocked(timeoutMs: timeoutMs) == nil { closeLocked(); return false }
        return true
    }

    func disconnect() { lock.lock(); closeLocked(); lock.unlock() }

    func probe() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 { return true }
        if connectLocked(timeoutMs: 400) { return true }
        usleep(1500)
        return connectLocked(timeoutMs: 400)
    }

    func command(_ cmd: String, timeoutMs: Int) -> String? {
        lock.lock(); defer { lock.unlock() }
        for attempt in 0..<3 {
            if fd < 0 && !connectLocked(timeoutMs: min(timeoutMs, 600)) {
                if attempt < 2 { usleep(2000); continue }
                return nil
            }
            let bytes = Array((cmd + "\n").utf8)
            let sent = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            if sent == bytes.count, let resp = drainResponseLocked(timeoutMs: timeoutMs) { return resp }
            closeLocked()
            if attempt < 2 { usleep(1500) }
        }
        return nil
    }
}

