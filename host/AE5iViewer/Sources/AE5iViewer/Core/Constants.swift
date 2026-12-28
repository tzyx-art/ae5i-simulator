import AppKit
import Foundation

import AppKit
import Darwin

let MON = "/tmp/ae5i-mon.sock"
let SOCK_VIEW = "/tmp/ae5i-view.sock"
let SOCK_VNC = "/tmp/ae5i-view-vnc.sock"
let CONSOLE_LOG = "/tmp/ae5i-console.log"
let HOST_LOG_PATH = "/tmp/ae5i-host.log"
let SHOT = "/tmp/ae5i_shot.ppm"
let W = 1024
let H = 600
// 主机窗口布局（1024×600 仪表画面保持车机原始分辨率）
let WINDOW_W: CGFloat = 1480
let WINDOW_H: CGFloat = 900
let SCREEN_X: CGFloat = 16
let SCREEN_Y: CGFloat = 176
let SIDEBAR_X: CGFloat = 1056
let SIDEBAR_Y: CGFloat = 16
let SIDEBAR_W: CGFloat = 408
let SIDEBAR_H: CGFloat = 872

// OEM 固件自定义 QKey 码（来自 AE5Studio 的反推与实车 keymap）。
let KEY_SET = 0x1100226
let KEY_UP = 0x1100227
let KEY_DOWN = 0x110022b
let KEY_BACK = 0x110022e
let KEY_FN = 0x1100225
let KEY_MODE_M = 0x110022f
let KEY_MODE_P = 0x1100230
let KEY_PWR = 0x1100231
let KEY_OTA = 0x1100232
let KEY_LIGHT = 0x1100233
// 注意：0x1100234 在官方固件 ComListView 里被用作 OEM 列表导航键（按下会弹出列表），
// 不是车把“定速巡航”物理开关。定速巡航现在直接走 MCU 开关/控制器插件（switch.cruise）。
let KEY_CRUISE = 0x1100234
let KEY_CUSTOM = 0x1100236
let KEY_TURN_L = 0x1100238
let KEY_TURN_R = 0x1100232
let KEY_LOGO = 0x110023a

