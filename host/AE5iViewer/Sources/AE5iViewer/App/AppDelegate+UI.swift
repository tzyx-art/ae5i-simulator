import AppKit
import Foundation

// 瓷白毛玻璃主界面：左列 = 顶栏 + 仪表/遥测画面 + 状态胶囊 + 深色玻璃日志；
// 右列 = 可滚动控制面板（固件与运行 / 左手按键 / 右手与油门 / 插件触发器）。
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
                            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        win.title = SimPaths.isFullSimMode ? "AE5i 完全仿真模拟器" : "AE5i 模拟器"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        if #available(macOS 11.0, *) { win.titlebarSeparatorStyle = .none }
        win.appearance = NSAppearance(named: .aqua)
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.backgroundColor = rgb(228, 231, 240)
        win.delegate = self

        let content = AmbientBackgroundView(frame: NSRect(x: 0, y: 0, width: WINDOW_W, height: WINDOW_H))
        win.contentView = content

        // 系统红绿灯挂在 28pt 高的 NSTitlebarView 里，fullSizeContentView 下会骑在顶栏卡片上沿；
        // 隐藏它们，改由顶栏左侧专用区里自绘的三颗玻璃圆点承担窗口控制。
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            win.standardWindowButton(type)?.isHidden = true
        }

        // ================= 顶栏：品牌 + 页签 + 运行方式 =================
        let header = GlassCard(frame: NSRect(x: 16, y: 832, width: 1024, height: 56),
                               radius: 28, tint: NSColor(calibratedWhite: 1, alpha: 0.28))
        let hc = header.contentView

        let lights = TrafficLightsView(frame: NSRect(x: 0, y: 0, width: 80, height: 56))
        trafficLights = lights
        hc.addSubview(lights)
        let gutterLine = NSView(frame: NSRect(x: 79.5, y: 14, width: 1, height: 28))
        gutterLine.wantsLayer = true
        gutterLine.layer?.backgroundColor = NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.20, alpha: 0.09).cgColor
        hc.addSubview(gutterLine)

        let logo = LogoView(frame: NSRect(x: 98, y: 11, width: 34, height: 34))
        hc.addSubview(logo)
        titleLabel = glassLabel(SimPaths.isFullSimMode ? "AE5i 完全仿真" : "AE5i 模拟器", x: 142, y: 27, w: 190, h: 20,
                                font: glassFont(16, .bold, rounded: true), color: GlassColor.ink)
        hc.addSubview(titleLabel)
        hc.addSubview(glassLabel(SimPaths.isFullSimMode ? "内置原厂固件 · 10950 真刷机回滚台架" : "高保真电摩仪表模拟器 · 硬件可插拔",
                                 x: 142, y: 11, w: 200, h: 14,
                                 font: glassFont(9.8, .medium), color: GlassColor.muted))

        tabControl = GlassTabBar(frame: NSRect(x: 336, y: 9, width: 352, height: 38), tabs: [
            GlassTabBar.Tab(title: "仪表", symbol: "gauge.with.dots.needle.67percent"),
            GlassTabBar.Tab(title: "控制器", symbol: "slider.horizontal.3"),
            GlassTabBar.Tab(title: "电池", symbol: "battery.75"),
        ])
        tabControl.selectedIndex = 0
        tabControl.onSelect = { [weak self] idx in
            self?.tabControl.selectedIndex = idx
            self?.tabChanged()
        }
        hc.addSubview(tabControl)

        let headerChip = StatusChipView(
            title: SimPaths.isFullSimMode ? "完全仿真 · 10950/10086 真刷机闭环" : "纯固件运行 · 串口 ttyAMA2 控制",
            dotColor: GlassColor.green
        )
        headerChip.frame = NSRect(x: 1024 - 16 - 262, y: 14, width: 262, height: 28)
        hc.addSubview(headerChip)
        content.addSubview(header)

        // ================= 主画面：1024×600 仪表 / VCU / 电池 =================
        let screenRect = NSRect(x: SCREEN_X, y: SCREEN_Y, width: CGFloat(W), height: CGFloat(H))
        screenBackdrop = ScreenBackdropView(frame: screenRect)
        content.addSubview(screenBackdrop)
        imageView = NSImageView(frame: screenRect)
        imageView.imageScaling = .scaleNone
        imageView.imageFrameStyle = .none
        imageView.wantsLayer = true
        imageView.layer?.backgroundColor = NSColor.clear.cgColor
        imageView.layer?.cornerRadius = 22
        imageView.layer?.masksToBounds = true
        imageView.layer?.borderWidth = 1.5
        imageView.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.55).cgColor
        content.addSubview(imageView)

        vcuView = VcuDashboardView(frame: screenRect)
        vcuView.isHidden = true
        vcuView.onConfigChange = { [weak self] delta in self?.controllerConfigChanged(delta) }
        content.addSubview(vcuView)

        batteryView = BatteryDashboardView(frame: screenRect)
        batteryView.isHidden = true
        batteryView.onConfigChange = { [weak self] cfg in self?.batteryConfigChanged(cfg) }
        content.addSubview(batteryView)

        loadingLabel = NSTextField(labelWithString: "纯模拟器已就绪\n请先点击「选择固件…」载入 GEMINI 固件，再点击「开机」")
        loadingLabel.frame = NSRect(x: SCREEN_X, y: SCREEN_Y + 244, width: CGFloat(W), height: 96)
        loadingLabel.alignment = .center
        loadingLabel.font = glassFont(20, .semibold)
        loadingLabel.textColor = NSColor(calibratedWhite: 1, alpha: 0.92)
        loadingLabel.maximumNumberOfLines = 2
        loadingLabel.drawsBackground = false
        loadingLabel.isBezeled = false
        loadingLabel.isEditable = false
        loadingLabel.isSelectable = false
        content.addSubview(loadingLabel)

        deadBanner = NSTextField(labelWithString: "Launcher 已退出（真实固件模式下复现固件自身缺陷）— 画面停在最后一帧")
        deadBanner.frame = NSRect(x: SCREEN_X + 12, y: SCREEN_Y + CGFloat(H) - 48, width: CGFloat(W) - 24, height: 36)
        deadBanner.alignment = .center
        deadBanner.font = glassFont(12.5, .semibold)
        deadBanner.textColor = NSColor(calibratedWhite: 1, alpha: 0.96)
        deadBanner.drawsBackground = true
        deadBanner.backgroundColor = rgb(205, 56, 50).withAlphaComponent(0.92)
        deadBanner.wantsLayer = true
        deadBanner.layer?.cornerRadius = 12
        deadBanner.layer?.masksToBounds = true
        deadBanner.layer?.borderWidth = 1
        deadBanner.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.25).cgColor
        deadBanner.isBezeled = false
        deadBanner.isEditable = false
        deadBanner.isSelectable = false
        deadBanner.isHidden = true
        content.addSubview(deadBanner)

        // ================= 画面下方状态胶囊 =================
        let statusCard = GlassCard(frame: NSRect(x: 16, y: 780, width: 1024, height: 48),
                                   radius: 24, tint: NSColor(calibratedWhite: 1, alpha: 0.28))
        let sc = statusCard.contentView
        let statusDot = DotView(color: GlassColor.coral)
        statusDot.frame = NSRect(x: 16, y: 21, width: 8, height: 8)
        sc.addSubview(statusDot)
        statusLabel = glassLabel("先选择固件，再点击「开机」。", x: 32, y: 26, w: 976, h: 16,
                                 font: glassFont(10.8, .medium), color: GlassColor.ink)
        sc.addSubview(statusLabel)
        connLabel = glassLabel("控制通道：未连接", x: 32, y: 8, w: 560, h: 14,
                               font: glassMono(9.2, .medium), color: GlassColor.amber, align: .left)
        sc.addSubview(connLabel)
        modeLabel = glassLabel("模式：—", x: 640, y: 8, w: 368, h: 14,
                               font: glassMono(9.2, .medium), color: GlassColor.teal, align: .right)
        sc.addSubview(modeLabel)
        content.addSubview(statusCard)

        // ================= 底部深色玻璃控制台 =================
        let consoleCard = GlassCard(frame: NSRect(x: 16, y: 16, width: 1024, height: 150),
                                    radius: GlassMetric.cardRadius, tint: nil, style: .dark)
        let cc = consoleCard.contentView
        let termGlyph = GlyphView(symbol: "terminal.fill", tint: NSColor(calibratedWhite: 1, alpha: 0.55), pointSize: 11)
        termGlyph.frame = NSRect(x: 18, y: 112, width: 16, height: 16)
        cc.addSubview(termGlyph)
        cc.addSubview(glassLabel("运行日志", x: 40, y: 112, w: 120, h: 16,
                                 font: glassFont(11.5, .semibold), color: NSColor(calibratedWhite: 1, alpha: 0.90)))
        cc.addSubview(glassLabel("串口控制 · 滚轮查看历史 · 固件自带服务（如 22 端口 sshd / OTA）由固件自身用户态决定",
                                 x: 300, y: 113, w: 708, h: 14,
                                 font: glassFont(9.2, .regular), color: NSColor(calibratedWhite: 1, alpha: 0.38), align: .right))
        let chLine = NSView(frame: NSRect(x: 16, y: 102, width: 992, height: 1))
        chLine.wantsLayer = true
        chLine.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor
        cc.addSubview(chLine)
        let consoleFrame = NSRect(x: 16, y: 8, width: 992, height: 86)
        let cscroll = ConsoleScrollView(frame: consoleFrame)
        cscroll.drawsBackground = false
        cscroll.hasVerticalScroller = true
        cscroll.hasHorizontalScroller = false
        cscroll.autohidesScrollers = true
        cscroll.scrollerStyle = .overlay
        cscroll.borderType = .noBorder
        cscroll.autoresizingMask = [.width, .height]
        cscroll.contentView.drawsBackground = false
        let ctv = ConsoleTextView(frame: NSRect(x: 0, y: 0, width: 992, height: 86))
        ctv.isEditable = false
        ctv.isSelectable = true
        ctv.isRichText = false
        ctv.importsGraphics = false
        ctv.drawsBackground = false
        ctv.textColor = NSColor(calibratedWhite: 1, alpha: 0.82)
        ctv.font = glassMono(10)
        ctv.textContainerInset = NSSize(width: 0, height: 2)
        ctv.isVerticallyResizable = true
        ctv.isHorizontallyResizable = false
        ctv.autoresizingMask = [.width]
        ctv.minSize = NSSize(width: 0, height: 86)
        ctv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        ctv.textContainer?.lineFragmentPadding = 0
        ctv.textContainer?.containerSize = NSSize(width: 992, height: CGFloat.greatestFiniteMagnitude)
        ctv.textContainer?.widthTracksTextView = true
        ctv.isAutomaticQuoteSubstitutionEnabled = false
        ctv.isAutomaticDashSubstitutionEnabled = false
        ctv.isAutomaticTextReplacementEnabled = false
        ctv.isContinuousSpellCheckingEnabled = false
        ctv.isGrammarCheckingEnabled = false
        ctv.isAutomaticSpellingCorrectionEnabled = false
        cscroll.documentView = ctv
        cc.addSubview(cscroll)
        consoleScrollView = cscroll
        consoleTextView = ctv
        lastConsoleText = ""
        content.addSubview(consoleCard)

        // ================= 右侧可滚动控制面板 =================
        let scroll = NSScrollView(frame: NSRect(x: SIDEBAR_X, y: SIDEBAR_Y, width: SIDEBAR_W, height: SIDEBAR_H))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: SIDEBAR_W, height: SIDEBAR_H))
        var cursor: CGFloat = 0
        let cardW: CGFloat = 400
        let gap: CGFloat = 6
        let pad: CGFloat = 14
        let innerW = cardW - pad * 2

        func addCard(height: CGFloat) -> (GlassCard, NSView) {
            let card = GlassCard(frame: NSRect(x: 0, y: cursor, width: cardW, height: height),
                                 radius: GlassMetric.cardRadius,
                                 tint: NSColor(calibratedWhite: 1, alpha: 0.28))
            doc.addSubview(card)
            cursor += height + gap
            return (card, card.contentView)
        }

        func addHeader(_ cv: NSView, title: String, symbol: String, tint: NSColor,
                       right: String = "", height: CGFloat) {
            let tile = IconTileView(symbol: symbol, tint: tint, pointSize: 10.5)
            tile.frame = NSRect(x: pad, y: height - 12 - 22, width: 22, height: 22)
            cv.addSubview(tile)
            cv.addSubview(glassLabel(title, x: pad + 30, y: height - 12 - 18, w: 190, h: 17,
                                     font: glassFont(12.5, .semibold), color: GlassColor.ink))
            if !right.isEmpty {
                cv.addSubview(glassLabel(right, x: cardW - pad - 170, y: height - 12 - 17, w: 170, h: 14,
                                         font: glassFont(9.4, .medium), color: GlassColor.muted, align: .right))
            }
        }

        func padButton(in cv: NSView, title: String, symbol: String, accent: NSColor,
                       x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, fontSize: CGFloat = 9.4) -> PadButton {
            let b = PadButton(title: title, symbol: symbol, accent: accent, fontSize: fontSize)
            b.frame = NSRect(x: x, y: y, width: w, height: h)
            cv.addSubview(b)
            return b
        }
        func qkeyButton(in cv: NSView, title: String, symbol: String, accent: NSColor,
                        x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, key: Int,
                        fontSize: CGFloat = 9.4) -> PadButton {
            let b = padButton(in: cv, title: title, symbol: symbol, accent: accent,
                              x: x, y: y, w: w, h: h, fontSize: fontSize)
            b.toolTip = String(format: "QKey 0x%x（按下 / 松开）", key)
            b.onDown = { [weak self] in self?.injectKeyDown(key) }
            b.onUp = { [weak self] in self?.injectKeyUp(key) }
            return b
        }

        // ---- 卡片 1：固件与运行 ----
        do {
            let h: CGFloat = SimPaths.isFullSimMode ? 174 : 156
            let (_, cv) = addCard(height: h)
            addHeader(cv, title: "固件与运行", symbol: "memorychip", tint: GlassColor.blue,
                      right: SimPaths.isFullSimMode ? "完全仿真 · 内置原厂" : "GEMINI 固件", height: h)

            let wellY: CGFloat = SimPaths.isFullSimMode ? 100 : 82
            let firmwareWell = GlassWell(frame: NSRect(x: 12, y: wellY, width: 376, height: 34))
            firmwareWell.radius = 12
            cv.addSubview(firmwareWell)
            let docGlyph = GlyphView(symbol: "doc.text", tint: GlassColor.blue, pointSize: 10)
            docGlyph.frame = NSRect(x: 10, y: 9, width: 16, height: 16)
            firmwareWell.addSubview(docGlyph)
            firmwareLabel = glassLabel(SimPaths.isFullSimMode ? "出厂原厂 · 初始化中…" : "固件：未选择", x: 30, y: 9, w: 242, h: 16,
                                       font: glassMono(9.4, .medium), color: GlassColor.ink2)
            firmwareLabel.lineBreakMode = .byTruncatingMiddle
            firmwareWell.addSubview(firmwareLabel)

            if SimPaths.isFullSimMode {
                let reset = ClosureButton(title: "恢复出厂", symbol: "arrow.counterclockwise", kind: .secondary, fontSize: 10.5) { [weak self] in
                    self?.factoryResetClicked()
                }
                reset.frame = NSRect(x: 277, y: 4, width: 94, height: 26)
                reset.toolTip = "将激活固件重置为内置官方 SW.1.01.15 并清空持久化 userdata"
                factoryResetButton = reset
                firmwareWell.addSubview(reset)
            } else {
                let choose = ClosureButton(title: "选择", symbol: "folder", kind: .secondary, fontSize: 11) { [weak self] in
                    self?.chooseFirmwareClicked()
                }
                choose.frame = NSRect(x: 283, y: 4, width: 88, height: 26)
                choose.toolTip = "选择并校验 GEMINI 固件 BIN（GEMINI 头 / 分区边界 / 大小）"
                chooseBinButton = choose
                firmwareWell.addSubview(choose)
            }

            let ip = FullSimFlashStore.localLANIPv4()
            let off = Int(ProcessInfo.processInfo.environment["AE5I_FWD_OFFSET"] ?? "") ?? 0
            lanInfoLabel = glassLabel("手机直连：\(ip):\(10950 + off) (OTA) · \(10086 + off) (P2P) · \(18080 + off)",
                                      x: pad, y: 74, w: innerW, h: 16,
                                      font: glassMono(9.2, .medium), color: GlassColor.blue)
            cv.addSubview(lanInfoLabel!)

            cv.addSubview(glassLabel("模拟平台", x: pad, y: 53, w: 70, h: 16,
                                     font: glassFont(11, .medium), color: GlassColor.ink2))
            cv.addSubview(glassLabel(SimPaths.isFullSimMode ? "AE5i · 9p 持久化 Flash · 虚拟 Bootloader" : "AE5i · Cortex-A9 单核 1 GHz · 固件直跑",
                                     x: 84, y: 53, w: 304, h: 16,
                                     font: glassFont(10.5, .medium), color: GlassColor.ink3))

            let btnH: CGFloat = 30
            let btnW = (innerW - 16) / 3
            let by: CGFloat = 10
            let start = ClosureButton(title: "开机", symbol: "power", kind: .primary, fontSize: 12) { [weak self] in
                self?.startClicked()
            }
            start.frame = NSRect(x: pad, y: by, width: btnW, height: btnH)
            startButton = start
            cv.addSubview(start)

            let stop = ClosureButton(title: "关机", symbol: "stop.fill", kind: .secondary, fontSize: 12) { [weak self] in
                self?.stopClicked()
            }
            stop.frame = NSRect(x: pad + btnW + 8, y: by, width: btnW, height: btnH)
            stopButton = stop
            cv.addSubview(stop)

            let shot = ClosureButton(title: "截屏", symbol: "camera.fill", kind: .secondary, fontSize: 12) { [weak self] in
                self?.saveScreenshotClicked()
            }
            shot.frame = NSRect(x: pad + (btnW + 8) * 2, y: by, width: btnW, height: btnH)
            shotButton = shot
            cv.addSubview(shot)
        }

        // ---- 卡片 2：左手按键 ----
        do {
            let cardH: CGFloat = 236
            let (_, cv) = addCard(height: cardH)
            addHeader(cv, title: "左手按键", symbol: "square.grid.2x2.fill", tint: GlassColor.slate,
                      right: "13 键 · 含左刹车", height: cardH)
            let g: CGFloat = 8
            let colW = (innerW - g * 3) / 4
            let rowH: CGFloat = 40
            let rowGap: CGFloat = 8
            let topRowY = cardH - 12 - 22 - 8 - rowH
            func ry(_ row: Int) -> CGFloat { topRowY - CGFloat(row) * (rowH + rowGap) }

            _ = qkeyButton(in: cv, title: "上", symbol: "arrow.up", accent: GlassColor.slate,
                           x: pad, y: ry(0), w: colW, h: rowH, key: KEY_UP, fontSize: 9.8)
            _ = qkeyButton(in: cv, title: "下", symbol: "arrow.down", accent: GlassColor.slate,
                           x: pad + (colW + g), y: ry(0), w: colW, h: rowH, key: KEY_DOWN, fontSize: 9.8)
            let backBtn = padButton(in: cv, title: "返回", symbol: "arrow.uturn.backward", accent: GlassColor.slate,
                                    x: pad + (colW + g) * 2, y: ry(0), w: colW, h: rowH, fontSize: 9.8)
            backBtn.toolTip = "短按返回；长按 ≥1s 并保持进入倒车 R 档（松手恢复）"
            backBtn.onDown = { [weak self] in self?.backKeyPress() }
            backBtn.onUp = { [weak self] in self?.backKeyRelease() }
            _ = qkeyButton(in: cv, title: "SET", symbol: "checkmark", accent: GlassColor.teal,
                           x: pad + (colW + g) * 3, y: ry(0), w: colW, h: rowH, key: KEY_SET, fontSize: 9.8)

            lampButtons["high_beam"] = padButton(in: cv, title: "远光", symbol: "light.max",
                                                 accent: GlassColor.amber, x: pad, y: ry(1), w: colW, h: rowH)
            lampButtons["high_beam"]?.onUp = { [weak self] in self?.toggleHighBeam() }
            lampButtons["low_beam"] = padButton(in: cv, title: "近光", symbol: "light.min",
                                                accent: GlassColor.amber, x: pad + (colW + g), y: ry(1), w: colW, h: rowH)
            lampButtons["low_beam"]?.onUp = { [weak self] in self?.toggleLowBeam() }
            let cruise = padButton(in: cv, title: "定速巡航", symbol: "speedometer", accent: GlassColor.blue,
                                   x: pad + (colW + g) * 2, y: ry(1), w: colW, h: rowH)
            cruise.toolTip = "物理定速开关：控制器插件保持目标车速；刹车/换挡自动解除"
            cruiseButton = cruise
            cruise.onUp = { [weak self] in self?.toggleCruise() }
            _ = qkeyButton(in: cv, title: "自定义按键", symbol: "slider.horizontal.2.square", accent: GlassColor.violet,
                           x: pad + (colW + g) * 3, y: ry(1), w: colW, h: rowH, key: KEY_CUSTOM, fontSize: 9.0)

            _ = qkeyButton(in: cv, title: "喇叭", symbol: "speaker.wave.2.fill", accent: GlassColor.slate,
                           x: pad, y: ry(2), w: colW, h: rowH, key: KEY_FN)
            lampButtons["turn_left"] = padButton(in: cv, title: "左转向灯", symbol: "arrow.turn.up.left",
                                                 accent: GlassColor.amber, x: pad + (colW + g), y: ry(2), w: colW, h: rowH)
            lampButtons["turn_left"]?.onUp = { [weak self] in self?.toggleTurnLeft() }
            lampButtons["turn_right"] = padButton(in: cv, title: "右转向灯", symbol: "arrow.turn.up.right",
                                                  accent: GlassColor.amber, x: pad + (colW + g) * 2, y: ry(2), w: colW, h: rowH)
            lampButtons["turn_right"]?.onUp = { [weak self] in self?.toggleTurnRight() }
            lampButtons["hazard"] = padButton(in: cv, title: "双闪", symbol: "exclamationmark.triangle.fill",
                                              accent: GlassColor.coral, x: pad + (colW + g) * 3, y: ry(2), w: colW, h: rowH)
            lampButtons["hazard"]?.onUp = { [weak self] in self?.toggleHazard() }

            leftBrakeButton = padButton(in: cv, title: "左刹车", symbol: "hand.raised.fill",
                                        accent: GlassColor.coral, x: pad, y: ry(3), w: innerW, h: rowH, fontSize: 11)
            leftBrakeButton.onDown = { [weak self] in self?.leftBrakeDown() }
            leftBrakeButton.onUp = { [weak self] in self?.leftBrakeUp() }
        }

        // ---- 卡片 3：右手与油门 ----
        do {
            let cardH: CGFloat = 290
            let (_, cv) = addCard(height: cardH)
            addHeader(cv, title: "右手与油门", symbol: "speedometer", tint: GlassColor.amber,
                      right: "档位 · 启动 · 刹车", height: cardH)
            let g: CGFloat = 8
            let colW = (innerW - g * 3) / 4
            let rowH: CGFloat = 40
            let topY = cardH - 12 - 22 - 6 - rowH
            let startW = colW * 2 + g

            gearUpButton = padButton(in: cv, title: "升档", symbol: "plus", accent: GlassColor.teal,
                                     x: pad, y: topY, w: colW, h: rowH, fontSize: 9.8)
            gearUpButton.onDown = { [weak self] in self?.gearUpClicked() }
            gearUpButton.onUp = {}
            gearDownButton = padButton(in: cv, title: "降档", symbol: "minus", accent: GlassColor.teal,
                                       x: pad + (colW + g), y: topY, w: colW, h: rowH, fontSize: 9.8)
            gearDownButton.onDown = { [weak self] in self?.gearDownPress() }
            gearDownButton.onUp = { [weak self] in self?.gearDownRelease() }
            let startBtn = padButton(in: cv, title: "启动 / P 档", symbol: "power", accent: GlassColor.green,
                                     x: pad + (colW + g) * 2, y: topY, w: startW, h: rowH, fontSize: 10.5)
            startBtn.toolTip = "P 档 ↔ D 档双向切换（与实车一致；挂回 P 档会自动归零油门并解除巡航）"
            startBtn.onDown = { [weak self] in self?.startOrReleasePark() }
            startBtn.onUp = {}
            startVehicleButton = startBtn

            rightBrakeButton = padButton(in: cv, title: "右刹车", symbol: "hand.raised.fill",
                                         accent: GlassColor.coral, x: pad, y: topY - rowH - 8, w: innerW, h: rowH, fontSize: 11)
            rightBrakeButton.onDown = { [weak self] in self?.rightBrakeDown() }
            rightBrakeButton.onUp = { [weak self] in self?.rightBrakeUp() }

            // 油门凹槽面板
            let throttleWell = GlassWell(frame: NSRect(x: 12, y: 70, width: 376, height: 84))
            throttleWell.radius = 16
            cv.addSubview(throttleWell)
            let boltGlyph = GlyphView(symbol: "bolt.fill", tint: GlassColor.amber, pointSize: 11.5)
            boltGlyph.frame = NSRect(x: 13, y: 58, width: 16, height: 16)
            throttleWell.addSubview(boltGlyph)
            throttleLabel = glassLabel("油门转把", x: 34, y: 59, w: 120, h: 16,
                                       font: glassFont(11.5, .semibold), color: GlassColor.ink)
            throttleWell.addSubview(throttleLabel)
            throttleWell.addSubview(glassLabel("霍尔 → 控制器 → MCU → 仪表", x: 34, y: 44, w: 220, h: 12,
                                               font: glassFont(8.8, .medium), color: GlassColor.muted))
            throttleValueLabel = glassLabel("0%", x: 286, y: 46, w: 76, h: 30,
                                            font: glassFont(22, .bold, rounded: true), color: GlassColor.ink, align: .right)
            throttleWell.addSubview(throttleValueLabel)

            throttleSlider = GlassSlider(minValue: 0, maxValue: 100, value: 0, accent: GlassColor.amber) { [weak self] _ in
                self?.throttleChanged()
            }
            throttleSlider.frame = NSRect(x: 14, y: 21, width: 348, height: 22)
            throttleSlider.onEditingChanged = { [weak self] editing in
                self?.throttleEditingChanged(editing)
            }
            throttleWell.addSubview(throttleSlider)
            throttleReadout = glassLabel("P 驻车：油门切断（按「启动」解除 P 后有效）", x: 14, y: 5, w: 348, h: 13,
                                         font: glassFont(9.2, .medium), color: GlassColor.muted)
            throttleWell.addSubview(throttleReadout)

            // 档位凹槽面板
            let gearWell = GlassWell(frame: NSRect(x: 12, y: 10, width: 376, height: 52))
            gearWell.radius = 16
            cv.addSubview(gearWell)
            gearWell.addSubview(glassAttrLabel(glassTracked("当前档位", glassFont(9.3, .semibold),
                                                            GlassColor.muted, kern: 0.5),
                                               x: 14, y: 30, w: 100, h: 13))
            gearHintLabel = glassLabel("A → E → D → S · 长按降档 2.5s = R", x: 112, y: 29, w: 250, h: 13,
                                       font: glassFont(9.2, .medium), color: GlassColor.faint, align: .right)
            gearHintLabel.toolTip = "档位顺序：A 助力 → E 经济 → D 街道 → S 运动；长按降档 2.5 秒进入倒车 R（松手恢复）"
            gearWell.addSubview(gearHintLabel)
            gearStatusLabel = glassLabel("P 驻车（按「启动」解除 P 档）", x: 14, y: 7, w: 348, h: 20,
                                         font: glassFont(14.5, .bold, rounded: true), color: GlassColor.ink)
            gearWell.addSubview(gearStatusLabel)
        }

        // ---- 卡片 4：雷达触发（BSD 左 / 右 · 远 / 近）----
        do {
            let cardH: CGFloat = 96
            let (_, cv) = addCard(height: cardH)
            addHeader(cv, title: "雷达触发（BSD）", symbol: "wave.3.left.circle.fill", tint: GlassColor.amber,
                      right: "远=黄灯 · 近=红闪", height: cardH)
            let g: CGFloat = 6
            let rowH: CGFloat = 38
            let bw = (innerW - g * 4) / 5
            let y: CGFloat = 14
            let specs: [(String, String, String, NSColor, String, Int)] = [
                ("left_far", "左 · 远", "arrow.left", GlassColor.amber, "left", 1),
                ("left_near", "左 · 近", "exclamationmark.triangle.fill", GlassColor.coral, "left", 2),
                ("right_far", "右 · 远", "arrow.right", GlassColor.amber, "right", 1),
                ("right_near", "右 · 近", "exclamationmark.triangle.fill", GlassColor.coral, "right", 2),
            ]
            for (i, sp) in specs.enumerated() {
                let btn = padButton(in: cv, title: sp.1, symbol: sp.2, accent: sp.3,
                                    x: pad + CGFloat(i) * (bw + g), y: y, w: bw, h: rowH, fontSize: 9.8)
                btn.onUp = { [weak self] in self?.setRadar(side: sp.4, level: sp.5, label: sp.1) }
                radarButtons[sp.0] = btn
            }
            let offBtn = padButton(in: cv, title: "关", symbol: "xmark", accent: GlassColor.slate,
                                   x: pad + CGFloat(4) * (bw + g), y: y, w: bw, h: rowH, fontSize: 9.8)
            offBtn.onUp = { [weak self] in self?.clearRadar() }
            radarButtons["off"] = offBtn
        }

        // ---- 卡片 4.5：故障注入（测试中文故障告警条）----
        do {
            let cardH: CGFloat = 128
            let (_, cv) = addCard(height: cardH)
            addHeader(cv, title: "故障注入（测试告警）", symbol: "exclamationmark.triangle.fill", tint: GlassColor.coral,
                      right: "fault_list / pop_up", height: cardH)
            let g: CGFloat = 6
            let rowH: CGFloat = 34
            let bw = (innerW - g * 3) / 4
            let items: [(String, String)] = [
                ("fault_mcu_uv", "MCU 欠压"),
                ("fault_throttle", "转把异常"),
                ("fault_bms_ot", "电池高温"),
                ("fault_sidestand", "边撑未收"),
                ("fault_seat", "坐垫未关"),
                ("fault_tcs", "TCS 故障"),
            ]
            for (i, it) in items.enumerated() {
                let row = i / 4
                let col = i % 4
                let y: CGFloat = (row == 0) ? 54 : 14
                let btn = padButton(in: cv, title: it.1, symbol: "bolt.trianglebadge.exclamationmark",
                                    accent: GlassColor.coral, x: pad + CGFloat(col) * (bw + g), y: y,
                                    w: bw, h: rowH, fontSize: 9.4)
                btn.onUp = { [weak self] in self?.toggleFault(it.0, label: it.1) }
                faultButtons[it.0] = btn
            }
            let chg = padButton(in: cv, title: "充电中", symbol: "bolt.fill",
                                accent: GlassColor.green, x: pad + CGFloat(2) * (bw + g), y: 14,
                                w: bw, h: rowH, fontSize: 9.6)
            chg.onUp = { [weak self] in self?.toggleCharging() }
            chargingButton = chg
            let clr = padButton(in: cv, title: "清除故障", symbol: "checkmark.circle",
                                accent: GlassColor.slate, x: pad + CGFloat(3) * (bw + g), y: 14,
                                w: bw, h: rowH, fontSize: 9.6)
            clr.onUp = { [weak self] in self?.clearFaults() }
        }

        // ---- 卡片 5：胎压传感器（TPMS 前/后轮 胎压 & 温度）----
        do {
            let cardH: CGFloat = 174
            let (_, cv) = addCard(height: cardH)
            addHeader(cv, title: "胎压传感器（TPMS）", symbol: "gauge.with.dots.needle.33percent", tint: GlassColor.teal,
                      right: "前/后轮 胎压·胎温", height: cardH)
            let onBtn = padButton(in: cv, title: "传感器在线", symbol: "antenna.radiowaves.left.and.right",
                                  accent: GlassColor.teal, x: pad, y: 108, w: 120, h: 30, fontSize: 9.8)
            onBtn.onUp = { [weak self] in self?.toggleTpms() }
            tpmsToggleButton = onBtn
            cv.addSubview(glassLabel("模拟 BLE 胎压广播（状态写入 tpms.state）", x: pad + 128, y: 115, w: innerW - 128, h: 16,
                                     font: glassFont(9.2, .medium), color: GlassColor.muted))

            // 前轮
            cv.addSubview(glassLabel("前轮", x: pad, y: 80, w: 34, h: 16, font: glassFont(10.5, .semibold), color: GlassColor.ink))
            tpmsFrontReadout = glassLabel("2.2 bar (220 kPa) · 32 °C", x: pad + 38, y: 80, w: innerW - 38, h: 16,
                                          font: glassMono(10.0, .medium), color: GlassColor.ink2, align: .right)
            cv.addSubview(tpmsFrontReadout!)
            let fP = GlassSlider(minValue: 100, maxValue: 350, value: 220, accent: GlassColor.teal) { [weak self] _ in
                self?.tpmsSlidersChanged()
            }
            fP.frame = NSRect(x: pad, y: 56, width: (innerW - 10) * 0.56, height: 20)
            cv.addSubview(fP); tpmsFrontPressureSlider = fP
            let fT = GlassSlider(minValue: -10, maxValue: 90, value: 32, accent: GlassColor.amber) { [weak self] _ in
                self?.tpmsSlidersChanged()
            }
            fT.frame = NSRect(x: pad + (innerW - 10) * 0.56 + 10, y: 56, width: (innerW - 10) * 0.44, height: 20)
            cv.addSubview(fT); tpmsFrontTempSlider = fT

            // 后轮
            cv.addSubview(glassLabel("后轮", x: pad, y: 32, w: 34, h: 16, font: glassFont(10.5, .semibold), color: GlassColor.ink))
            tpmsRearReadout = glassLabel("2.3 bar (230 kPa) · 34 °C", x: pad + 38, y: 32, w: innerW - 38, h: 16,
                                         font: glassMono(10.0, .medium), color: GlassColor.ink2, align: .right)
            cv.addSubview(tpmsRearReadout!)
            let rP = GlassSlider(minValue: 100, maxValue: 350, value: 230, accent: GlassColor.teal) { [weak self] _ in
                self?.tpmsSlidersChanged()
            }
            rP.frame = NSRect(x: pad, y: 8, width: (innerW - 10) * 0.56, height: 20)
            cv.addSubview(rP); tpmsRearPressureSlider = rP
            let rT = GlassSlider(minValue: -10, maxValue: 90, value: 34, accent: GlassColor.amber) { [weak self] _ in
                self?.tpmsSlidersChanged()
            }
            rT.frame = NSRect(x: pad + (innerW - 10) * 0.56 + 10, y: 8, width: (innerW - 10) * 0.44, height: 20)
            cv.addSubview(rT); tpmsRearTempSlider = rT
            refreshTpmsUI()
        }

        // ---- 卡片 5：插件触发器 ----
        do {
            let manifests = TriggerManifest.loadAll()
            var items: [(TriggerManifest, TriggerManifest.Trigger)] = []
            for m in manifests {
                for t in m.triggers { items.append((m, t)) }
            }
            let rows = (items.count + 1) / 2
            let cardH: CGFloat = items.isEmpty ? 100 : 96 + CGFloat(max(0, rows - 1)) * 36
            let (_, cv) = addCard(height: cardH)
            addHeader(cv, title: "插件触发器", symbol: "bolt.fill", tint: GlassColor.coral,
                      right: "manifest 动态按钮", height: cardH)
            if items.isEmpty {
                cv.addSubview(glassLabel("未发现触发器 manifest。在 guest/plugins/<id>/manifest.json 声明 triggers 后重新构建即可出现按钮。",
                                         x: pad, y: 16, w: innerW, h: 36,
                                         font: glassFont(9.8), color: GlassColor.muted, lines: 2))
            } else {
                let g: CGFloat = 8
                let bw = (innerW - g) / 2
                for (i, item) in items.enumerated() {
                    let row = i / 2
                    let col = i % 2
                    let b = ClosureButton(title: item.1.label, symbol: "bolt.fill", kind: .secondary, fontSize: 11) { [weak self] in
                        self?.sendTrigger(manifestID: item.0.id, triggerID: item.1.id,
                                          arg: item.1.arg ?? "", label: item.1.label)
                    }
                    let y = cardH - 12 - 22 - 6 - 30 - CGFloat(row) * 36
                    b.frame = NSRect(x: pad + CGFloat(col) * (bw + g), y: y, width: bw, height: 30)
                    b.toolTip = "\(item.0.title) · \(item.0.id).\(item.1.id) → 插件 on_trigger（不改 Host 即可扩展）"
                    cv.addSubview(b)
                }
                cv.addSubview(glassLabel("自定义：manifest.json 声明 triggers，插件 on_trigger 接入固件私有接口",
                                         x: pad, y: 8, w: innerW, h: 12,
                                         font: glassFont(8.8, .medium), color: GlassColor.muted))
            }
        }

        // ---- 卡片底部：插件架构说明（无卡片，融入背景）----
        do {
            let foot = glassLabel("硬件插件架构：霍尔 · 控制器 · 电池 · 温度 · ABS/TCS · TPMS · 开关 · CFCP 协议桥\n默认值位于 platform/etc/ae5i-sim/*.conf；控制器 / 电池页参数实时写入插件并热生效。",
                                  x: 6, y: cursor + 2, w: cardW - 12, h: 22,
                                  font: glassFont(9.0, .regular), color: GlassColor.muted, lines: 2)
            doc.addSubview(foot)
            cursor += 24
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
        refreshRadarButtons()
        cruiseButton?.setOn(cruiseOn)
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
            self.trafficLights?.needsDisplay = true
        }
    }

    func windowDidBecomeKey(_ notification: Notification) { trafficLights?.needsDisplay = true }
    func windowDidResignKey(_ notification: Notification) {
        trafficLights?.needsDisplay = true
        cancelHeldControlsOnFocusLoss()
    }
    func windowDidBecomeMain(_ notification: Notification) { trafficLights?.needsDisplay = true }
}
