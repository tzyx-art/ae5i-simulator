import Foundation

enum BootMode: Int, CaseIterable {
    case faithful = 1
    case compatible = 2
    case demo = 3
    case disabled = 0

    var title: String {
        switch self {
        case .faithful: return "真实故障复现（CFCP 二次 open → oops）"
        case .compatible: return "交互兼容（实时数据 + 按键）"
        case .demo: return "假数据演示（qzuidemo=1）"
        case .disabled: return "关闭车辆桩（无 CFCP）"
        }
    }
    var sim: Int {
        switch self {
        case .faithful: return 1
        case .compatible: return 2
        case .demo: return 0
        case .disabled: return 0
        }
    }
    var demoFlag: Int { self == .demo ? 1 : 0 }
}

