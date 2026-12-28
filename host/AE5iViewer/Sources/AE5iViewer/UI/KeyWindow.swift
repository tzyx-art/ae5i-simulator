import AppKit
import Foundation

final class KeyWindow: NSWindow {
    var onKey: ((String) -> Void)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let k = mapKey(event) { onKey?(k); return }
        super.sendEvent(event)
    }
    private func mapKey(_ event: NSEvent) -> String? {
        switch event.keyCode {
        case 126: return "f2"
        case 125: return "f3"
        case 123: return "esc"
        case 124: return "f1"
        case 36, 76: return "ret"
        case 53: return "esc"
        case 122: return "f1"
        case 120: return "f2"
        case 99: return "f3"
        case 118: return "f4"
        case 96: return "f5"
        case 97: return "f6"
        case 98: return "f7"
        case 100: return "f8"
        case 101: return "f9"
        case 109: return "f10"
        case 103: return "f11"
        default: break
        }
        if let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "w": return "f2"
            case "s": return "f3"
            case "a": return "esc"
            case "d": return "ret"
            default: break
            }
        }
        return nil
    }
}

/// 高对比彩色按钮：自绘圆角底色 + 白色文字，避免深色面板上按钮融进背景。
