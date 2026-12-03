import AppKit
import ApplicationServices
import Carbon
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate {
    private var window: NSWindow!
    private var statusItem: NSStatusItem!
    private var pauseMenuItem: NSMenuItem!
    private var targetURL: URL?
    private var targetBundleID: String?
    private var targetName = "未选择"
    private let targetLabel = NSTextField(labelWithString: "尚未选择目标应用")
    private let runningApps = NSPopUpButton()
    private let methodPopup = NSPopUpButton()
    private let dryRun = NSButton(checkboxWithTitle: "仅识别，不点击（建议第一次测试时保持勾选）", target: nil, action: nil)
    private let buttonField = NSTextField()
    private let contextField = NSTextField()
    private let statusBadge = StatusBadge(mode: .paused)
    private let accessibilityStatus = PermissionIndicator("辅助功能")
    private let recordingStatus = PermissionIndicator("屏幕录制", optionalNote: "仅辅助功能模式无需授予")
    private let stateLabel = NSTextField(wrappingLabelWithString: "已暂停")
    private let startButton = NSButton(title: "开始识别", target: nil, action: nil)
    private let stopButton = NSButton(title: "暂停", target: nil, action: nil)
    private let logView = NSTextView()
    private var logLines: [String] = []
    private let logFile = RuntimeLog()
    private var reportedLogWriteError = false
    private let detector = Detector()
    private var timer: Timer?
    private var running = false
    private var busy = false
    private var permit: RunPermit?
    private var gate = DetectionGate()
    private var observedKey: String?
    private var settingsChanges: SettingsChangeMonitor?
    private var clickCount = 0
    private var hotKey: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var sleepObserver: NSObjectProtocol?
    private var sessionObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildWindow()
        buildMenu()
        loadPreferences()
        refreshApps()
        updatePermissions()
        registerPauseHotKey()
        let center = NSWorkspace.shared.notificationCenter
        sleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(reason: "电脑即将休眠，已暂停") }
        }
        sessionObserver = center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(reason: "会话离开前台，已暂停") }
        }
        let timer = Timer(timeInterval: 0.85, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        appendLog("准备就绪。请选择 Muse，先用“仅识别”检查，再取消勾选启用点击。")
        showWindow()
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 790),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Muse Clicker · 授权点击助手"
        window.contentMinSize = NSSize(width: 720, height: 740)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        guard let content = window.contentView else { return }

        let stack = column([
            makeHeader(),
            makeTargetSection(),
            makeRulesSection(),
            makePermissionsSection(),
            makeActivitySection(),
            label("本地处理，不上传或保存截图。关闭窗口后仍在菜单栏；退出程序会停止。每次启动默认暂停。", size: 11)
        ])
        pin(stack, to: content, horizontal: 24, vertical: 16)
    }

    private func makeHeader() -> NSView {
        let title = label("Muse Clicker")
        title.font = .systemFont(ofSize: 26, weight: .semibold)
        let heading = row([title, NSView(), statusBadge])
        let subtitle = label("辅助功能可检测其他桌面的窗口。文字识别仅用于当前桌面前台且未被遮挡的窗口。", size: 12)
        return column([heading, subtitle], spacing: 6)
    }

    private func makeTargetSection() -> NSView {
        runningApps.target = self
        runningApps.action = #selector(selectRunningApplication)
        runningApps.setAccessibilityLabel("正在运行的目标应用")
        runningApps.cell?.lineBreakMode = .byTruncatingTail
        runningApps.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let choose = button("选择应用…", #selector(chooseApplication))
        let refresh = button("刷新列表", #selector(refreshApps))

        targetLabel.font = .systemFont(ofSize: 11)
        targetLabel.textColor = .secondaryLabelColor
        targetLabel.lineBreakMode = .byTruncatingMiddle
        targetLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return section("目标应用", [
            row([runningApps, refresh, choose]),
            targetLabel
        ])
    }

    private func makeRulesSection() -> NSView {
        methodPopup.addItems(withTitles: ["自动：辅助功能优先，文字识别备用", "仅辅助功能（不截图）", "仅文字识别（需要屏幕录制）"])
        methodPopup.target = self
        methodPopup.action = #selector(settingsChanged)
        methodPopup.setAccessibilityLabel("识别方式")
        dryRun.state = .on
        dryRun.target = self
        dryRun.action = #selector(settingsChanged)

        let help = label("优先始终允许 → 下拉里的始终允许 → 此任务内允许。上方按钮文字只配置最后的回退项。", size: 11)
        return section("识别规则", [
            row([label("识别方式"), methodPopup, dryRun, NSView()]),
            ruleEditor("允许按钮文字", hint: "多个写法用 | 分隔，完整匹配", field: buttonField),
            ruleEditor("电脑控制说明", hint: "多个写法用 | 分隔，至少匹配一项", field: contextField),
            help
        ])
    }

    private func ruleEditor(_ title: String, hint: String, field: NSTextField) -> NSView {
        let caption = column([label(title), label(hint, size: 11)], spacing: 2)
        caption.widthAnchor.constraint(equalToConstant: 176).isActive = true
        field.font = .systemFont(ofSize: 12)
        field.delegate = self
        field.setAccessibilityLabel(title)
        field.setAccessibilityHelp(hint)
        return row([caption, field])
    }

    private func makePermissionsSection() -> NSView {
        let ax = button("授权辅助功能", #selector(requestAccessibility))
        let screen = button("授权屏幕录制", #selector(requestScreenCapture))
        let refresh = button("刷新权限", #selector(updatePermissions))
        let options = row([ax, screen, refresh, NSView(), accessibilityStatus, recordingStatus])
        return section("权限状态", [options])
    }

    private func makeActivitySection() -> NSView {
        startButton.target = self
        startButton.action = #selector(start)
        startButton.bezelStyle = .rounded
        startButton.hasDestructiveAction = false
        stopButton.target = self
        stopButton.action = #selector(pause)
        stopButton.bezelStyle = .rounded
        stopButton.isEnabled = false
        let reset = button("恢复默认文字", #selector(resetRules))
        let shortcut = label("紧急暂停  ⌃⌥⌘P", size: 12)
        let actions = row([startButton, stopButton, reset, NSView(), shortcut])

        stateLabel.font = .systemFont(ofSize: 13, weight: .medium)
        stateLabel.textColor = .secondaryLabelColor
        stateLabel.maximumNumberOfLines = 2
        stateLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true

        let logPane = makeLogPane()
        logPane.heightAnchor.constraint(greaterThanOrEqualToConstant: 84).isActive = true
        return section("状态与日志", [actions, stateLabel, logPane])
    }

    private func makeLogPane() -> NSView {
        let surface = NSView()
        let background = roundedSurface(fill: .unemphasizedSelectedContentBackgroundColor.withAlphaComponent(0.28), radius: 8)
        pin(background, to: surface)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.isEditable = false
        logView.isSelectable = true
        logView.isRichText = false
        logView.drawsBackground = false
        logView.setAccessibilityLabel("运行日志")
        logView.font = font
        logView.textColor = .labelColor
        logView.defaultParagraphStyle = paragraph
        logView.textContainerInset = NSSize(width: 10, height: 8)
        logView.autoresizingMask = [.width]
        logView.isVerticallyResizable = true
        logView.isHorizontallyResizable = false
        logView.frame = scroll.contentView.bounds
        logView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        logView.textContainer?.widthTracksTextView = true
        scroll.documentView = logView
        pin(scroll, to: surface, horizontal: 1, vertical: 1)
        // Let the log surface absorb extra window height before stretching any of the labels or controls.
        let preferredHeight = surface.heightAnchor.constraint(equalToConstant: 84)
        preferredHeight.priority = .fittingSizeCompression
        preferredHeight.isActive = true
        return surface
    }

    private func section(_ title: String, _ views: [NSView]) -> NSView {
        let container = NSView()
        let background = roundedSurface(fill: .controlBackgroundColor, radius: 10)
        pin(background, to: container)
        let heading = label(title)
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        let body = column([heading] + views)
        pin(body, to: container, horizontal: 14, vertical: 12)
        return container
    }

    private func column(_ views: [NSView], spacing: CGFloat = 12) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = spacing
        stack.detachesHiddenViews = false
        for view in views {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func label(_ text: String, size: CGFloat = 13) -> NSTextField {
        let view = NSTextField(labelWithString: text)
        view.font = .systemFont(ofSize: size)
        if size < 13 { view.textColor = .secondaryLabelColor }
        return view
    }

    private func button(_ text: String, _ selector: Selector) -> NSButton {
        let view = NSButton(title: text, target: self, action: selector)
        view.bezelStyle = .rounded
        return view
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let view = NSStackView(views: views)
        view.orientation = .horizontal
        view.alignment = .centerY
        view.distribution = .fill
        view.spacing = 12
        return view
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "hand.tap", accessibilityDescription: "Muse Clicker")
        statusItem.button?.toolTip = "Muse Clicker · 已暂停"
        let menu = NSMenu()
        let show = NSMenuItem(title: "打开 Muse Clicker…", action: #selector(showWindow), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        pauseMenuItem = NSMenuItem(title: "暂停自动操作", action: #selector(pause), keyEquivalent: "")
        pauseMenuItem.target = self
        menu.addItem(pauseMenuItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu
        let appMenu = NSMenu()
        let root = NSMenuItem()
        appMenu.addItem(root)
        let submenu = NSMenu()
        submenu.addItem(withTitle: "关于 Muse Clicker", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        submenu.addItem(.separator())
        submenu.addItem(withTitle: "退出 Muse Clicker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        root.submenu = submenu
        NSApp.mainMenu = appMenu
    }

    @objc private func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func refreshApps() {
        runningApps.removeAllItems()
        runningApps.addItem(withTitle: "从正在运行的应用中选择…")
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.bundleURL != Bundle.main.bundleURL && $0.bundleIdentifier != nil
        }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        for app in apps {
            runningApps.addItem(withTitle: app.localizedName ?? app.bundleIdentifier ?? "应用")
            runningApps.lastItem?.representedObject = app.bundleURL
        }
    }

    @objc private func selectRunningApplication() {
        guard let url = runningApps.selectedItem?.representedObject as? URL else { return }
        selectTarget(url)
    }

    @objc private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择要检测授权提示的 Muse 应用"
        panel.beginSheetModal(for: window) { [weak self] result in
            if result == .OK, let url = panel.url { self?.selectTarget(url) }
        }
    }

    private func selectTarget(_ url: URL) {
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let bundle = Bundle(url: resolvedURL), let id = bundle.bundleIdentifier, id != Bundle.main.bundleIdentifier else {
            setState("无法选择此应用：需要有效的 .app 和 Bundle Identifier")
            return
        }
        guard resolvedURL != targetURL || id != targetBundleID else { return }
        targetURL = resolvedURL
        targetBundleID = id
        targetName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        targetLabel.stringValue = "\(targetName) · \(id) · \(resolvedURL.path)"
        settingsChanged()
    }

    private var rules: ApprovalRules {
        ApprovalRules(buttonLabels: ApprovalRules.split(buttonField.stringValue),
                      contextPhrases: ApprovalRules.split(contextField.stringValue))
    }

    @objc private func start() {
        updatePermissions()
        guard targetBundleID != nil else { setState("请先选择 Muse 应用"); return }
        guard rules.isValid else { setState("回退文字与电脑控制说明不能为空；始终允许无需填入回退文字"); return }
        guard AXIsProcessTrusted() else { setState("请点击“授权辅助功能”，在系统设置中开启权限"); return }
        guard methodPopup.indexOfSelectedItem != RecognitionMode.ocrOnly.rawValue || CGPreflightScreenCaptureAccess() else {
            setState("仅文字识别模式需要先开启屏幕录制权限"); return
        }
        permit?.cancel()
        permit = RunPermit()
        gate = DetectionGate()
        observedKey = nil
        running = true
        startButton.isEnabled = false
        stopButton.isEnabled = true
        savePreferences()
        let mode = dryRun.state == .on ? "仅识别" : "自动点击"
        setState("\(mode)已开启，等待 \(targetName) 的授权提示")
        appendLog("开始\(mode)。按 ⌃⌥⌘P 可随时暂停。")
        statusItem.button?.image = NSImage(systemSymbolName: "hand.tap.fill", accessibilityDescription: "正在检测")
        statusItem.button?.toolTip = "Muse Clicker · \(mode)中"
    }

    @objc private func pause() { stop(reason: "已暂停") }

    private func stop(reason: String) {
        permit?.cancel()
        permit = nil
        if running { appendLog(reason) }
        running = false
        gate = DetectionGate()
        observedKey = nil
        startButton.isEnabled = true
        stopButton.isEnabled = false
        statusItem?.button?.image = NSImage(systemSymbolName: "hand.tap", accessibilityDescription: "已暂停")
        statusItem?.button?.toolTip = "Muse Clicker · 已暂停"
        setState(reason)
    }

    private func tick() {
        guard running, !busy, let permit, permit.isActive(), let targetBundleID, let targetURL else { return }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).first(where: {
            $0.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == targetURL && !$0.isTerminated
        }) else {
            gate.interrupted()
            setState("等待 \(targetName) 启动（请打开所选路径的应用）")
            return
        }
        busy = true
        let currentRules = rules
        let mode = RecognitionMode(rawValue: methodPopup.indexOfSelectedItem) ?? .automatic
        let detectOnly = dryRun.state == .on
        Task { @MainActor in
            defer { busy = false }
            let target = TargetIdentity(bundleID: targetBundleID, url: targetURL)
            let result = await detector.inspect(pid: app.processIdentifier, target: target, rules: currentRules, mode: mode, permit: permit)
            guard running, permit.isActive() else { return }
            switch result {
            case .blocked(let message):
                gate.interrupted()
                if observedKey != "blocked:\(message)" {
                    appendLog(message)
                    observedKey = "blocked:\(message)"
                }
                setState(message)
            case .absent(let message, let axConfirmed):
                gate.absent(axConfirmed: axConfirmed)
                observedKey = nil
                setState(message)
            case .found(let candidate, let skipped):
                let ready = gate.observe(candidate.key, promptID: candidate.promptID)
                let location = candidate.desktopState.description
                let logKey = "\(candidate.key):\(location):\(skipped)"
                if observedKey != logKey {
                    appendLog("\(candidate.method.rawValue) · \(location) · \(candidate.plan.description)")
                    if skipped > 0 { appendLog("只处理第一个通过校验的窗口，本轮跳过其余 \(skipped) 个候选窗口") }
                    observedKey = logKey
                }
                if detectOnly {
                    setState("仅识别 · \(location) · \(candidate.plan.description)")
                } else if ready {
                    // Latch even a failed action: an AX timeout may have already performed the click.
                    gate.clicked(candidate.promptID, method: candidate.method)
                    let report = await detector.perform(candidate, rules: currentRules, permit: permit)
                    guard running, permit.isActive() else { return }
                    if let skipped = report.skippedFrame {
                        gate.skipFrame(candidate.promptID, primaryWasSent: skipped.primaryWasSent)
                        appendLog(skipped.message)
                        setState(skipped.message)
                        return
                    }
                    for line in report.logs { appendLog(line) }
                    if let error = report.error {
                        stop(reason: "已暂停：\(error)")
                    } else if let choice = report.choice {
                        clickCount += 1
                        appendLog("已发送点击：\(choice.rawValue) · \(candidate.method.rawValue) · 本次启动累计 \(clickCount) 次")
                        setState("已发送点击，等待提示消失；累计 \(clickCount) 次")
                    }
                } else {
                    setState("检测到授权提示；等待稳定或等待上次提示消失")
                }
            }
        }
    }

    @objc private func settingsChanged() {
        let current = settingsSnapshot
        guard let message = settingsChanges?.record(current, recognitionTitle: { index in
            guard index >= 0, index < methodPopup.numberOfItems else { return "未选择" }
            return methodPopup.item(at: index)?.title ?? "未选择"
        }) else { return }
        if !running { appendLog(message) }
        stop(reason: message)
        startButton.title = current.detectOnly ? "开始识别" : "开始自动点击"
        savePreferences(current)
    }

    func controlTextDidChange(_ obj: Notification) { settingsChanged() }

    @objc private func resetRules() {
        window.endEditing(for: nil)
        let defaults = ApprovalRules()
        buttonField.stringValue = defaults.buttonLabels.joined(separator: " | ")
        contextField.stringValue = defaults.contextPhrases.joined(separator: " | ")
        settingsChanged()
    }

    @objc private func requestAccessibility() {
        stop(reason: "正在设置权限，当前暂停")
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openPrivacy("Privacy_Accessibility")
    }

    @objc private func requestScreenCapture() {
        stop(reason: "正在设置权限，当前暂停")
        // User-triggered only. The loop never requests system permission.
        _ = CGRequestScreenCaptureAccess()
        openPrivacy("Privacy_ScreenCapture")
    }

    private func openPrivacy(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(url) }
    }

    @objc private func updatePermissions() {
        accessibilityStatus.update(granted: AXIsProcessTrusted())
        recordingStatus.update(granted: CGPreflightScreenCaptureAccess())
    }

    private func setState(_ value: String) {
        stateLabel.stringValue = value
        if !running {
            statusBadge.update(.paused)
        } else {
            statusBadge.update(dryRun.state == .on ? .recognizing : .clicking)
        }
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        logLines.append(line)
        if logLines.count > 160 { logLines.removeFirst(logLines.count - 160) }
        logView.string = logLines.joined(separator: "\n")
        logView.scrollToEndOfDocument(nil)
        do {
            try logFile.append(line)
            reportedLogWriteError = false
        } catch {
            if !reportedLogWriteError {
                NSLog("Muse Clicker 写入运行日志失败：%@", error.localizedDescription)
                reportedLogWriteError = true
            }
        }
    }

    private var settingsSnapshot: SettingsSnapshot {
        let target: SettingsSnapshot.Target?
        if let targetBundleID, let targetURL {
            target = SettingsSnapshot.Target(bundleID: targetBundleID, path: targetURL.path)
        } else {
            target = nil
        }
        return SettingsSnapshot(target: target, recognitionMode: methodPopup.indexOfSelectedItem,
                                detectOnly: dryRun.state == .on,
                                buttonText: buttonField.currentEditor()?.string ?? buttonField.stringValue,
                                contextText: contextField.currentEditor()?.string ?? contextField.stringValue)
    }

    private func savePreferences(_ snapshot: SettingsSnapshot? = nil) {
        let current = snapshot ?? settingsSnapshot
        let defaults = UserDefaults.standard
        defaults.set(current.target?.path, forKey: "targetPath")
        defaults.set(current.buttonText, forKey: "buttonLabels")
        defaults.set(current.contextText, forKey: "contextPhrases")
        defaults.set(current.recognitionMode, forKey: "recognitionMode")
        // Running state and automatic-click mode are deliberately not persisted.
    }

    private func loadPreferences() {
        let defaults = UserDefaults.standard
        let rules = ApprovalRules()
        buttonField.stringValue = defaults.string(forKey: "buttonLabels") ?? rules.buttonLabels.joined(separator: " | ")
        contextField.stringValue = defaults.string(forKey: "contextPhrases") ?? rules.contextPhrases.joined(separator: " | ")
        methodPopup.selectItem(at: min(2, max(0, defaults.integer(forKey: "recognitionMode"))))
        if let path = defaults.string(forKey: "targetPath"), FileManager.default.fileExists(atPath: path) {
            selectTarget(URL(fileURLWithPath: path))
        }
        settingsChanges = SettingsChangeMonitor(settingsSnapshot)
    }

    private func registerPauseHotKey() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { delegate.pause() }
            return noErr
        }, 1, &type, context, &eventHandler)
        let identifier = EventHotKeyID(signature: 0x4D434C4B, id: 1)
        let registered = RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(controlKey | optionKey | cmdKey), identifier,
                                           GetApplicationEventTarget(), 0, &hotKey)
        if installed != noErr || registered != noErr {
            appendLog("全局暂停快捷键注册失败，请用菜单栏的暂停按钮。")
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        permit?.cancel()
        timer?.invalidate()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let sessionObserver { NSWorkspace.shared.notificationCenter.removeObserver(sessionObserver) }
    }
}

@MainActor
private func pin(_ view: NSView, to parent: NSView, horizontal: CGFloat = 0, vertical: CGFloat = 0) {
    view.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(view)
    NSLayoutConstraint.activate([
        view.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: horizontal),
        view.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -horizontal),
        view.topAnchor.constraint(equalTo: parent.topAnchor, constant: vertical),
        view.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -vertical)
    ])
}

