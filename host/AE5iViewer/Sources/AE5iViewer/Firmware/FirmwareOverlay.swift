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
    case missingPart(String)
    case badRuntime(String)

    var errorDescription: String? {
        switch self {
        case .notGemini(let s): return "不是可识别的 AE5i GEMINI 固件：\(s)"
        case .badOffset(let s): return "固件结构异常：\(s)"
        case .unsquashfs(let s): return "解包固件分区失败：\(s)"
        case .missingPart(let s): return "固件缺少必需分区：\(s)"
        case .badRuntime(let s): return "模拟器运行时文件缺失：\(s)"
        }
    }
}

/// 纯模拟器 initramfs 构建器：
/// 只从用户选择的 BIN 中取 rootfs./spsdk./spapp. 三个应用分区，与模拟器平台文件、插件运行库合成
/// 一份完整 initramfs。不内置任何固件应用层，因此加载哪个 BIN 就运行哪个 BIN 自己的 Launcher/UI/库。
final class FirmwareOverlayBuilder {
    enum EntryKind {
        case dir(mode: Int)
        case file(src: URL, mode: Int, size: Int)
        case symlink(target: String)
        case inlineFile(mode: Int, data: Data)
    }

    struct Entry {
        let path: String
        let kind: EntryKind
    }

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

    private static func normalize(_ rel: String) -> String {
        var s = rel
        while s.hasPrefix("./") { s.removeFirst(2) }
        while s.hasPrefix("/") { s.removeFirst() }
        return s
    }

    private static func parentPaths(of path: String) -> [String] {
        let comps = path.split(separator: "/").map(String.init)
        guard comps.count > 1 else { return [] }
        var out: [String] = []
        var cur = ""
        for c in comps.dropLast() {
            cur = cur.isEmpty ? c : cur + "/" + c
            out.append(cur)
        }
        return out
    }

    private static func ensureParents(_ path: String, in manifest: inout [String: Entry]) {
        for p in parentPaths(of: path) where manifest[p] == nil {
            manifest[p] = Entry(path: p, kind: .dir(mode: 0o755))
        }
    }

