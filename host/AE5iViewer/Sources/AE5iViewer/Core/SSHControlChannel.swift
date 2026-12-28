import AppKit
import Foundation
import Darwin

final class PersistentSSHWriter {
    let name: String
    let remoteCommand: String
    private var proc: Process?
    private var stdinPipe: Pipe?
    private var lastStart = Date.distantPast
    private let lock = NSLock()

    init(name: String, remoteCommand: String) {
        self.name = name
        self.remoteCommand = remoteCommand
    }

    var isAlive: Bool {
        lock.lock(); defer { lock.unlock() }
        return proc?.isRunning ?? false
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        proc?.terminate(); proc = nil; stdinPipe = nil
    }

    private func ensureLocked() -> Bool {
        if let p = proc, p.isRunning { return true }
        let now = Date()
        guard now.timeIntervalSince(lastStart) >= 1.0 else { return false }
        lastStart = now
        let keyPath = SimPaths.sshKeyPath
        guard FileManager.default.fileExists(atPath: keyPath) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-T", "-q", "-i", keyPath, "-p", "2222",
                       "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
                       "-o", "LogLevel=ERROR", "-o", "BatchMode=yes", "-o", "ConnectTimeout=2",
                       "root@127.0.0.1", remoteCommand]
        let inp = Pipe()
        p.standardInput = inp
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        proc = p; stdinPipe = inp
        return true
    }

    @discardableResult
    func send(_ line: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard ensureLocked(), let fh = stdinPipe?.fileHandleForWriting else { return false }
        guard let data = (line + "\n").data(using: .utf8) else { return false }
        do { try fh.write(contentsOf: data); return true }
        catch { proc?.terminate(); proc = nil; stdinPipe = nil; return false }
    }
}