@MainActor
private func roundedSurface(fill: NSColor, radius: CGFloat, borderWidth: CGFloat = 1) -> NSBox {
    let box = NSBox()
    box.boxType = .custom
    box.titlePosition = .noTitle
    box.borderWidth = borderWidth
    box.borderColor = .separatorColor
    box.cornerRadius = radius
    box.fillColor = fill
    return box
}

@MainActor
private func makeStatusIcon() -> NSImageView {
    let icon = NSImageView()
    icon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
    icon.setAccessibilityElement(false)
    return icon
}

@MainActor
private final class StatusBadge: NSView {
    enum Mode {
        case paused, recognizing, clicking

        var appearance: (title: String, symbol: String, tint: NSColor) {
            switch self {
            case .paused: ("已暂停", "pause.fill", .secondaryLabelColor)
            case .recognizing: ("仅识别中", "eye", .systemBlue)
            case .clicking: ("自动点击已开", "hand.tap.fill", .systemOrange)
            }
        }
    }

    private let icon = makeStatusIcon()
    private let title = NSTextField(labelWithString: "")
    private let background = roundedSurface(fill: .clear, radius: 14, borderWidth: 0)
    private var mode: Mode?

    init(mode: Mode) {
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        let row = NSStackView(views: [icon, title])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        pin(background, to: self)
        pin(row, to: self, horizontal: 10, vertical: 5)
        update(mode)
    }

