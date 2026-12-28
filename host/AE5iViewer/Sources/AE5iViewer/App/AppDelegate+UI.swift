import AppKit
import Foundation

// Liquid Glass 主界面：左侧仪表 / VCU 双界面，右侧硬件输入 + 插件触发器；所有卡片为系统 NSGlassEffectView。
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

    func buildUI() {
        let win = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: WINDOW_W, height: WINDOW_H),
                            styleMask: [.titled, .closable, .miniaturizable],
                            backing: .buffered, defer: false)
        win.title = "AE5i 高保真模拟器"
        win.titlebarAppearsTransparent = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false
        win.backgroundColor = rgb(7, 11, 20)
        win.delegate = self

        let content = AmbientBackgroundView(frame: NSRect(x: 0, y: 0, width: WINDOW_W, height: WINDOW_H))
        win.contentView = content

        let headerFont = NSFont.systemFont(ofSize: 15, weight: .bold)
        let sectionFont = NSFont.systemFont(ofSize: 12, weight: .bold)
        let smallFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let secondary = rgb(148, 163, 184)

        // ---- 顶部 Liquid Glass 工具栏：标题 + 仪表/控制器页签 ----
        let header = GlassCard(frame: NSRect(x: 16, y: 844, width: WINDOW_W - 32, height: 44),
                               radius: 22, tint: NSColor(calibratedRed: 0.12, green: 0.26, blue: 0.48, alpha: 0.35))
        let hc = header.contentView
        titleLabel = glassLabel("AE5i 模拟器", x: 18, y: 10, w: 130, h: 24, font: headerFont, color: .white)
        hc.addSubview(titleLabel)
        hc.addSubview(glassLabel("高保真 · 硬件可插拔", x: 132, y: 13, w: 180, h: 18,
                                 font: NSFont.systemFont(ofSize: 10.5, weight: .medium), color: secondary))
        tabControl = NSSegmentedControl(labels: ["仪表", "控制器 · VCU"], trackingMode: .selectOne,
                                        target: self, action: #selector(tabChanged))
        tabControl.frame = NSRect(x: 640, y: 7, width: 236, height: 30)
        tabControl.selectedSegment = 0
        tabControl.segmentStyle = .automatic
        tabControl.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        hc.addSubview(tabControl)
        hc.addSubview(glassLabel("纯固件运行 · 控制走串口 ttyAMA2（不注入 SSH）", x: 944, y: 13, w: 486, h: 18,
                                 font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                                 color: secondary, align: .right))
        content.addSubview(header)

        // ---- 主画面：1024×600 仪表 / VCU 遥测 ----
        let screenRect = NSRect(x: SCREEN_X, y: SCREEN_Y, width: CGFloat(W), height: CGFloat(H))
        imageView = NSImageView(frame: screenRect)
        imageView.imageScaling = .scaleNone
        imageView.imageFrameStyle = .none
        imageView.wantsLayer = true
        imageView.layer?.backgroundColor = NSColor.black.cgColor
        imageView.layer?.cornerRadius = 16
        imageView.layer?.masksToBounds = true
        imageView.layer?.borderWidth = 1
        imageView.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.14).cgColor
        content.addSubview(imageView)

        vcuView = VcuDashboardView(frame: screenRect)
        vcuView.isHidden = true
        content.addSubview(vcuView)

        loadingLabel = NSTextField(labelWithString: "纯模拟器已就绪\n请先点击「选择固件…」载入 GEMINI 固件，再点击「开机」")
        loadingLabel.frame = NSRect(x: SCREEN_X, y: SCREEN_Y + 240, width: CGFloat(W), height: 100)
        loadingLabel.alignment = .center
        loadingLabel.font = NSFont.systemFont(ofSize: 22, weight: .semibold)
        loadingLabel.textColor = .white
        loadingLabel.maximumNumberOfLines = 2
        loadingLabel.drawsBackground = false
        loadingLabel.isBezeled = false
        loadingLabel.isEditable = false
        loadingLabel.isSelectable = false
        content.addSubview(loadingLabel)

        deadBanner = NSTextField(labelWithString: "Launcher 已退出（真实固件模式下复现固件自身缺陷）— 画面停在最后一帧")
        deadBanner.frame = NSRect(x: SCREEN_X, y: SCREEN_Y + CGFloat(H) - 40, width: CGFloat(W), height: 40)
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

        // ---- 画面下方状态条 ----
        let statusCard = GlassCard(frame: NSRect(x: 16, y: 782, width: 1024, height: 52),
                                   radius: 18, tint: NSColor(calibratedRed: 0.10, green: 0.18, blue: 0.32, alpha: 0.30))
        let sc = statusCard.contentView
        statusLabel = glassLabel("先选择固件，再点击「开机」。", x: 16, y: 28, w: 992, h: 18,
                                 font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
                                 color: rgb(226, 232, 240))
        sc.addSubview(statusLabel)
        connLabel = glassLabel("控制通道：未连接", x: 16, y: 8, w: 560, h: 16,
                               font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
                               color: rgb(245, 184, 88))
        sc.addSubview(connLabel)
        modeLabel = glassLabel("模式：—", x: 600, y: 8, w: 408, h: 16,
                               font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
                               color: rgb(125, 211, 252), align: .right)
        sc.addSubview(modeLabel)
        content.addSubview(statusCard)

        // ---- 底部运行日志卡片 ----
        let consoleCard = GlassCard(frame: NSRect(x: 16, y: 16, width: 1024, height: 150),
                                    radius: 20, tint: NSColor(calibratedRed: 0.08, green: 0.14, blue: 0.25, alpha: 0.32))
        let cc = consoleCard.contentView
        cc.addSubview(glassLabel("运行日志", x: 16, y: 122, w: 160, h: 16, font: sectionFont, color: rgb(203, 213, 225)))
        cc.addSubview(glassLabel("串口控制 · 固件自带服务（如 22 端口 sshd / OTA）由固件自身用户态决定", x: 420, y: 123, w: 588, h: 16,
                                 font: NSFont.systemFont(ofSize: 9.5, weight: .regular), color: secondary, align: .right))
        consoleLabel = NSTextField(labelWithString: "")
        consoleLabel.frame = NSRect(x: 16, y: 10, width: 992, height: 104)
        consoleLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        consoleLabel.textColor = rgb(160, 174, 192)
        consoleLabel.maximumNumberOfLines = 5
        consoleLabel.lineBreakMode = .byTruncatingHead
        consoleLabel.isSelectable = true
        consoleLabel.drawsBackground = false
        consoleLabel.isBezeled = false
        consoleLabel.isEditable = false
        cc.addSubview(consoleLabel)
        content.addSubview(consoleCard)

        // ---- 右侧可滚动控制面板（Liquid Glass 卡片）----
        let scroll = NSScrollView(frame: NSRect(x: SIDEBAR_X, y: SIDEBAR_Y, width: SIDEBAR_W, height: SIDEBAR_H))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        (scroll.contentView as? NSClipView)?.drawsBackground = false
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: SIDEBAR_W, height: SIDEBAR_H))
        var cursor: CGFloat = 0
        let cardW: CGFloat = 392
        let gap: CGFloat = 10

        func addCard(height: CGFloat, tint: NSColor? = nil) -> (GlassCard, NSView) {
            let card = GlassCard(frame: NSRect(x: 0, y: cursor, width: cardW, height: height),
                                 radius: 20,
                                 tint: tint ?? NSColor(calibratedRed: 0.10, green: 0.20, blue: 0.38, alpha: 0.28))
            doc.addSubview(card)
            cursor += height + gap
            return (card, card.contentView)
        }

        func padButton(in cv: NSView, title: String, color: NSColor, x: CGFloat, y: CGFloat,
                       w: CGFloat, h: CGFloat, fontSize: CGFloat = 10.8) -> PadButton {
            let b = PadButton()
            b.frame = NSRect(x: x, y: y, width: w, height: h)
            b.style(title, color, fontSize: fontSize)
            cv.addSubview(b)
            return b
        }
        func qkeyButton(in cv: NSView, title: String, color: NSColor, x: CGFloat, y: CGFloat,
                        w: CGFloat, h: CGFloat, key: Int, fontSize: CGFloat = 10.8) -> PadButton {
            let b = padButton(in: cv, title: title, color: color, x: x, y: y, w: w, h: h, fontSize: fontSize)
            b.toolTip = String(format: "QKey 0x%x（按下 / 松开）", key)
            b.onDown = { [weak self] in self?.injectKeyDown(key) }
            b.onUp = { [weak self] in self?.injectKeyUp(key) }
            return b
        }

        // ---- 卡片 1：固件与运行 ----
        do {
            let (_, cv) = addCard(height: 142)
            let h: CGFloat = 142
            cv.addSubview(glassLabel("固件与运行", x: 14, y: h - 30, w: 200, h: 18, font: sectionFont, color: rgb(226, 232, 240)))

            firmwareLabel = glassLabel("固件：未选择", x: 14, y: h - 56, w: cardW - 116, h: 18,
                                       font: smallFont, color: rgb(220, 228, 240))
            firmwareLabel.lineBreakMode = .byTruncatingMiddle
            cv.addSubview(firmwareLabel)

            let choose = ClosureButton(title: "选择固件…", fontSize: 11.5) { [weak self] in
                self?.chooseFirmwareClicked()
            }
            choose.frame = NSRect(x: cardW - 102, y: h - 62, width: 90, height: 27)
            choose.toolTip = "选择并校验 GEMINI 固件 BIN（GEMINI 头 / 分区边界 / 大小）"
            chooseBinButton = choose
            cv.addSubview(choose)

            cv.addSubview(glassLabel("启动模式", x: 14, y: h - 92, w: 60, h: 18,
                                     font: NSFont.systemFont(ofSize: 11, weight: .medium), color: rgb(203, 213, 225)))
            modePopup = NSPopUpButton(frame: NSRect(x: 76, y: h - 98, width: cardW - 90, height: 26), pullsDown: false)
            modePopup.addItems(withTitles: BootMode.allCases.map { $0.title })
            modePopup.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            modePopup.target = self
            modePopup.action = #selector(modeChanged)
            cv.addSubview(modePopup)

            let btnH: CGFloat = 30
            let btnW = (cardW - 28 - 16) / 3
            let by: CGFloat = 12
            let start = ClosureButton(title: "▶ 开机", primary: true, fontSize: 12) { [weak self] in
                self?.startClicked()
            }
            start.frame = NSRect(x: 14, y: by, width: btnW, height: btnH)
            startButton = start
            cv.addSubview(start)

            let stop = ClosureButton(title: "■ 关机", fontSize: 12) { [weak self] in
                self?.stopClicked()
            }
            stop.frame = NSRect(x: 14 + btnW + 8, y: by, width: btnW, height: btnH)
            stopButton = stop
            cv.addSubview(stop)

            let shot = ClosureButton(title: "截屏 PNG", fontSize: 12) { [weak self] in
                self?.saveScreenshotClicked()
            }
            shot.frame = NSRect(x: 14 + (btnW + 8) * 2, y: by, width: btnW, height: btnH)
            shotButton = shot
            cv.addSubview(shot)
        }

        // ---- 卡片 2：左手按键 ----
        do {
            let cardH: CGFloat = 178
            let (_, cv) = addCard(height: cardH)
            cv.addSubview(glassLabel("左手按键", x: 14, y: cardH - 30, w: 180, h: 18, font: sectionFont, color: rgb(226, 232, 240)))
            cv.addSubview(glassLabel("含左刹车 · 13 键", x: cardW - 160, y: cardH - 29, w: 146, h: 16,
                                     font: NSFont.systemFont(ofSize: 9.5), color: secondary, align: .right))
            let g: CGFloat = 5
            let colW = (cardW - 28 - g * 3) / 4
            let rowH: CGFloat = 30
            let rowGap: CGFloat = 6
            let topRowY = cardH - 38 - rowH
            func ry(_ row: Int) -> CGFloat { topRowY - CGFloat(row) * (rowH + rowGap) }

            let nav = rgb(59, 130, 246)
            let light = rgb(217, 119, 6)
            let cruise = rgb(14, 165, 233)
            let custom = rgb(124, 58, 237)
            let horn = rgb(234, 88, 12)
            let turn = rgb(202, 138, 4)
            let hazard = rgb(225, 29, 72)
            let brake = rgb(71, 85, 105)

            _ = qkeyButton(in: cv, title: "▲ 上", color: nav, x: 14, y: ry(0), w: colW, h: rowH, key: KEY_UP)
            _ = qkeyButton(in: cv, title: "▼ 下", color: nav, x: 14 + (colW + g), y: ry(0), w: colW, h: rowH, key: KEY_DOWN)
            _ = qkeyButton(in: cv, title: "返回", color: nav, x: 14 + (colW + g) * 2, y: ry(0), w: colW, h: rowH, key: KEY_BACK)
            _ = qkeyButton(in: cv, title: "SET", color: rgb(16, 185, 129), x: 14 + (colW + g) * 3, y: ry(0), w: colW, h: rowH, key: KEY_SET)

            lampButtons["high_beam"] = padButton(in: cv, title: "远光", color: light, x: 14, y: ry(1), w: colW, h: rowH)
            lampButtons["high_beam"]?.onUp = { [weak self] in self?.toggleHighBeam() }
            lampButtons["low_beam"] = padButton(in: cv, title: "近光", color: light, x: 14 + (colW + g), y: ry(1), w: colW, h: rowH)
            lampButtons["low_beam"]?.onUp = { [weak self] in self?.toggleLowBeam() }
            _ = qkeyButton(in: cv, title: "定速巡航", color: cruise, x: 14 + (colW + g) * 2, y: ry(1), w: colW, h: rowH, key: KEY_CRUISE, fontSize: 10)
            _ = qkeyButton(in: cv, title: "自定义按键", color: custom, x: 14 + (colW + g) * 3, y: ry(1), w: colW, h: rowH, key: KEY_CUSTOM, fontSize: 9.6)

            _ = qkeyButton(in: cv, title: "喇叭", color: horn, x: 14, y: ry(2), w: colW, h: rowH, key: KEY_FN)
            lampButtons["turn_left"] = padButton(in: cv, title: "左转向灯", color: turn, x: 14 + (colW + g), y: ry(2), w: colW, h: rowH)
            lampButtons["turn_left"]?.onUp = { [weak self] in self?.toggleTurnLeft() }
            lampButtons["turn_right"] = padButton(in: cv, title: "右转向灯", color: turn, x: 14 + (colW + g) * 2, y: ry(2), w: colW, h: rowH)
            lampButtons["turn_right"]?.onUp = { [weak self] in self?.toggleTurnRight() }
            lampButtons["hazard"] = padButton(in: cv, title: "双闪", color: hazard, x: 14 + (colW + g) * 3, y: ry(2), w: colW, h: rowH)
            lampButtons["hazard"]?.onUp = { [weak self] in self?.toggleHazard() }

            leftBrakeButton = padButton(in: cv, title: "左刹车", color: brake, x: 14, y: ry(3), w: cardW - 28, h: rowH, fontSize: 11.2)
            leftBrakeButton.onDown = { [weak self] in self?.leftBrakeDown() }
            leftBrakeButton.onUp = { [weak self] in self?.leftBrakeUp() }
        }

        // ---- 卡片 3：右手与油门 ----
        do {
            let cardH: CGFloat = 250
            let (_, cv) = addCard(height: cardH)
            cv.addSubview(glassLabel("右手与油门", x: 14, y: cardH - 30, w: 180, h: 18, font: sectionFont, color: rgb(226, 232, 240)))
            cv.addSubview(glassLabel("档位 · 启动 · 右刹车", x: cardW - 190, y: cardH - 29, w: 176, h: 16,
                                     font: NSFont.systemFont(ofSize: 9.5), color: secondary, align: .right))
            let g: CGFloat = 6
            let colW = (cardW - 28 - g * 3) / 4
            let rowH: CGFloat = 30

            gearUpButton = padButton(in: cv, title: "升档 ▲", color: rgb(20, 184, 166), x: 14, y: cardH - 68, w: colW, h: rowH, fontSize: 10.5)
            gearUpButton.onDown = { [weak self] in self?.gearUpClicked() }
            gearUpButton.onUp = {}
            gearDownButton = padButton(in: cv, title: "降档 ▼", color: rgb(14, 165, 233), x: 14 + (colW + g), y: cardH - 68, w: colW, h: rowH, fontSize: 10.5)
            gearDownButton.onDown = { [weak self] in self?.gearDownPress() }
            gearDownButton.onUp = { [weak self] in self?.gearDownRelease() }
            let startW = colW * 2 + g
            let startBtn = padButton(in: cv, title: "启动（解除 P 档）", color: rgb(34, 197, 94),
                                     x: 14 + (colW + g) * 2, y: cardH - 68, w: startW, h: rowH, fontSize: 10.5)
            startBtn.onDown = { [weak self] in self?.startOrReleasePark() }
            startBtn.onUp = {}

            rightBrakeButton = padButton(in: cv, title: "右刹车", color: rgb(71, 85, 105),
                                         x: 14, y: cardH - 104, w: cardW - 28, h: rowH, fontSize: 11.2)
            rightBrakeButton.onDown = { [weak self] in self?.rightBrakeDown() }
            rightBrakeButton.onUp = { [weak self] in self?.rightBrakeUp() }

            throttleLabel = glassLabel("油门转把（霍尔 → 控制器 → MCU → 仪表）：0%", x: 14, y: cardH - 132, w: cardW - 28, h: 18,
                                       font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), color: rgb(253, 224, 71))
            cv.addSubview(throttleLabel)
            throttleSlider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: self, action: #selector(throttleChanged))
            throttleSlider.frame = NSRect(x: 14, y: cardH - 158, width: cardW - 28, height: 22)
            throttleSlider.isContinuous = true
            throttleSlider.focusRingType = .none
            cv.addSubview(throttleSlider)
            throttleReadout = glassLabel("P 驻车：油门切断（按「启动」解除 P 后有效）", x: 14, y: cardH - 180, w: cardW - 28, h: 16,
                                         font: NSFont.monospacedSystemFont(ofSize: 10, weight: .medium), color: rgb(253, 186, 116))
            cv.addSubview(throttleReadout)

            gearStatusLabel = glassLabel("当前档位：P 驻车（按「启动」解除 P 档）", x: 14, y: cardH - 212, w: cardW - 28, h: 20,
                                         font: NSFont.systemFont(ofSize: 13, weight: .bold), color: rgb(94, 234, 212))
            cv.addSubview(gearStatusLabel)
            gearHintLabel = glassLabel("档位：A → E → D → S；长按降档 2.5 秒 = 倒车 R（松手恢复）", x: 14, y: cardH - 230, w: cardW - 28, h: 16,
                                       font: NSFont.systemFont(ofSize: 9.2), color: secondary)
            cv.addSubview(gearHintLabel)
        }

        // ---- 卡片 4：插件触发器（从 triggers/*.json 动态生成；用户加插件/触发器不用改 Host）----
        do {
            let manifests = TriggerManifest.loadAll()
            var items: [(TriggerManifest, TriggerManifest.Trigger)] = []
            for m in manifests {
                for t in m.triggers { items.append((m, t)) }
            }
            let rows = (items.count + 1) / 2
            let cardH: CGFloat = items.isEmpty ? 88 : 54 + CGFloat(rows) * 30 + CGFloat(max(0, rows - 1)) * 6 + 26
            let (_, cv) = addCard(height: cardH)
            cv.addSubview(glassLabel("插件触发器", x: 14, y: cardH - 30, w: 160, h: 18, font: sectionFont, color: rgb(226, 232, 240)))
            cv.addSubview(glassLabel("固件专属功能 · manifest 动态按钮", x: 150, y: cardH - 29, w: cardW - 164, h: 16,
                                     font: NSFont.systemFont(ofSize: 9.3), color: secondary, align: .right))
            if items.isEmpty {
                cv.addSubview(glassLabel("未发现触发器 manifest。在 guest/plugins/<id>/manifest.json 声明 triggers 后重新构建即可出现按钮。",
                                         x: 14, y: 14, w: cardW - 28, h: 34,
                                         font: NSFont.systemFont(ofSize: 9.8), color: secondary, lines: 2))
            } else {
                let g: CGFloat = 8
                let bw = (cardW - 28 - g) / 2
                for (i, item) in items.enumerated() {
                    let row = i / 2
                    let col = i % 2
                    let b = ClosureButton(title: item.1.label, fontSize: 11) { [weak self] in
                        self?.sendTrigger(manifestID: item.0.id, triggerID: item.1.id,
                                          arg: item.1.arg ?? "", label: item.1.label)
                    }
                    let y = cardH - 44 - CGFloat(row + 1) * 30 - CGFloat(row) * 6
                    b.frame = NSRect(x: 14 + CGFloat(col) * (bw + g), y: y, width: bw, height: 30)
                    b.toolTip = "\(item.0.title) · \(item.0.id).\(item.1.id) → 插件 on_trigger（不改 Host 即可扩展）"
                    cv.addSubview(b)
                }
                cv.addSubview(glassLabel("自定义：在 guest/plugins/<id>/manifest.json 声明 triggers，插件实现 on_trigger 接入固件私有接口",
                                         x: 14, y: 8, w: cardW - 28, h: 16,
                                         font: NSFont.systemFont(ofSize: 8.8), color: secondary))
            }
        }

        // ---- 卡片 5：插件架构与默认值说明 ----
        do {
            let cardH: CGFloat = 90
            let (_, cv) = addCard(height: cardH)
            cv.addSubview(glassLabel("硬件插件架构", x: 14, y: cardH - 30, w: 180, h: 18, font: sectionFont, color: rgb(226, 232, 240)))
            cv.addSubview(glassLabel("霍尔 · 控制器 · 电池 · 温度 · ABS/TCS · TPMS · 开关 · CFCP 协议桥\nTPMS / 温度默认值在 platform/etc/ae5i-sim/*.conf 修改（不用面板开关）。",
                                     x: 14, y: 12, w: cardW - 28, h: 40,
                                     font: NSFont.systemFont(ofSize: 9.6), color: secondary, lines: 2))
        }

        let docH = max(cursor, SIDEBAR_H)
        doc.frame = NSRect(x: 0, y: 0, width: SIDEBAR_W, height: docH)
        scroll.documentView = doc
        content.addSubview(scroll)
        sidebarScroll = scroll

        refreshGearUI()
        refreshThrottleReadout()
        refreshBrakeButtons()
        refreshLampButtons()
        refreshLaunchControls()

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
