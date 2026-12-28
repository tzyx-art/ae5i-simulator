import Foundation

/// 固件专属功能的动态触发器声明。
///
/// 插件作者在 `guest/plugins/<id>/manifest.json` 中声明按钮；构建时复制到
/// `sim-runtime/triggers/<id>.json`，Host 启动时扫描并动态生成右侧「插件触发器」按钮。
/// 点击后通过串口控制通道发送 `TRIGGER seq <plugin_id> <trigger_id> <arg...>`，
/// guest core 分发给插件 `on_trigger`，由插件负责翻译成固件私有接口事件。
struct TriggerManifest: Codable {
    struct Trigger: Codable {
        let id: String
        let label: String
        let arg: String?
    }
    let schema: Int?
    let id: String
    let title: String
    let description: String?
    let triggers: [Trigger]

    static func loadAll() -> [TriggerManifest] {
        let dir = SimPaths.triggersDir
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        let dec = JSONDecoder()
        var out: [TriggerManifest] = []
        for f in files where f.pathExtension.lowercased() == "json" {
            if let data = try? Data(contentsOf: f),
               let m = try? dec.decode(TriggerManifest.self, from: data) {
                out.append(m)
            }
        }
        return out.sorted { $0.id < $1.id }
    }
}