    required init?(coder: NSCoder) { return nil }

    func update(_ newMode: Mode) {
        guard mode != newMode else { return }
        mode = newMode
        let style = newMode.appearance
        title.stringValue = style.title
        icon.image = NSImage(systemSymbolName: style.symbol, accessibilityDescription: nil)
        icon.contentTintColor = style.tint
        background.fillColor = style.tint.withAlphaComponent(0.16)
    }
}

@MainActor
private final class PermissionIndicator: NSView {
    private let icon = makeStatusIcon()
    private let title = NSTextField(labelWithString: "")
    private let permission: String
    private let optionalNote: String?

    init(_ permission: String, optionalNote: String? = nil) {
        self.permission = permission
        self.optionalNote = optionalNote
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 11, weight: .medium)
        let row = NSStackView(views: [icon, title])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        pin(row, to: self)
    }

    required init?(coder: NSCoder) { return nil }

    func update(granted: Bool) {
        title.stringValue = "\(permission)  \(granted ? "已授权" : "未授权")"
        icon.image = NSImage(systemSymbolName: granted ? "checkmark.shield" : "exclamationmark.triangle",
                             accessibilityDescription: nil)
        icon.contentTintColor = granted ? .systemGreen : .systemOrange
        title.toolTip = granted ? nil : optionalNote
        title.setAccessibilityHelp(title.toolTip)
    }
}

@main
struct MuseClickerMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
