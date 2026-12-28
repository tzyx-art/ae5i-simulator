import AppKit
import Foundation

// UI 构建、开机动画预览。
extension AppDelegate {
    func loadPreviewImages() {
        guard previewImages.isEmpty, !previewLoading else { return }
        previewLoading = true
        let dir = SimPaths.vmDir.appendingPathComponent("bootanim_preview")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var imgs: [NSImage] = []
            for i in 0..<64 {
                let p = dir.appendingPathComponent(String(format: "frame_%02d.png", i)).path
                guard let img = NSImage(contentsOfFile: p) else { break }
                imgs.append(img)
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.previewImages = imgs
                self.previewLoading = false
                if self.previewActive && self.previewLastIndex < 0 { self.previewStart = Date() }
            }
        }
    }

    func startBootPreview() {
        previewActive = true
        previewStart = Date()
        previewLastIndex = -1
        vlog("boot preview start frames=\(previewImages.count)")
        if previewImages.isEmpty { loadPreviewImages() }
    }

    func updateBootPreview() {
        guard previewActive, !previewImages.isEmpty else { return }
        let elapsed = Date().timeIntervalSince(previewStart)
        let idx = min(previewImages.count - 1, max(0, Int(elapsed * 30.0)))
        if idx != previewLastIndex {
            previewLastIndex = idx
            shownEver = true
            loadingLabel.isHidden = true
            imageView.image = previewImages[idx]
        }
    }

    func makeLabel(_ s: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                   font: NSFont, color: NSColor = .white, align: NSTextAlignment = .left) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.frame = NSRect(x: x, y: y, width: w, height: h)
        l.font = font
        l.textColor = color
        l.alignment = align
        l.lineBreakMode = .byTruncatingTail
        l.maximumNumberOfLines = 1
        return l
    }

    func buildUI() {
        let totalW = CGFloat(W) + PANEL_W
        let win = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: totalW, height: TOTAL_H),
                            styleMask: [.titled, .closable, .miniaturizable],
                            backing: .buffered, defer: false)
        win.title = "AE5i 独立高保真模拟器"
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false
        win.delegate = self
        let bg = rgb(14, 17, 22)
        win.backgroundColor = bg
        let content = NSView(frame: NSRect(x: 0, y: 0, width: totalW, height: TOTAL_H))
        content.wantsLayer = true
        content.layer?.backgroundColor = bg.cgColor
        win.contentView = content

        // ---- 左侧：标题 + 1024×600 仪表画面 + 控制台 ----
        titleLabel = makeLabel("AE5i 高保真模拟器  ·  QEMU Cortex-A9 + CFCP/按键行为桩",
                               x: 14, y: 832, w: CGFloat(W) - 28, h: 22,
                               font: NSFont.systemFont(ofSize: 15, weight: .bold), color: .white)
        content.addSubview(titleLabel)
        statusLabel = makeLabel("选择固件与模式后点击右侧「开机」；已连接外部 QEMU 时可直接操作。",
                                x: 14, y: 808, w: CGFloat(W) - 28, h: 20,
                                font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                                color: rgb(160, 174, 192))
        content.addSubview(statusLabel)
        connLabel = makeLabel("SSH 控制：未连接", x: 14, y: 786, w: CGFloat(W) - 28, h: 18,
                              font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
                              color: rgb(245, 184, 88))
        content.addSubview(connLabel)
        modeLabel = makeLabel("模式：—", x: 14, y: 764, w: CGFloat(W) - 28, h: 18,
                              font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
                              color: rgb(120, 190, 255))
        content.addSubview(modeLabel)

        imageView = NSImageView(frame: NSRect(x: 0, y: IMG_Y, width: CGFloat(W), height: CGFloat(H)))
        imageView.imageScaling = .scaleNone
        imageView.imageFrameStyle = .none
        imageView.wantsLayer = true
        imageView.layer?.backgroundColor = NSColor.black.cgColor
        content.addSubview(imageView)

        loadingLabel = NSTextField(labelWithString: "独立模拟器已就绪\n请选择启动模式并点击「开机」")
        loadingLabel.frame = NSRect(x: 0, y: IMG_Y + 240, width: CGFloat(W), height: 100)
        loadingLabel.alignment = .center
        loadingLabel.font = NSFont.systemFont(ofSize: 24, weight: .semibold)
        loadingLabel.textColor = .white
        loadingLabel.maximumNumberOfLines = 2
        content.addSubview(loadingLabel)

        deadBanner = NSTextField(labelWithString: "Launcher 已退出（模拟 CFCP 二次 open → kernel oops）— 画面停在最后一帧")
        deadBanner.frame = NSRect(x: 0, y: IMG_Y + CGFloat(H) - 34, width: CGFloat(W), height: 34)
        deadBanner.alignment = .center
        deadBanner.font = NSFont.boldSystemFont(ofSize: 14)
        deadBanner.textColor = .white
        deadBanner.drawsBackground = true
        deadBanner.backgroundColor = rgb(185, 28, 28)
        deadBanner.isBezeled = false
        deadBanner.isEditable = false
        deadBanner.isSelectable = false
        deadBanner.isHidden = true
        content.addSubview(deadBanner)

        consoleLabel = NSTextField(labelWithString: "")
        consoleLabel.frame = NSRect(x: 12, y: 8, width: CGFloat(W) - 24, height: 82)
        consoleLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        consoleLabel.textColor = rgb(160, 174, 192)
        consoleLabel.maximumNumberOfLines = 4
        consoleLabel.lineBreakMode = .byTruncatingHead
        consoleLabel.isSelectable = true
        content.addSubview(consoleLabel)

        // ---- 右侧控制面板 ----
        let panelX = CGFloat(W)
        let panel = NSView(frame: NSRect(x: panelX, y: 0, width: PANEL_W, height: TOTAL_H))
        panel.wantsLayer = true
        panel.layer?.backgroundColor = rgb(22, 27, 34).cgColor
        content.addSubview(panel)

        let px = panelX + 14
        let pw = PANEL_W - 28
        let sectionFont = NSFont.systemFont(ofSize: 11.5, weight: .bold)
        let sectionColor = rgb(190, 205, 224)
        let smallMono = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)

        // 开机/关机/截屏
        let cw = (pw - 12) / 3
        startButton = PadButton()
        startButton.frame = NSRect(x: px, y: 824, width: cw, height: 30)
        startButton.style("▶ 开机", rgb(22, 128, 80))
        startButton.onUp = { [weak self] in self?.startClicked() }
        content.addSubview(startButton)
        stopButton = PadButton()
        stopButton.frame = NSRect(x: px + cw + 6, y: 824, width: cw, height: 30)
        stopButton.style("■ 关机", rgb(165, 42, 42))
        stopButton.onUp = { [weak self] in self?.stopClicked() }
        content.addSubview(stopButton)
        shotButton = PadButton()
        shotButton.frame = NSRect(x: px + (cw + 6) * 2, y: 824, width: cw, height: 30)
        shotButton.style("截屏 PNG", rgb(37, 99, 235))
        shotButton.onUp = { [weak self] in self?.saveScreenshotClicked() }
        content.addSubview(shotButton)

        // 固件 BIN
        firmwareLabel = makeLabel("固件：内置模拟系统", x: px, y: 796, w: pw - 100, h: 22,
                                  font: smallMono, color: rgb(220, 228, 240))
        content.addSubview(firmwareLabel)
        chooseBinButton = PadButton()
        chooseBinButton.frame = NSRect(x: px + pw - 96, y: 793, width: 96, height: 25)
        chooseBinButton.style("选择 BIN…", rgb(75, 85, 99), fontSize: 10.5)
        chooseBinButton.onUp = { [weak self] in self?.chooseBINClicked() }
        content.addSubview(chooseBinButton)

        // 启动模式
        content.addSubview(makeLabel("启动模式", x: px, y: 766, w: 64, h: 22,
                                     font: NSFont.systemFont(ofSize: 11), color: rgb(203, 213, 225)))
        modePopup = NSPopUpButton(frame: NSRect(x: px + 66, y: 762, width: pw - 66, height: 28), pullsDown: false)
        modePopup.addItems(withTitles: BootMode.allCases.map { $0.title })
        modePopup.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        modePopup.target = self
        modePopup.action = #selector(modeChanged)
        content.addSubview(modePopup)

        content.addSubview(makeLabel("手把按键（按住/松开 = KeyPress/Release；档位 ± 在右手）",
                                     x: px, y: 732, w: pw, h: 18, font: sectionFont, color: sectionColor))

        let colW = (pw - 12) / 3
        let rowH: CGFloat = 34
        let rowGap: CGFloat = 5
        func pad(_ title: String, color: NSColor, row: Int, col: Int, key: Int? = nil,
                 onDown: (() -> Void)? = nil, onUp: (() -> Void)? = nil) -> PadButton {
            let b = PadButton()
            b.frame = NSRect(x: px + CGFloat(col) * (colW + 6),
                             y: 680 - CGFloat(row) * (rowH + rowGap), width: colW, height: rowH)
            b.style(title, color)
            if let key = key {
                b.toolTip = String(format: "QKey 0x%x", key)
                b.onDown = { [weak self] in self?.injectKeyDown(key) }
                b.onUp = { [weak self] in self?.injectKeyUp(key) }
            } else {
                b.onDown = onDown
                b.onUp = onUp
            }
            content.addSubview(b)
            return b
        }
        _ = pad("定速巡航", color: rgb(37, 99, 235), row: 0, col: 0, key: KEY_CRUISE)
        _ = pad("▲ 上", color: rgb(51, 65, 85), row: 0, col: 1, key: KEY_UP)
        _ = pad("＊ 自定义", color: rgb(109, 40, 217), row: 0, col: 2, key: KEY_CUSTOM)
        _ = pad("BACK 返回", color: rgb(71, 85, 105), row: 1, col: 0, key: KEY_BACK)
        _ = pad("SET 确认", color: rgb(21, 128, 61), row: 1, col: 2, key: KEY_SET)
        _ = pad("▼ 下", color: rgb(51, 65, 85), row: 2, col: 1, key: KEY_DOWN)
        _ = pad("← 转向", color: rgb(180, 83, 9), row: 3, col: 0, key: KEY_TURN_L)
        _ = pad("喇叭", color: rgb(194, 65, 12), row: 3, col: 1, key: KEY_FN)
        _ = pad("→ 转向", color: rgb(180, 83, 9), row: 3, col: 2, key: KEY_TURN_R)
        gearUpButton = pad("档位 +（右）", color: rgb(13, 148, 136), row: 4, col: 0, onDown: { [weak self] in self?.gearStep(+1) }, onUp: {})
        gearDownButton = pad("档位 −（右）", color: rgb(2, 132, 199), row: 4, col: 1, onDown: { [weak self] in self?.gearDownPress() }, onUp: { [weak self] in self?.gearDownRelease() })
        _ = pad("灯光", color: rgb(161, 98, 7), row: 4, col: 2, key: KEY_LIGHT)
        _ = pad("电源", color: rgb(185, 28, 28), row: 5, col: 0, key: KEY_PWR)
        _ = pad("Logo", color: rgb(15, 118, 110), row: 5, col: 1, key: KEY_LOGO)
        let otaBtn = pad("OTA 组合", color: rgb(126, 34, 206), row: 5, col: 2, onDown: {}, onUp: { [weak self] in self?.otaComboClicked() })
        _ = otaBtn

        gearStatusLabel = makeLabel("当前档位：街道 D", x: px, y: 452, w: pw, h: 24,
                                    font: NSFont.systemFont(ofSize: 14, weight: .bold), color: rgb(94, 234, 212))
        content.addSubview(gearStatusLabel)
        gearHintLabel = makeLabel("顺序 A → 经济 → 街道 → 运动；长按「档位 −」2.5 秒 = 倒车 R，松手恢复原档位",
                                  x: px, y: 430, w: pw, h: 18,
                                  font: NSFont.systemFont(ofSize: 9.5), color: rgb(148, 163, 184))
        content.addSubview(gearHintLabel)

        // 油门转把
        throttleLabel = makeLabel("油门转把（霍尔 → 控制器 → MCU → 仪表）：0%",
                                  x: px, y: 404, w: pw - 74, h: 18,
                                  font: NSFont.systemFont(ofSize: 11, weight: .semibold), color: rgb(253, 224, 71))
        content.addSubview(throttleLabel)
        brakeButton = PadButton()
        brakeButton.frame = NSRect(x: px + pw - 68, y: 400, width: 68, height: 24)
        brakeButton.style("刹车", rgb(100, 116, 139), fontSize: 10.5)
        brakeButton.onDown = { [weak self] in self?.setBrake(true) }
        brakeButton.onUp = { [weak self] in self?.setBrake(false) }
        content.addSubview(brakeButton)
        throttleSlider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: self, action: #selector(throttleChanged))
        throttleSlider.frame = NSRect(x: px, y: 378, width: pw, height: 22)
        throttleSlider.isContinuous = true
        throttleSlider.focusRingType = .none
        content.addSubview(throttleSlider)
        throttleReadout = makeLabel("油门 0% → 目标 0 km/h · 0 W", x: px, y: 356, w: pw, h: 18,
                                    font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
                                    color: rgb(253, 186, 116))
        content.addSubview(throttleReadout)

        func sliderRow(_ title: String, y: CGFloat, min: Double, max: Double, value: Double,
                       action: Selector) -> (NSTextField, NSSlider) {
            let lab = makeLabel(title, x: px, y: y, w: pw, h: 17,
                                font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
                                color: rgb(226, 232, 240))
            content.addSubview(lab)
            let sl = NSSlider(value: value, minValue: min, maxValue: max, target: self, action: action)
            sl.frame = NSRect(x: px, y: y - 23, width: pw, height: 20)
            sl.isContinuous = true
            sl.focusRingType = .none
            content.addSubview(sl)
            return (lab, sl)
        }
        (batteryLabel, batterySlider) = sliderRow("电量 76 %", y: 330, min: 0, max: 100, value: 76,
                                                  action: #selector(batteryChanged))
        (rangeLabel, rangeSlider) = sliderRow("续航 128 km", y: 284, min: 0, max: 300, value: 128,
                                              action: #selector(rangeChanged))

        let lampDefs: [(String, String, NSColor, () -> Void)] = [
            ("high_beam", "远光", rgb(202, 138, 4), { [weak self] in self?.toggleHighBeam() }),
            ("hazard", "双闪", rgb(220, 38, 38), { [weak self] in self?.toggleHazard() }),
            ("turn_left", "左转向", rgb(217, 119, 6), { [weak self] in self?.toggleTurnLeft() }),
            ("turn_right", "右转向", rgb(217, 119, 6), { [weak self] in self?.toggleTurnRight() }),
        ]
        let lw = (pw - 18) / 4
        for (i, def) in lampDefs.enumerated() {
            let b = PadButton()
            b.frame = NSRect(x: px + CGFloat(i) * (lw + 6), y: 214, width: lw, height: 28)
            b.style(def.1, def.2, fontSize: 10.5)
            b.onUp = def.3
            content.addSubview(b)
            lampButtons[def.0] = b
        }
        refreshLampButtons()

        // 快速场景
        let quickTitles = ["静止", "城市 25", "高速 80", "低电量"]
        let qw = (pw - 18) / 4
        for (i, t) in quickTitles.enumerated() {
            let b = PadButton()
            b.frame = NSRect(x: px + CGFloat(i) * (qw + 6), y: 176, width: qw, height: 28)
            b.style(t, rgb(51, 65, 85), fontSize: 10.5)
            b.onUp = { [weak self] in self?.applyQuickScenario(t) }
            content.addSubview(b)
        }

        content.addSubview(makeLabel("自定义 QKey", x: px, y: 140, w: 84, h: 22,
                                     font: NSFont.systemFont(ofSize: 10), color: rgb(148, 163, 184)))
        customKeyField = NSTextField(string: "1100238")
        customKeyField.frame = NSRect(x: px + 86, y: 140, width: 150, height: 22)
        customKeyField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        customKeyField.focusRingType = .none
        content.addSubview(customKeyField)
        let sendCustom = PadButton()
        sendCustom.frame = NSRect(x: px + 242, y: 137, width: pw - 242, height: 26)
        sendCustom.style("发送", rgb(37, 99, 235), fontSize: 10.5)
        sendCustom.onUp = { [weak self] in self?.sendCustomKeyClicked() }
        content.addSubview(sendCustom)

        content.addSubview(makeLabel("按键 = QKey 注入；油门/刹车写入 /tmp/sp/cfcp_state，由 CFCP 行为桩模拟控制器加速后经 MCU 帧送到仪表。",
                                     x: px, y: 96, w: pw, h: 34,
                                     font: NSFont.systemFont(ofSize: 9.5), color: rgb(100, 116, 139)))

        refreshGearUI()
        refreshThrottleReadout()
        win.onKey = { [weak self] name in self?.sendMonitorKey(name, label: name) }
        self.window = win
        win.center()
        win.level = .normal
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            win.orderFrontRegardless()
        }
    }

}
