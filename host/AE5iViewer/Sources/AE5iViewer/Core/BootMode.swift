import Foundation

/// 只有两种模式：
/// - realFirmware：原样运行固件的 CFCP 访问行为；固件自身有 bug（如二次 open 毒 fd）会自然复现。
/// - simulatedHardware：模拟底层硬件（CFCP 兼容返回），由用户在面板上的油门/刹车/灯光/档位等操作提供硬件数据。
enum BootMode: Int, CaseIterable {
    case realFirmware = 1
    case simulatedHardware = 2

    var title: String {
        switch self {
        case .realFirmware: return "真实固件（原样运行，含固件自身缺陷）"
        case .simulatedHardware: return "假数据（模拟底层硬件数据）"
        }
    }
    var sim: Int {
        switch self {
        case .realFirmware: return 1
        case .simulatedHardware: return 2
        }
    }
}
