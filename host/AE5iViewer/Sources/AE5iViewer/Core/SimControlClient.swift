import Foundation
import Darwin

/// Host ↔ guest 控制通道：QEMU 串口 2（/tmp/ae5i-ser2.sock ↔ guest /dev/ttyAMA2）。
///
/// 完全替代旧的模拟器注入 dropbear/SSH(2222) 方案：
/// - 不需要模拟器内置 SSH 服务，也不依赖固件用户态网络；
/// - 22 端口现在只由固件自身用户态程序（如 sshd）决定是否暴露；
/// - 逐行协议：CTRL / KEY / TRIGGER / PING → guest simctl 原子写 /tmp/sp/{controls,ae5.key,trigger}；
///   guest → Host 推送 TELEMETRY key=value ...、PORTS <port> ...（当前 TCP LISTEN 端口，变化时推送）
final class SimControlClient {
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?
    var onTelemetry: (([String: String]) -> Void)?
    var onPorts: (([Int]) -> Void)?
    var onOtaFlash: ((String) -> Void)?

    private let queue = DispatchQueue(label: "ae5i.sim.control")
    private let socketPath: String
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var retryTimer: DispatchSourceTimer?
    private var running = false
    private var connected = false
    private var rxBuffer = Data()

    init(socketPath: String = "/tmp/ae5i-ser2.sock") {
        self.socketPath = socketPath
    }

    func start() {
        queue.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.running = true
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(60))
            timer.setEventHandler { [weak self] in
                guard let self = self, self.running, !self.connected else { return }
                self.tryConnect()
            }
            self.retryTimer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.running = false
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.closeSocket(notify: false)
        }
    }

    @discardableResult
    func sendFault(_ cmd: String) -> Bool {
        send("FAULT \(cmd)")
    }

    @discardableResult
    func send(_ line: String) -> Bool {
        guard fd >= 0, connected else { return false }
        let targetFD = fd
        guard let data = (line + "\n").data(using: .utf8) else { return false }
        queue.async { [weak self] in
            guard let self = self, self.connected, self.fd == targetFD else { return }
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var offset = 0
                var retries = 0
                while offset < data.count && retries < 8 {
                    let n = Darwin.write(targetFD, base + offset, data.count - offset)
                    if n > 0 {
                        offset += n
                    } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        retries += 1
                        usleep(5_000)
                    } else {
                        break
                    }
                }
            }
        }
        return true
    }

    // MARK: - Private (all on queue)

    private func tryConnect() {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard pathBytes.count <= maxLen else { return }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen + 1) { cptr in
                for i in 0..<pathBytes.count { cptr[i] = CChar(pathBytes[i]) }
                cptr[pathBytes.count] = 0
            }
        }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        let rc = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                Darwin.connect(s, sp, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(s)
            return
        }
        let flags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        fd = s
        connected = true
        rxBuffer.removeAll(keepingCapacity: true)
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.setCancelHandler { Darwin.close(s) }
        readSource = src
        src.resume()
        DispatchQueue.main.async { [weak self] in self?.onConnected?() }
    }

    private func closeSocket(notify: Bool) {
        let wasConnected = connected
        connected = false
        if let src = readSource {
            readSource = nil
            src.cancel()
        }
        if fd >= 0 {
            fd = -1
        }
        rxBuffer.removeAll(keepingCapacity: false)
        if wasConnected && notify {
            DispatchQueue.main.async { [weak self] in self?.onDisconnected?() }
        }
    }

    private func readAvailable() {
        guard fd >= 0 else { return }
        var tmp = [UInt8](repeating: 0, count: 8192)
        let n = tmp.withUnsafeMutableBytes { raw -> Int in
            Darwin.read(fd, raw.baseAddress, raw.count)
        }
        if n > 0 {
            rxBuffer.append(contentsOf: tmp[0..<n])
            processLines()
        } else if n == 0 {
            closeSocket(notify: true)
        } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
            closeSocket(notify: true)
        }
    }

    private func processLines() {
        while let nl = rxBuffer.firstIndex(of: 0x0A) {
            let lineData = rxBuffer.subdata(in: rxBuffer.startIndex..<nl)
            rxBuffer.removeSubrange(rxBuffer.startIndex...nl)
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            handleLine(line.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func handleLine(_ line: String) {
        if line.hasPrefix("OTA_FLASH ") {
            let fname = String(line.dropFirst("OTA_FLASH ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !fname.isEmpty {
                DispatchQueue.main.async { [weak self] in self?.onOtaFlash?(fname) }
            }
            return
        }
        if line.hasPrefix("PORTS") && (line.count == 5 || line.hasPrefix("PORTS ")) {
            let payload = line.count == 5 ? "" : String(line.dropFirst("PORTS ".count))
            let ports = payload.split(whereSeparator: { $0 == " " || $0 == "\t" })
                .compactMap { Int($0) }
                .filter { $0 > 0 && $0 <= 65535 }
            DispatchQueue.main.async { [weak self] in self?.onPorts?(ports) }
            return
        }
        if line.hasPrefix("TELEMETRY ") {
            let payload = String(line.dropFirst("TELEMETRY ".count))
            var dict: [String: String] = [:]
            for token in payload.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                if let eq = token.firstIndex(of: "=") {
                    let k = String(token[token.startIndex..<eq])
                    let v = String(token[token.index(after: eq)...])
                    if !k.isEmpty { dict[k] = v }
                }
            }
            if !dict.isEmpty {
                DispatchQueue.main.async { [weak self] in self?.onTelemetry?(dict) }
            }
        }
    }
}
