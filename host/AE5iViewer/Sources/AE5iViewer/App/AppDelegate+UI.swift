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
        win.title = "AE5i 高保真模拟器"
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
        titleLabel = makeLabel("AE5i 高保真模拟器  ·  纯模拟器（BIN 由用户载入）",
                               x: 14, y: 832, w: CGFloat(W) - 28, h: 22,
                               font: NSFont.systemFont(ofSize: 15, weight: .bold), color: .white)
        content.addSubview(titleLabel)
        statusLabel = makeLabel("先载入固件 BIN，再选择模式并点击「开机」。",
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

        loadingLabel = NSTextField(labelWithString: "纯模拟器已就绪\n请先选择固件 BIN，再点击「开机」")
        loadingLabel.frame = NSRect(x: 0, y: IMG_Y + 240, width: CGFloat(W), height: 100)
        loadingLabel.alignment = .center
        loadingLabel.font = NSFont.systemFont(ofSize: 24, weight: .semibold)
        loadingLabel.textColor = .white
        loadingLabel.maximumNumberOfLines = 2
        content.addSubview(loadingLabel)

        deadBanner = NSTextField(labelWithString: "Launcher 已退出（真实固件模式下复现固件自身缺陷）— 画面停在最后一帧")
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
        let sectionColor = rgb(203, 213, 225)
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

        // 固件 BIN（纯模拟器：必须用户加载）
        firmwareLabel = makeLabel("固件：未选择（必须载入 BIN 后才能开机）", x: px, y: 796, w: pw - 100, h: 22,
                                  font: smallMono, color: rgb(220, 228, 240))
        content.addSubview(firmwareLabel)
        chooseBinButton = PadButton()
        chooseBinButton.frame = NSRect(x: px + pw - 96, y: 793, width: 96, height: 25)
        chooseBinButton.style("选择 BIN…", rgb(71, 85, 105), fontSize: 10.5)
        chooseBinButton.onUp = { [weak self] in self?.chooseBINClicked() }
        content.addSubview(chooseBinButton)

        // 启动模式（仅 2 种）
        content.addSubview(makeLabel("启动模式", x: px, y: 766, w: 64, h: 22,
                                     font: NSFont.systemFont(ofSize: 11), color: rgb(203, 213, 225)))
        modePopup = NSPopUpButton(frame: NSRect(x: px + 66, y: 762, width: pw - 66, height: 28), pullsDown: false)
        modePopup.addItems(withTitles: BootMode.allCases.map { $0.title })
        modePopup.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        modePopup.target = self
        modePopup.action = #selector(modeChanged)
        content.addSubview(modePopup)

        // 通用按键构造：4 列网格
        let gap: CGFloat = 6
        let colW = (pw - gap * 3) / 4
        let rowH: CGFloat = 32
        let rowGap: CGFloat = 5
        func padButton(_ title: String, color: NSColor, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                       fontSize: CGFloat = 11) -> PadButton {
            let b = PadButton()
            b.frame = NSRect(x: x, y: y, width: w, height: h)
            b.style(title, color, fontSize: fontSize)
            content.addSubview(b)
            return b
        }
        func qkeyButton(_ title: String, color: NSColor, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
                        key: Int, fontSize: CGFloat = 11) -> PadButton {
            let b = padButton(title, color: color, x: x, y: y, w: w, h: h, fontSize: fontSize)
            b.toolTip = String(format: "QKey 0x%x（按下/松开）", key)
            b.onDown = { [weak self] in self?.injectKeyDown(key) }
            b.onUp = { [weak self] in self?.injectKeyUp(key) }
            return b
        }
        func keyRect(row: Int, col: Int, span: Int = 1) -> (x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
            let w = colW * CGFloat(span) + gap * CGFloat(span - 1)
            return (px + CGFloat(col) * (colW + gap), 0, w, rowH)
        }

        // ---- 左手组（上方）----
        content.addSubview(makeLabel("左手按键（13 键，含左刹车）",
                                     x: px, y: 730, w: pw, h: 18, font: sectionFont, color: sectionColor))
        let leftColors = (
            nav: rgb(71, 85, 105), light: rgb(161, 98, 7), cruise: rgb(37, 99, 235),
            custom: rgb(109, 40, 217), horn: rgb(194, 65, 12), turn: rgb(180, 83, 9),
            hazard: rgb(190, 24, 93), brake: rgb(100, 116, 139)
        )
        // Row0: 上 下 返回 SET
        var r = 692.0
        var b: PadButton
        b = qkeyButton("▲ 上", color: leftColors.nav, x: px, y: r, w: colW, h: rowH, key: KEY_UP)
        b = qkeyButton("▼ 下", color: leftColors.nav, x: px + (colW + gap), y: r, w: colW, h: rowH, key: KEY_DOWN)
        b = qkeyButton("返回", color: leftColors.nav, x: px + (colW + gap) * 2, y: r, w: colW, h: rowH, key: KEY_BACK)
        b = qkeyButton("SET", color: rgb(21, 128, 61), x: px + (colW + gap) * 3, y: r, w: colW, h: rowH, key: KEY_SET)
        _ = b
        // Row1: 远光 近光 定速巡航 自定义按键
        r = 655.0
        lampButtons["high_beam"] = padButton("远光", color: leftColors.light, x: px, y: r, w: colW, h: rowH, fontSize: 10.5)
        lampButtons["high_beam"]?.onUp = { [weak self] in self?.toggleHighBeam() }
        lampButtons["low_beam"] = padButton("近光", color: leftColors.light, x: px + (colW + gap), y: r, w: colW, h: rowH, fontSize: 10.5)
        lampButtons["low_beam"]?.onUp = { [weak self] in self?.toggleLowBeam() }
        _ = qkeyButton("定速巡航", color: leftColors.cruise, x: px + (colW + gap) * 2, y: r, w: colW, h: rowH, key: KEY_CRUISE, fontSize: 10)
        _ = qkeyButton("自定义按键", color: leftColors.custom, x: px + (colW + gap) * 3, y: r, w: colW, h: rowH, key: KEY_CUSTOM, fontSize: 10)
        // Row2: 喇叭 左转向灯 右转向灯 双闪
        r = 618.0
        _ = qkeyButton("喇叭", color: leftColors.horn, x: px, y: r, w: colW, h: rowH, key: KEY_FN, fontSize: 10.5)
        lampButtons["turn_left"] = padButton("左转向灯", color: leftColors.turn, x: px + (colW + gap), y: r, w: colW, h: rowH, fontSize: 10.5)
        lampButtons["turn_left"]?.onUp = { [weak self] in self?.toggleTurnLeft() }
        lampButtons["turn_right"] = padButton("右转向灯", color: leftColors.turn, x: px + (colW + gap) * 2, y: r, w: colW, h: rowH, fontSize: 10.5)
        lampButtons["turn_right"]?.onUp = { [weak self] in self?.toggleTurnRight() }
        lampButtons["hazard"] = padButton("双闪", color: leftColors.hazard, x: px + (colW + gap) * 3, y: r, w: colW, h: rowH, fontSize: 10.5)
        lampButtons["hazard"]?.onUp = { [weak self] in self?.toggleHazard() }
        // Row3: 左刹车（全宽，像左手刹把）
        r = 581.0
        leftBrakeButton = padButton("左刹车", color: leftColors.brake, x: px, y: r, w: pw, h: rowH, fontSize: 11.5)
        leftBrakeButton.onDown = { [weak self] in self?.leftBrakeDown() }
        leftBrakeButton.onUp = { [weak self] in self?.leftBrakeUp() }

        // ---- 右手组（下方）----
        content.addSubview(makeLabel("右手（升档 / 降档 / 启动 / 右刹车 / 油门）",
                                     x: px, y: 545, w: pw, h: 18, font: sectionFont, color: sectionColor))
        // Row0: 升档 | 降档 | 启动（解除 P 档）跨 2 列
        r = 506.0
        gearUpButton = padButton("升档 ▲", color: rgb(13, 148, 136), x: px, y: r, w: colW, h: rowH, fontSize: 11)
        gearUpButton.onDown = { [weak self] in self?.gearUpClicked() }
        gearUpButton.onUp = {}
        gearDownButton = padButton("降档 ▼", color: rgb(2, 132, 199), x: px + (colW + gap), y: r, w: colW, h: rowH, fontSize: 11)
        gearDownButton.onDown = { [weak self] in self?.gearDownPress() }
        gearDownButton.onUp = { [weak self] in self?.gearDownRelease() }
        let startW = colW * 2 + gap
        let startBtn = padButton("启动（解除 P 档）", color: rgb(21, 128, 61),
                                 x: px + (colW + gap) * 2, y: r, w: startW, h: rowH, fontSize: 11)
        startBtn.onDown = { [weak self] in self?.startOrReleasePark() }
        startBtn.onUp = {}
        // Row1: 右刹车（全宽）
        r = 469.0
        rightBrakeButton = padButton("右刹车", color: leftColors.brake, x: px, y: r, w: pw, h: rowH, fontSize: 11.5)
        rightBrakeButton.onDown = { [weak self] in self?.rightBrakeDown() }
        rightBrakeButton.onUp = { [weak self] in self?.rightBrakeUp() }

        // 油门转把（霍尔 → 控制器 → MCU → 仪表）
        r = 433.0
        throttleLabel = makeLabel("油门转把（霍尔 → 控制器 → MCU → 仪表）：0%",
                                  x: px, y: r, w: pw, h: 18,
                                  font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), color: rgb(253, 224, 71))
        content.addSubview(throttleLabel)
        throttleSlider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: self, action: #selector(throttleChanged))
        throttleSlider.frame = NSRect(x: px, y: 407, width: pw, height: 22)
        throttleSlider.isContinuous = true
        throttleSlider.focusRingType = .none
        content.addSubview(throttleSlider)
        throttleReadout = makeLabel("P 驻车：油门切断（按「启动」解除 P 后有效）", x: px, y: 385, w: pw, h: 18,
                                    font: NSFont.monospacedSystemFont(ofSize: 10, weight: .medium),
                                    color: rgb(253, 186, 116))
        content.addSubview(throttleReadout)

        gearStatusLabel = makeLabel("当前档位：P 驻车（按「启动」解除 P 档）", x: px, y: 351, w: pw, h: 22,
                                    font: NSFont.systemFont(ofSize: 13.5, weight: .bold), color: rgb(94, 234, 212))
        content.addSubview(gearStatusLabel)
        gearHintLabel = makeLabel("档位：A → E → D → S；长按降档 2.5 秒 = 倒车 R（松手恢复）",
                                  x: px, y: 329, w: pw, h: 18,
                                  font: NSFont.systemFont(ofSize: 9.5), color: rgb(148, 163, 184))
        content.addSubview(gearHintLabel)

        // 电量 / 续航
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
        (batteryLabel, batterySlider) = sliderRow("电量 76 %", y: 296, min: 0, max: 100, value: 76,
                                                  action: #selector(batteryChanged))
        (rangeLabel, rangeSlider) = sliderRow("续航 128 km", y: 250, min: 0, max: 300, value: 128,
                                              action: #selector(rangeChanged))

        content.addSubview(makeLabel("假数据模式：油门 / 刹车 / 灯光 / 档位 / 电量 / 续航写入 /tmp/sp/cfcp_state，由 CFCP 插件模拟控制器与 MCU 上报给固件；按键统一走 QKey 注入（/tmp/sp/ae5.key）。真实固件模式：按原厂二次 open 的毒 fd 行为运行，固件自身缺陷会自然复现。",
                                     x: px, y: 96, w: pw, h: 100,
                                     font: NSFont.systemFont(ofSize: 9.5), color: rgb(120, 134, 153)))

        refreshGearUI()
        refreshThrottleReadout()
        refreshBrakeButtons()
        refreshLampButtons()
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
