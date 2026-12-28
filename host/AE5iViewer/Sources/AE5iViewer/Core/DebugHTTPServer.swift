import Foundation
import Darwin

struct DebugHTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let body: Data
}

struct DebugHTTPResponse {
    var status: Int = 200
    var reason: String = "OK"
    var contentType: String = "application/json; charset=utf-8"
    var body: Data = Data()

    static func json(_ obj: Any, status: Int = 200) -> DebugHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: obj,
                                                options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        return DebugHTTPResponse(status: status, reason: status == 200 ? "OK" : "Error",
                                 contentType: "application/json; charset=utf-8", body: data)
    }

    static func text(_ s: String, status: Int = 200) -> DebugHTTPResponse {
        DebugHTTPResponse(status: status, reason: status == 200 ? "OK" : "Error",
                          contentType: "text/plain; charset=utf-8", body: Data(s.utf8))
    }
}

/// 仅监听 127.0.0.1 的本地 HTTP 调试接口，供 AI / 脚本读取日志、状态、遥测、截图并注入物理输入。
/// 无外部依赖；默认端口 19353，可用 AE5I_DEBUG_PORT 覆盖，实际端口写入 /tmp/ae5i-debug.port。
final class DebugHTTPServer {
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var handler: ((DebugHTTPRequest) -> DebugHTTPResponse)?
    private(set) var port: UInt16 = 0
    private var thread: Thread?

    func start(preferredPort: UInt16, handler: @escaping (DebugHTTPRequest) -> DebugHTTPResponse) -> UInt16? {
        stop()
        self.handler = handler
        let forced = ProcessInfo.processInfo.environment["AE5I_DEBUG_PORT"].flatMap { UInt16($0) }
        let candidates: [UInt16] = forced.map { [$0] } ?? (0..<12).map { preferredPort &+ UInt16($0) }
        for candidate in candidates {
            if let fd = bindLoopback(candidate) {
                stateLock.lock()
                listenFD = fd
                port = candidate
                running = true
                stateLock.unlock()
                try? "\(candidate)\n".write(toFile: "/tmp/ae5i-debug.port", atomically: true, encoding: .utf8)
                let t = Thread { [weak self] in self?.acceptLoop(fd) }
                t.name = "ae5i.debug.http"
                t.qualityOfService = .utility
                thread = t
                t.start()
                return candidate
            }
        }
        return nil
    }

    func stop() {
        stateLock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        stateLock.unlock()
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        thread = nil
    }

    private var isRunning: Bool {
        stateLock.lock(); let r = running; stateLock.unlock(); return r
    }

    private func bindLoopback(_ port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        let rc = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                Darwin.bind(fd, sp, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0, listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return nil
        }
        var tmo = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tmo, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tmo, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func acceptLoop(_ fd: Int32) {
        while isRunning {
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) { p -> Int32 in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                    Darwin.accept(fd, sp, &len)
                }
            }
            if client < 0 {
                if !isRunning { break }
                if errno == EINTR || errno == EAGAIN { usleep(1000); continue }
                usleep(10_000)
                continue
            }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var tmo = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tmo, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tmo, socklen_t(MemoryLayout<timeval>.size))
            handleClient(client)
            Darwin.close(client)
        }
    }

    private func handleClient(_ fd: Int32) {
        guard let req = readRequest(fd) else {
            writeResponse(fd, DebugHTTPResponse.text("bad request\n", status: 400))
            return
        }
        let resp = handler?(req) ?? DebugHTTPResponse.text("no handler\n", status: 503)
        writeResponse(fd, resp)
    }

    private func recvSome(_ fd: Int32, _ maxLen: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: maxLen)
        let n = buf.withUnsafeMutableBytes { raw in
            Darwin.recv(fd, raw.baseAddress, maxLen, 0)
        }
        if n <= 0 { return [] }
        return Array(buf[0..<n])
    }

    private func readRequest(_ fd: Int32) -> DebugHTTPRequest? {
        var data = Data()
        var headerEnd: Range<Data.Index>?
        let sep = Data([13, 10, 13, 10])
        while data.count < 64 * 1024 {
            let chunk = recvSome(fd, 8192)
            if chunk.isEmpty { break }
            data.append(contentsOf: chunk)
            if let r = data.range(of: sep) { headerEnd = r; break }
        }
        guard let hRange = headerEnd else { return nil }
        let headerData = data[data.startIndex..<hRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }
        let method = parts[0].uppercased()
        let target = parts[1]
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }
        let contentLength = min(2 * 1024 * 1024, max(0, Int(headers["content-length"] ?? "0") ?? 0))
        var body = Data(data[hRange.upperBound..<data.endIndex].prefix(contentLength))
        while body.count < contentLength {
            let chunk = recvSome(fd, min(8192, contentLength - body.count))
            if chunk.isEmpty { break }
            body.append(contentsOf: chunk)
        }
        var path = target
        var query: [String: String] = [:]
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            let qs = String(target[target.index(after: q)...])
            if let comps = URLComponents(string: "http://localhost/?\(qs)") {
                for item in comps.queryItems ?? [] {
                    if let v = item.value { query[item.name] = v }
                }
            }
        }
        if let percent = path.removingPercentEncoding { path = percent }
        return DebugHTTPRequest(method: method, path: path, query: query, body: body)
    }

    private func writeResponse(_ fd: Int32, _ resp: DebugHTTPResponse) {
        var head = "HTTP/1.1 \(resp.status) \(resp.reason)\r\n"
        head += "Content-Type: \(resp.contentType)\r\n"
        head += "Content-Length: \(resp.body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(resp.body)
        out.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var off = 0
            while off < out.count {
                let n = Darwin.send(fd, base + off, out.count - off, 0)
                if n > 0 { off += n; continue }
                if n < 0 && (errno == EAGAIN || errno == EINTR) { usleep(1000); continue }
                break
            }
        }
    }
}
