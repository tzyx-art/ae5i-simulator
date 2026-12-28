import Foundation

import Foundation

struct GeminiPartition {
    let name: String
    let payloadOffset: Int
    let length: Int
}

struct GeminiFirmwareInfo {
    let url: URL
    let fileSize: Int
    let software: String
    let sdk: String
    let partitions: [GeminiPartition]
}

enum FirmwareOverlayError: LocalizedError {
    case notGemini(String)
    case badOffset(String)
    case unsquashfs(String)

    var errorDescription: String? {
        switch self {
        case .notGemini(let s): return "不是可识别的 AE5i GEMINI 固件：\(s)"
        case .badOffset(let s): return "固件结构异常：\(s)"
        case .unsquashfs(let s): return "解包固件分区失败：\(s)"
        }
    }
}

final class FirmwareOverlayBuilder {
    static func le32(_ d: Data, _ off: Int) -> UInt32 {
        return UInt32(d[d.startIndex + off])
            | (UInt32(d[d.startIndex + off + 1]) << 8)
            | (UInt32(d[d.startIndex + off + 2]) << 16)
            | (UInt32(d[d.startIndex + off + 3]) << 24)
    }

    static func cstr(_ d: Data, _ start: Int, _ len: Int) -> String {
        let bytes = d[d.startIndex + start ..< d.startIndex + start + len]
        if let z = bytes.firstIndex(of: 0) {
            return String(decoding: bytes[bytes.startIndex..<z], as: UTF8.self)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func inspect(_ url: URL) throws -> GeminiFirmwareInfo {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let head = try fh.read(upToCount: 0x1600) ?? Data()
        guard head.count >= 0x1600 else {
            throw FirmwareOverlayError.notGemini("文件过小")
        }
        let magic = String(decoding: head[head.startIndex..<head.startIndex + 6], as: UTF8.self)
        let inner = String(decoding: head[head.startIndex + 0x400..<head.startIndex + 0x410], as: UTF8.self)
        guard magic == "GEMINI", inner == "Gemini_ISP_image" else {
            throw FirmwareOverlayError.notGemini("缺少 GEMINI / Gemini_ISP_image 头")
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let declared = Int(le32(head, 6))
        guard declared == fileSize else {
            throw FirmwareOverlayError.badOffset("声明长度 \(declared) != 实际 \(fileSize)")
        }
        var parts: [GeminiPartition] = []
        for pos in stride(from: 0xc80, to: 0x1600, by: 0x80) {
            let name = cstr(head, pos, 32)
            let off = Int(le32(head, pos + 68)) + 0x400
            let len = Int(le32(head, pos + 72))
            if len > 0 && off >= 0x4400 && off + len <= fileSize {
                parts.append(GeminiPartition(name: name, payloadOffset: off, length: len))
            } else if !name.isEmpty && len > 0 {
                throw FirmwareOverlayError.badOffset("分区 \(name) 越界")
            }
        }
        let software = cstr(head, 0x40, 0x40)
        let sdk = cstr(head, 0x80, 0x40)
        return GeminiFirmwareInfo(url: url, fileSize: fileSize, software: software, sdk: sdk, partitions: parts)
    }

    private static func copySlice(from url: URL, offset: Int, length: Int, to dst: URL) throws {
        let inFh = try FileHandle(forReadingFrom: url)
        defer { try? inFh.close() }
        try inFh.seek(toOffset: UInt64(offset))
        FileManager.default.createFile(atPath: dst.path, contents: nil, attributes: nil)
        let outFh = try FileHandle(forWritingTo: dst)
        defer { try? outFh.close() }
        var remaining = length
        while remaining > 0 {
            let want = min(remaining, 4 * 1024 * 1024)
            guard let chunk = try inFh.read(upToCount: want), !chunk.isEmpty else { break }
            try outFh.write(contentsOf: chunk)
            remaining -= chunk.count
        }
        if remaining != 0 {
            throw FirmwareOverlayError.badOffset("分区读取不足，缺少 \(remaining) 字节")
        }
    }

    private static func runTool(_ exe: String, args: [String], env: [String: String]? = nil) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let env = env {
            var e = ProcessInfo.processInfo.environment
            for (k, v) in env { e[k] = v }
            p.environment = e
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch {
            throw FirmwareOverlayError.unsquashfs("无法启动 \(exe): \(error.localizedDescription)")
        }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(data: data, encoding: .utf8) ?? ""
        if p.terminationStatus != 0 {
            throw FirmwareOverlayError.unsquashfs("\(exe) exit=\(p.terminationStatus) \(out.suffix(400))")
        }
        return out
    }

    private static func writeCPIOEntry(_ out: FileHandle, name: String, ino: Int, mode: Int, data: Data) throws {
        let nameBytes = Array(name.utf8) + [0]
        let namesize = nameBytes.count
        let header = String(format: "070701%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x",
                            ino, mode, 0, 0, 1, 0, data.count, 0, 0, 0, 0, namesize, 0)
        var blob = Data(header.utf8)
        blob.append(contentsOf: nameBytes)
        while blob.count % 4 != 0 { blob.append(0) }
        blob.append(data)
        while blob.count % 4 != 0 { blob.append(0) }
        try out.write(contentsOf: blob)
    }

    private static func appendFile(_ out: FileHandle, src: URL, guestPath: String, ino: inout Int) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: src.path, isDirectory: &isDir), !isDir.boolValue else { return }
        let attrs = try FileManager.default.attributesOfItem(atPath: src.path)
        let perm = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
        let mode = 0o100000 | (perm & 0o7777)
        let data = try Data(contentsOf: src, options: [.mappedIfSafe])
        try writeCPIOEntry(out, name: guestPath, ino: ino, mode: mode, data: data)
        ino += 1
    }

    /// 取 GEMINI 的 spsdk./spapp. 分区中影响应用层的关键文件，做成追加式 initramfs 覆盖层。
    /// 说明：这是应用层模拟覆盖（UI 预加载库/资产/活动/模块/动画），不是执行 BIN 里的内核驱动。
    static func buildOverlay(bin: URL, baseInitramfs: URL, toolsDir: URL, workDir: URL,
                             progress: @escaping (String) -> Void) throws -> URL {
        let info = try inspect(bin)
        progress("固件 \(info.software) / SDK \(info.sdk)，正在解包 spsdk/spapp…")
        let fm = FileManager.default
        try? fm.removeItem(at: workDir)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        let unsq = toolsDir.appendingPathComponent("unsquashfs").path
        let unsqExe = fm.isExecutableFile(atPath: unsq) ? unsq : "/opt/homebrew/bin/unsquashfs"
        let libDir = toolsDir.appendingPathComponent("lib")
        let env: [String: String]? = fm.fileExists(atPath: libDir.path)
            ? ["DYLD_LIBRARY_PATH": libDir.path] : nil

        var trees: [String: URL] = [:]
        for partName in ["spsdk.", "spapp."] {
            guard let part = info.partitions.first(where: { $0.name == partName }) else { continue }
            let payload = workDir.appendingPathComponent(partName.replacingOccurrences(of: ".", with: "") + ".squashfs")
            let tree = workDir.appendingPathComponent(partName.replacingOccurrences(of: ".", with: "") + ".tree")
            try copySlice(from: bin, offset: part.payloadOffset, length: part.length, to: payload)
            _ = try runTool(unsqExe, args: ["-no-progress", "-no-xattrs", "-d", tree.path, payload.path], env: env)
            try? fm.removeItem(at: payload)
            trees[partName] = tree
        }

        let out = workDir.appendingPathComponent("initramfs-with-fw.cpio")
        try fm.copyItem(at: baseInitramfs, to: out)
        let fh = try FileHandle(forWritingTo: out)
        defer { try? fh.close() }
        let end = try fh.seekToEnd()
        if end % 4 != 0 {
            try fh.write(contentsOf: Data(count: Int(4 - (end % 4))))
        }
        var ino = 90000

        if let sdk = trees["spsdk."] {
            let rels = ["lib/libae5settings.so", "share/zlink-ui/assets.pack", "share/zlink-ui/assets.idx",
                        "bin/zlink-logd", "sdkinfo.rc"]
            for rel in rels {
                let src = sdk.appendingPathComponent(rel)
                try appendFile(fh, src: src, guestPath: "tmp/sp/usr/local/" + rel, ino: &ino)
            }
        }
        if let app = trees["spapp."] {
            let rels = ["lib/activity/default/libdashclustoractivity.so",
                        "lib/activity/libcfeasyconnect.so",
                        "lib/module/default/libmcucommodule.so",
                        "assets/bootanim.zpk", "assets/shift_anim.zpk", "assets/shift_anim_ed.zpk"]
            for rel in rels {
                let src = app.appendingPathComponent(rel)
                try appendFile(fh, src: src, guestPath: "tmp/sp/application/" + rel, ino: &ino)
            }
            let boot = app.appendingPathComponent("assets/bootanim.zpk")
            try appendFile(fh, src: boot, guestPath: "tmp/sp/bootanim.zpk", ino: &ino)
        }
        // trailer
        let trailerName = Array("TRAILER!!!".utf8) + [0]
        let th = String(format: "070701%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x",
                        99999, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, trailerName.count, 0)
        var tb = Data(th.utf8)
        tb.append(contentsOf: trailerName)
        while tb.count % 4 != 0 { tb.append(0) }
        try fh.write(contentsOf: tb)
        try fh.synchronize()
        progress("固件覆盖层已生成（\(ino - 90000) 个文件），启动时使用该 BIN 的应用层")
        try? fm.removeItem(at: workDir.appendingPathComponent("spsdk.tree"))
        try? fm.removeItem(at: workDir.appendingPathComponent("spapp.tree"))
        return out
    }
}