    private static func addExistingPath(_ src: URL, guestPath: String, manifest: inout [String: Entry]) {
        let path = normalize(guestPath)
        guard !path.isEmpty else { return }
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: src.path), let type = attrs[.type] as? FileAttributeType else { return }
        switch type {
        case .typeDirectory:
            ensureParents(path, in: &manifest)
            manifest[path] = Entry(path: path, kind: .dir(mode: 0o755))
        case .typeSymbolicLink:
            let target = (try? fm.destinationOfSymbolicLink(atPath: src.path)) ?? ""
            ensureParents(path, in: &manifest)
            manifest[path] = Entry(path: path, kind: .symlink(target: target))
        case .typeRegular:
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            let perm = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            ensureParents(path, in: &manifest)
            manifest[path] = Entry(path: path, kind: .file(src: src, mode: 0o100000 | (perm & 0o7777), size: size))
        default:
            break
        }
    }

    private static func addTree(_ root: URL, guestPrefix: String, manifest: inout [String: Entry],
                                skip: (String) -> Bool = { _ in false }) {
        let fm = FileManager.default
        let prefix = normalize(guestPrefix)
        guard let subpaths = try? fm.subpathsOfDirectory(atPath: root.path) else { return }
        for raw in subpaths {
            let rel = normalize(raw)
            if rel.isEmpty || skip(rel) { continue }
            let gp = prefix.isEmpty ? rel : prefix + "/" + rel
            addExistingPath(root.appendingPathComponent(raw), guestPath: gp, manifest: &manifest)
        }
    }

    private static func addFileOverride(_ src: URL, guestPath: String, manifest: inout [String: Entry]) {
        guard FileManager.default.fileExists(atPath: src.path) else { return }
        addExistingPath(src, guestPath: guestPath, manifest: &manifest)
    }

    private static func writeCPIOHeader(_ out: FileHandle, name: String, ino: Int, mode: Int, size: Int, nlink: Int) throws {
        let nameBytes = Array(name.utf8) + [0]
        let header = String(format: "070701%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x",
                            ino, mode, 0, 0, nlink, 0, size, 0, 0, 0, 0, nameBytes.count, 0)
        var blob = Data(header.utf8)
        blob.append(contentsOf: nameBytes)
        while blob.count % 4 != 0 { blob.append(0) }
        try out.write(contentsOf: blob)
    }

    private static func writeEntry(_ out: FileHandle, entry: Entry, ino: Int) throws {
        switch entry.kind {
        case .dir(let mode):
            try writeCPIOHeader(out, name: entry.path, ino: ino, mode: 0o040000 | (mode & 0o7777), size: 0, nlink: 2)
        case .symlink(let target):
            let data = Data(target.utf8)
            try writeCPIOHeader(out, name: entry.path, ino: ino, mode: 0o120000 | 0o777, size: data.count, nlink: 1)
            try out.write(contentsOf: data)
            let pad = (4 - data.count % 4) % 4
            if pad > 0 { try out.write(contentsOf: Data(count: pad)) }
        case .inlineFile(let perm, let data):
            try writeCPIOHeader(out, name: entry.path, ino: ino, mode: 0o100000 | (perm & 0o7777), size: data.count, nlink: 1)
            try out.write(contentsOf: data)
            let pad = (4 - data.count % 4) % 4
            if pad > 0 { try out.write(contentsOf: Data(count: pad)) }
        case .file(let src, let mode, let size):
            try writeCPIOHeader(out, name: entry.path, ino: ino, mode: mode, size: size, nlink: 1)
            let inFh = try FileHandle(forReadingFrom: src)
            defer { try? inFh.close() }
            var remaining = size
            while remaining > 0 {
                let want = min(remaining, 1024 * 1024)
                guard let chunk = try inFh.read(upToCount: want), !chunk.isEmpty else { break }
                try out.write(contentsOf: chunk)
                remaining -= chunk.count
            }
            if remaining != 0 {
                throw FirmwareOverlayError.badOffset("读取 \(src.lastPathComponent) 不足 \(remaining) 字节")
            }
            let pad = (4 - size % 4) % 4
            if pad > 0 { try out.write(contentsOf: Data(count: pad)) }
        }
    }

    /// 从用户 BIN 的 rootfs./spsdk./spapp. 三个分区合成完整模拟器 initramfs。
    /// - runtimeDir: 含 init + usr/local/lib/libae5i_sim_core.so + plugins 的目录
    /// - platformDir: 含 lib/ipcshim.so、etc/ae5i-sim/*.conf 的目录（不含模拟器注入 SSH）
    static func buildOverlay(bin: URL, runtimeDir: URL, platformDir: URL, toolsDir: URL, workDir: URL,
                             progress: @escaping (String) -> Void) throws -> URL {
        let info = try inspect(bin)
        let fm = FileManager.default
        let runtimeInit = runtimeDir.appendingPathComponent("init")
        let runtimeCore = runtimeDir.appendingPathComponent("usr/local/lib/libae5i_sim_core.so")
        let runtimePlugins = runtimeDir.appendingPathComponent("usr/local/lib/ae5i-sim/plugins")
        guard fm.isExecutableFile(atPath: runtimeInit.path),
              fm.fileExists(atPath: runtimeCore.path),
              fm.fileExists(atPath: runtimePlugins.path) else {
            throw FirmwareOverlayError.badRuntime(runtimeDir.path)
        }
        guard fm.fileExists(atPath: platformDir.appendingPathComponent("lib/ipcshim.so").path) else {
            throw FirmwareOverlayError.badRuntime(platformDir.path)
        }

        progress("固件 \(info.software) / SDK \(info.sdk)，正在解包 rootfs / spsdk / spapp…")
        try? fm.removeItem(at: workDir)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        let unsq = toolsDir.appendingPathComponent("unsquashfs").path
        let unsqExe = fm.isExecutableFile(atPath: unsq) ? unsq : "/opt/homebrew/bin/unsquashfs"
        let libDir = toolsDir.appendingPathComponent("lib")
        let env: [String: String]? = fm.fileExists(atPath: libDir.path)
            ? ["DYLD_LIBRARY_PATH": libDir.path] : nil

        var trees: [String: URL] = [:]
        for partName in ["rootfs.", "spsdk.", "spapp."] {
            guard let part = info.partitions.first(where: { $0.name == partName || $0.name == String(partName.dropLast()) }) else {
                throw FirmwareOverlayError.missingPart(partName)
            }
            let key = String(partName.dropLast())
            let payload = workDir.appendingPathComponent("\(key).squashfs")
            let tree = workDir.appendingPathComponent("\(key).tree")
            try copySlice(from: bin, offset: part.payloadOffset, length: part.length, to: payload)
            _ = try runTool(unsqExe, args: ["-no-progress", "-no-xattrs", "-d", tree.path, payload.path], env: env)
            try? fm.removeItem(at: payload)
            trees[key] = tree
        }

        var manifest: [String: Entry] = [:]
        // 1. 固件 rootfs（跳过其 /init，改由模拟器 init 接管）
        if let root = trees["rootfs"] {
            addTree(root, guestPrefix: "", manifest: &manifest, skip: { rel in rel == "init" })
        }
        // 2. 固件应用层：spapp -> /tmp/sp/application（/application 软链指向它）
        if let app = trees["spapp"] {
            addTree(app, guestPrefix: "tmp/sp/application", manifest: &manifest)
        }
        // 3. 固件 SDK 层：spsdk -> /tmp/sp/usr/local（/usr/local 软链指向它）
        if let sdk = trees["spsdk"] {
            addTree(sdk, guestPrefix: "tmp/sp/usr/local", manifest: &manifest)
        }
        // 4. 运行目录
        for d in ["tmp", "tmp/sp", "tmp/sp/log", "tmp/sp/etc", "tmp/sp/home",
                  "tmp/sp/media", "tmp/sp/media/flash", "tmp/sp/media/flash/userdata", "tmp/sp/media/flash/nvm",
                  "tmp/sp/mnt", "tmp/sp/modules", "tmp/sp/root", "tmp/sp/system", "tmp/sp/var"] {
            ensureParents(d, in: &manifest)
            if manifest[d] == nil { manifest[d] = Entry(path: d, kind: .dir(mode: 0o755)) }
        }
        // 5. 模拟器平台文件（ipcshim / etc/ae5i-sim 插件默认配置；属性区由 guest init 运行时生成）
        addTree(platformDir, guestPrefix: "", manifest: &manifest)
        // 6. 模拟器插件运行时（核心库与插件覆盖进 spsdk 的 usr/local/lib）
        addExistingPath(runtimeInit, guestPath: "init", manifest: &manifest)
        addFileOverride(runtimeCore, guestPath: "tmp/sp/usr/local/lib/libae5i_sim_core.so", manifest: &manifest)
        let runtimeOtaHook = runtimeDir.appendingPathComponent("usr/local/lib/libae5i_sim_ota_hook.so")
        if fm.fileExists(atPath: runtimeOtaHook.path) {
            addFileOverride(runtimeOtaHook, guestPath: "tmp/sp/usr/local/lib/libae5i_sim_ota_hook.so", manifest: &manifest)
        }
        // p2ptoolserver 专用：Wi-Fi P2P 事件注入钩子（只在 cfmoto_P2p_server 进程生效）
        let runtimeWifiP2pHook = runtimeDir.appendingPathComponent("usr/local/lib/libae5i_sim_wifi_p2p.so")
        if fm.fileExists(atPath: runtimeWifiP2pHook.path) {
            addFileOverride(runtimeWifiP2pHook, guestPath: "tmp/sp/usr/local/lib/libae5i_sim_wifi_p2p.so", manifest: &manifest)
        }
        if let pluginFiles = try? fm.contentsOfDirectory(at: runtimePlugins, includingPropertiesForKeys: nil) {
            for p in pluginFiles where p.pathExtension == "so" {
                addFileOverride(p, guestPath: "tmp/sp/usr/local/lib/ae5i-sim/plugins/" + p.lastPathComponent, manifest: &manifest)
            }
        }
        // 模拟器自带 CFCP 诊断/回归探针（0x4566 语义）：runtime 构建产物里存在才注入
        let runtimeCfcpProbe = runtimeDir.appendingPathComponent("usr/local/bin/cfcp_probe")
        if fm.fileExists(atPath: runtimeCfcpProbe.path) {
            addFileOverride(runtimeCfcpProbe, guestPath: "tmp/sp/usr/local/bin/cfcp_probe", manifest: &manifest)
        }
        // 模拟器专用 libbt-ipc ANCS 假栈：固件 zancsd 存在时优先 dlopen 它（真机无此文件则走真库）。
        // 不替换真正的 libbt-ipc.so，避免影响 bluetooth_server 等原厂进程。
        let runtimeAncsMock = runtimeDir.appendingPathComponent("usr/local/lib/libbt-ipc-ancs-mock.so")
        if fm.fileExists(atPath: runtimeAncsMock.path) {
            addFileOverride(runtimeAncsMock, guestPath: "tmp/sp/usr/local/lib/libbt-ipc-ancs-mock.so", manifest: &manifest)
        }
        // 模拟器专用 libbt-ipc BLE GATT Server 假栈：只给 zlink-ble-ota 用（BLE 救援刷机桥优先 dlopen 它）。
        // 同样不替换真的 libbt-ipc.so：bluetooth_server / zancsd 照旧走真库。
        let runtimeBleMock = runtimeDir.appendingPathComponent("usr/local/lib/libbt-ipc-ble-mock.so")
        if fm.fileExists(atPath: runtimeBleMock.path) {
            addFileOverride(runtimeBleMock, guestPath: "tmp/sp/usr/local/lib/libbt-ipc-ble-mock.so", manifest: &manifest)
        }
        // 7. 开机动画使用固件自带 bootanim.zpk（若存在）
        if let boot = manifest["tmp/sp/application/assets/bootanim.zpk"] {
            ensureParents("tmp/sp/bootanim.zpk", in: &manifest)
            manifest["tmp/sp/bootanim.zpk"] = Entry(path: "tmp/sp/bootanim.zpk", kind: boot.kind)
        }

        let out = workDir.appendingPathComponent("initramfs-from-firmware.cpio")
        fm.createFile(atPath: out.path, contents: nil)
        let fh = try FileHandle(forWritingTo: out)
        var count = 0
        var ino = 1000
        for path in manifest.keys.sorted() {
            guard let e = manifest[path] else { continue }
            ino += 1
            try writeEntry(fh, entry: e, ino: ino)
            count += 1
        }
        // trailer
        let trailer = "TRAILER!!!"
        let nameBytes = Array(trailer.utf8) + [0]
        let th = String(format: "070701%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x%08x",
                        ino + 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, nameBytes.count, 0)
        var tb = Data(th.utf8)
        tb.append(contentsOf: nameBytes)
        while tb.count % 4 != 0 { tb.append(0) }
        try fh.write(contentsOf: tb)
        try fh.synchronize()
        try? fh.close()
        let attrs = try fm.attributesOfItem(atPath: out.path)
        let bytes = (attrs[.size] as? NSNumber)?.intValue ?? 0
        progress("已由固件生成 initramfs（\(count) 项，\(bytes / 1048576) MB）")
        // 清理解包树
        for key in ["rootfs", "spsdk", "spapp"] {
            if let t = trees[key] { try? fm.removeItem(at: t) }
        }
        return out
    }
}
