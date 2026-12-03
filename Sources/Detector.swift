import AppKit
import ApplicationServices
import ScreenCaptureKit
import Vision
import os

struct TargetIdentity {
    let bundleID: String
    let url: URL
    func matches(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return false }
        return app.bundleIdentifier == bundleID && app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL.resolvingSymlinksInPath()
    }
}

extension WindowRecord {
    static func visible() -> [WindowRecord] {
        guard let items = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let pid = item[kCGWindowOwnerPID as String] as? Int32,
                  let number = item[kCGWindowNumber as String] as? UInt32,
                  let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  (item[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { return nil }
            return WindowRecord(id: number, pid: pid, frame: frame)
        }
    }
    static func topmost(at point: CGPoint) -> WindowRecord? { visible().first { $0.frame.contains(point) } }
    static func isTopmost(_ id: CGWindowID?, pid: pid_t, at point: CGPoint) -> Bool {
        guard let first = topmost(at: point) else { return false }
        return first.pid == pid && (id == nil || first.id == id)
    }

}

enum RecognitionMode: Int { case automatic, accessibilityOnly, ocrOnly }
private let ocrUnavailable = "目标不在前台或窗口被遮挡，OCR 不可用，等待 AX 命中"

private struct AXMenuRead {
    var observation: MenuObservation = .closed
    var menu: AXUIElement?
    var references: [String: AXUIElement] = [:]
}

struct Candidate {
    let target: TargetIdentity
    let pid: pid_t
    let method: DetectionMethod
    let plan: ApprovalPlan
    let frame: CGRect
    let promptID: PromptWindowIdentity
    let window: AXUIElement?
    let capturedAt: Date
    let baselineWindows: Set<CGWindowID>
    let baselineAXWindows: Set<CFHashCode>
    let baselineControls: [ApprovalControl]
    let desktopState: DesktopWindowState
    var key: String {
        let windowKey = method == .accessibility ? promptID.accessibilityID : promptID.cgWindowID.map(UInt.init)
        return "\(pid):\(method.rawValue):\(windowKey ?? 0):\(coordinateKey(frame.minX)):\(coordinateKey(frame.minY)):\(coordinateKey(frame.width)):\(coordinateKey(frame.height)):\(plan.stableKey)"
    }
}

enum Inspection { case found(Candidate, skipped: Int), absent(String, axConfirmed: Bool), blocked(String) }

enum AXReader {
    static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }
    static func string(_ element: AXUIElement, _ name: String) -> String? { value(element, name) as? String }
    static func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] { value(element, name) as? [AXUIElement] ?? [] }
    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let result = value(element, name), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(result, to: AXUIElement.self)
    }
    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = value(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = value(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &dimensions),
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
    static func supports(_ element: AXUIElement, action: String = kAXPressAction) -> Bool {
        var actions: CFArray?
        return AXUIElementCopyActionNames(element, &actions) == .success && (actions as? [String] ?? []).contains(action)
    }
    struct Snapshot {
        var texts: [String] = []
        var controls: [ApprovalControl] = []
        var references: [String: AXUIElement] = [:]
        var menus: [AXUIElement] = []
        var complete = true
    }
    static func snapshot(_ root: AXUIElement, rules: ApprovalRules, permit: RunPermit) -> Snapshot {
        var result = Snapshot()
        var stack = [root]
        var visited = Set<CFHashCode>()
        let deadline = Date().addingTimeInterval(0.8)
        while let element = stack.popLast() {
            guard permit.isActive(), Date() < deadline, visited.count < 900 else { result.complete = false; break }
            guard visited.insert(CFHash(element)).inserted else { continue }
            if (value(element, "AXHidden") as? Bool) == true { continue }
            let role = string(element, kAXRoleAttribute) ?? ""
            if role == kAXMenuRole { result.menus.append(element) }
            let texts = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute, kAXIdentifierAttribute]
                .compactMap { string(element, $0) }.filter { !$0.isEmpty }
            result.texts.append(contentsOf: texts)
            let menuButton = role == kAXMenuButtonRole || role == kAXPopUpButtonRole
            let interactive = menuButton || [kAXButtonRole, kAXRadioButtonRole, kAXCheckBoxRole, kAXMenuItemRole].contains(role)
            let allow = texts.first { rules.isAllowFamily($0) }
            let deny = texts.first { rules.hasDeny([$0]) }
            let arrow = texts.first { ApprovalRules.equals($0, ApprovalRules.axArrowLabels) }
            if let rect = frame(element), interactive || deny != nil {
                let relevantLabel = allow ?? deny ?? arrow
                if relevantLabel != nil || menuButton || role == kAXMenuItemRole {
                    let label = relevantLabel ?? texts.first ?? ""
                    let kind: ControlKind = role == kAXMenuItemRole ? .menuItem :
                        ((arrow != nil && allow == nil) || (menuButton && allow == nil) ? .arrow : (menuButton ? .menuButton : (interactive ? .button : .other)))
                    let id = "ax-\(CFHash(element))"
                    let actionable = (value(element, kAXEnabledAttribute) as? Bool) != false && supports(element)
                    result.controls.append(ApprovalControl(id: id, label: label, rect: rect, kind: kind, actionable: actionable))
                    result.references[id] = element
                }
            }
            stack.append(contentsOf: elements(element, kAXChildrenAttribute))
            stack.append(contentsOf: elements(element, "AXContents"))
        }
        return result
    }
}

enum ScreenshotCapture {
    typealias Completion = @Sendable (CGImage?, Error?) -> Void

    static func image(in rect: CGRect) async throws -> CGImage {
        guard rect.hasUsableBounds else { throw OCRFrameFailure("截图范围无效，已跳过本轮") }
        return try await awaitImage { completion in
            SCScreenshotManager.captureImage(in: rect, completionHandler: completion)
        }
    }

    static func awaitImage(_ capture: (@escaping Completion) -> Void) async throws -> CGImage {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage, Error>) in
            let pending = OSAllocatedUnfairLock(initialState: Optional(continuation))
            capture { @Sendable image, error in
                // Take the continuation once. Late or repeated callbacks cannot resume it again.
                let callback = pending.withLock { saved in
                    let current = saved
                    saved = nil
                    return current
                }
                guard let callback else { return }
                if let error {
                    callback.resume(throwing: OCRFrameFailure("截图捕获失败，已跳过本轮：\(error.localizedDescription)"))
                } else if let image {
                    callback.resume(returning: image)
                } else {
                    callback.resume(throwing: OCRFrameFailure("截图回调未返回图像，已跳过本轮"))
                }
            }
        }
    }
}

actor Detector {
    static func recognize(_ image: CGImage) throws -> [TextRegion] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            throw OCRFrameFailure("文字识别失败，已跳过本轮：\(error.localizedDescription)")
        }
        let regions = (request.results ?? []).flatMap { observation -> [TextRegion] in
            guard let text = observation.topCandidates(1).first else { return [] }
            let trimmed = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
            // Vision may combine a split-button label and chevron into a single line.
            // Use Vision's actual per-range boxes, never a guessed offset.
            if let glyph = ApprovalRules.chevrons.first(where: { trimmed.hasSuffix($0) }),
               let range = text.string.range(of: glyph, options: .backwards), range.lowerBound > text.string.startIndex,
               let arrowBox = try? text.boundingBox(for: range),
               let labelBox = try? text.boundingBox(for: text.string.startIndex..<range.lowerBound) {
                return [TextRegion(text: String(text.string[..<range.lowerBound]).trimmingCharacters(in: .whitespaces), rect: labelBox.boundingBox, confidence: text.confidence),
                        TextRegion(text: glyph, rect: arrowBox.boundingBox, confidence: text.confidence)]
            }
            return [TextRegion(text: text.string, rect: observation.boundingBox, confidence: text.confidence)]
        }
        guard regions.allSatisfy({ $0.rect.hasUsableBounds && $0.confidence.isFinite }) else {
            throw OCRFrameFailure("文字识别返回无效的文字范围，已跳过本轮")
        }
        return regions
    }

    private func check(_ candidate: Candidate, permit: RunPermit, allowMenuOverlay: Bool = false) throws {
        guard permit.isActive() else { throw ApprovalFailure("已暂停，不再发送操作") }
        guard candidate.target.matches(candidate.pid), AXIsProcessTrusted() else {
            throw ApprovalFailure("目标应用身份或权限改变，已跳过")
        }
        if candidate.method == .accessibility {
            let app = AXUIElementCreateApplication(candidate.pid)
            var owner: pid_t = 0
            guard let window = candidate.window,
                  AXUIElementGetPid(window, &owner) == .success, owner == candidate.pid,
                  AXReader.elements(app, kAXWindowsAttribute).contains(where: { CFEqual($0, window) }),
                  (AXReader.value(window, kAXMinimizedAttribute) as? Bool) != true,
                  let frame = AXReader.frame(window), Self.sameFrame(frame, candidate.frame) else {
                throw ApprovalFailure("AX 目标窗口已移动、关闭或最小化，已跳过")
            }
        } else {
            let windows = WindowRecord.visible()
            guard let record = currentCGWindow(for: candidate, in: windows) else {
                throw ApprovalFailure("目标窗口移动、消失或不在当前桌面，已跳过 OCR")
            }
            let overlays = allowMenuOverlay ? menuOverlays(candidate, in: windows) : []
            let state = record.desktopState(in: windows, frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                            ignoring: Set(overlays.map(\.id)))
            guard overlays.count <= 1, state.allows(.ocr),
                  overlays.allSatisfy({ !$0.desktopState(in: windows, frontmostPID: candidate.pid).isCovered }) else {
                throw ApprovalFailure(ocrUnavailable)
            }
        }
        guard !CGEventSource.buttonState(.combinedSessionState, button: .left),
              !CGEventSource.buttonState(.combinedSessionState, button: .right) else { throw ApprovalFailure("鼠标正在使用，已跳过") }
    }
    private static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }
    private func currentCGWindow(for candidate: Candidate, in windows: [WindowRecord]) -> WindowRecord? {
        windows.first {
            $0.id == candidate.promptID.cgWindowID && $0.pid == candidate.pid && Self.sameFrame($0.frame, candidate.frame)
        }
    }
    private func axSnapshot(_ candidate: Candidate, rules: ApprovalRules, permit: RunPermit) throws -> AXReader.Snapshot {
        try check(candidate, permit: permit)
        guard let window = candidate.window else { throw ApprovalFailure("无法重新读取目标窗口") }
        let snapshot = AXReader.snapshot(window, rules: rules, permit: permit)
        guard snapshot.complete else { throw ApprovalFailure("界面读取不完整，已跳过") }
        return snapshot
    }
    private func capture(_ candidate: Candidate, rect: CGRect, permit: RunPermit, allowMenuOverlay: Bool = false) async throws -> [TextRegion] {
        try check(candidate, permit: permit, allowMenuOverlay: allowMenuOverlay)
        guard CGPreflightScreenCaptureAccess() else { throw ApprovalFailure("缺少屏幕录制权限") }
        let image = try await ScreenshotCapture.image(in: rect)
        try check(candidate, permit: permit, allowMenuOverlay: allowMenuOverlay)
        let result = try Self.recognize(image)
        try check(candidate, permit: permit, allowMenuOverlay: allowMenuOverlay)
        return result
    }
    private func validatePrompt(_ candidate: Candidate, rules: ApprovalRules, permit: RunPermit) async throws {
        let allowMenuOverlay = candidate.plan.choice == .dropdown
        try check(candidate, permit: permit, allowMenuOverlay: allowMenuOverlay)
        let controls: [ApprovalControl]
        let texts: [String]
        if candidate.method == .accessibility {
            let snapshot = try axSnapshot(candidate, rules: rules, permit: permit)
            controls = snapshot.controls.filter { candidate.frame.contains($0.rect) }
            texts = snapshot.texts
        } else {
            let regions = try await capture(candidate, rect: candidate.frame, permit: permit, allowMenuOverlay: allowMenuOverlay)
            controls = OCRMatcher.controls(regions, in: candidate.frame, rules: rules)
            texts = regions.filter { $0.confidence >= 0.4 }.map(\.text)
        }
        guard rules.hasContext(texts), rules.hasDeny(controls.map(\.label)),
              controls.contains(where: { ApprovalRules.normalize($0.label) == ApprovalRules.normalize(candidate.plan.anchor.label) &&
                  PromptPlanner.close($0.rect, candidate.plan.anchor.rect) }) else {
            throw ApprovalFailure("电脑控制提示、拒绝按钮或原允许按钮消失，已跳过")
        }
        try check(candidate, permit: permit, allowMenuOverlay: allowMenuOverlay)
    }

    func inspect(pid: pid_t, target: TargetIdentity, rules: ApprovalRules, mode: RecognitionMode, permit: RunPermit) async -> Inspection {
        guard permit.isActive(), target.matches(pid) else { return .blocked("已暂停或目标应用身份改变") }
        guard AXIsProcessTrusted() else { return .blocked("请先开启辅助功能权限") }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        let windows = AXReader.elements(app, kAXWindowsAttribute)
        // CG records identify windows on the current desktop even when another window covers them.
        // AXWindows supplies the scan order and the elements used for all AX actions.
        let onDesktop = WindowRecord.visible()
        let targetWindows = onDesktop.filter { $0.pid == pid }
        let baselineCG = Set(onDesktop.map(\.id))
        let baselineAX = Set(windows.map { CFHash($0) })
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var candidates = WindowCandidates<Candidate>()
        var incomplete = windows.isEmpty
        var unsafe: String?
        func candidate(_ plan: ApprovalPlan, frame: CGRect, method: DetectionMethod, identity: PromptWindowIdentity,
                       window: AXUIElement?, controls: [ApprovalControl], desktopState: DesktopWindowState) -> Candidate {
            Candidate(target: target, pid: pid, method: method, plan: plan, frame: frame, promptID: identity,
                      window: window, capturedAt: Date(), baselineWindows: baselineCG, baselineAXWindows: baselineAX,
                      baselineControls: controls, desktopState: desktopState)
        }
        if mode != .ocrOnly {
            for window in windows {
                guard permit.isActive() else { return .blocked("已暂停") }
                guard (AXReader.value(window, kAXMinimizedAttribute) as? Bool) != true else { continue }
                guard let frame = AXReader.frame(window), frame.hasUsableBounds else { incomplete = true; continue }
                let snapshot = AXReader.snapshot(window, rules: rules, permit: permit)
                guard snapshot.complete else { incomplete = true; continue }
                switch PromptPlanner.selectAX(controls: snapshot.controls, texts: snapshot.texts, frame: frame, rules: rules) {
                case .found(let plan):
                    // The optional CG association is for display and cross-method de-duplication only.
                    let matches = targetWindows.filter { Self.sameFrame($0.frame, frame) }
                    let record = matches.count == 1 ? matches.first : nil
                    let state = record?.desktopState(in: onDesktop, frontmostPID: frontmostPID)
                        ?? DesktopWindowState(targetIsFrontmost: frontmostPID == pid, isCovered: false, isOnCurrentDesktop: false)
                    let identity = PromptWindowIdentity(pid: pid, accessibilityID: CFHash(window), cgWindowID: record?.id)
                    candidates.consider(candidate(plan, frame: frame, method: .accessibility, identity: identity,
                                                  window: window, controls: [], desktopState: state))
                case .unsafe(let message): unsafe = unsafe ?? message
                case .absent: break
                }
            }
            if let first = candidates.first { return .found(first, skipped: candidates.skipped) }
            if let unsafe { return .blocked(unsafe) }
        }
        guard mode != .accessibilityOnly else {
            return incomplete ? .blocked("AX 界面读取不完整，等待可校验的窗口") : .absent("等待授权提示；优先始终允许", axConfirmed: true)
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return .blocked(ocrUnavailable) }
        let visible = targetWindows.filter { $0.frame.width > 100 && $0.frame.height > 80 }
        guard !visible.isEmpty else { return .blocked("当前桌面没有可截图的目标窗口，已跳过 OCR") }
        guard visible.count <= 6 else { return .blocked("目标窗口过多，已跳过 OCR") }
        var skippedCovered = false
        if visible.allSatisfy({ $0.desktopState(in: onDesktop, frontmostPID: pid).isCovered }) { return .blocked(ocrUnavailable) }
        guard CGPreflightScreenCaptureAccess() else { return .blocked("文字识别需要屏幕录制权限；授权后可能需退出重开") }
        do {
            for record in visible {
                func currentState() -> DesktopWindowState? {
                    let records = WindowRecord.visible()
                    guard let current = records.first(where: { $0.id == record.id && $0.pid == pid }),
                          Self.sameFrame(current.frame, record.frame) else { return nil }
                    return current.desktopState(in: records, frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
                }
                guard permit.isActive(), target.matches(pid) else { return .blocked("已暂停或目标应用身份改变") }
                guard currentState()?.allows(.ocr) == true else { skippedCovered = true; continue }
                let image = try await ScreenshotCapture.image(in: record.frame)
                let regions = try Self.recognize(image)
                guard permit.isActive(), target.matches(pid) else { return .blocked("已暂停或目标应用身份改变") }
                guard let state = currentState(), state.allows(.ocr) else { skippedCovered = true; continue }
                switch OCRMatcher.plan(regions, rules: rules, frame: record.frame) {
                case .found(let plan):
                    guard WindowRecord.isTopmost(record.id, pid: pid, at: plan.primary.center) else { continue }
                    let controls = regions.enumerated().map { index, region in
                        ApprovalControl(id: "baseline-\(index)", label: region.text, rect: OCRMatcher.screenRect(for: region, in: record.frame), kind: .other)
                    }
                    let matchingAX = windows.filter { window in
                        (AXReader.value(window, kAXMinimizedAttribute) as? Bool) != true &&
                            AXReader.frame(window).map { Self.sameFrame($0, record.frame) } == true
                    }
                    let axID = matchingAX.count == 1 ? matchingAX.first.map { CFHash($0) } : nil
                    let identity = PromptWindowIdentity(pid: pid, accessibilityID: axID, cgWindowID: record.id)
                    candidates.consider(candidate(plan, frame: record.frame, method: .ocr, identity: identity,
                                                  window: nil, controls: controls, desktopState: state))
                case .unsafe(let message): unsafe = unsafe ?? message
                case .absent: break
                }
            }
            if let first = candidates.first { return .found(first, skipped: candidates.skipped) }
            if let unsafe { return .blocked(unsafe) }
            if skippedCovered { return .blocked(ocrUnavailable) }
            return .absent("等待完整电脑控制提示、允许选项和拒绝按钮", axConfirmed: mode != .ocrOnly && !incomplete)
        } catch { return .blocked(error.localizedDescription) }
    }

    func perform(_ candidate: Candidate, rules: ApprovalRules, permit: RunPermit) async -> ApprovalReport {
        if candidate.method == .ocr, Date().timeIntervalSince(candidate.capturedAt) >= 3 {
            return ApprovalReport(error: "截图识别结果过期，已跳过")
        }
        let operations = ApprovalOperations(
            validate: { try await self.validatePrompt(candidate, rules: rules, permit: permit) },
            primary: { try await self.pressPrimary(candidate, rules: rules, permit: permit) },
            readMenu: { try await self.readMenu(candidate, rules: rules, permit: permit) },
            chooseMenu: { item in try await self.chooseMenu(item, candidate: candidate, rules: rules, permit: permit) },
            dismissMenu: { try await self.dismissMenu(candidate, rules: rules, permit: permit) },
            fallback: { try await self.pressFallback(candidate, rules: rules, permit: permit) })
        return await ApprovalWorkflow.run(plan: candidate.plan, rules: rules, dryRun: false, operations: operations)
    }

    private func pressPrimary(_ candidate: Candidate, rules: ApprovalRules, permit: RunPermit) async throws {
        try await validatePrompt(candidate, rules: rules, permit: permit)
        let current: ApprovalPlan
        var references: [String: AXUIElement] = [:]
        if candidate.method == .accessibility {
            let snapshot = try axSnapshot(candidate, rules: rules, permit: permit)
            guard let plan = PromptPlanner.selectAX(controls: snapshot.controls, texts: snapshot.texts, frame: candidate.frame, rules: rules).plan else {
                throw ApprovalFailure("点击前允许选项发生变化")
            }
            current = plan; references = snapshot.references
        } else {
            let regions = try await capture(candidate, rect: candidate.frame, permit: permit)
            guard let plan = OCRMatcher.plan(regions, rules: rules, frame: candidate.frame).plan else { throw ApprovalFailure("点击前文字识别发生变化") }
            current = plan
        }
        guard current.choice == candidate.plan.choice, PromptPlanner.close(current.primary.rect, candidate.plan.primary.rect),
              ApprovalRules.normalize(current.primary.label) == ApprovalRules.normalize(candidate.plan.primary.label) else {
            throw ApprovalFailure("点击优先级或按钮位置改变，已跳过")
        }
        if candidate.method == .accessibility, current.choice == .dropdown {
            guard case .closed = try axMenu(candidate, rules: rules, permit: permit).observation else {
                throw ApprovalFailure("展开前已存在菜单或菜单状态不明，已跳过")
            }
        }
        try inject(current.primary, reference: references[current.primary.id], candidate: candidate, permit: permit, menu: false)
    }

    private func pressFallback(_ candidate: Candidate, rules: ApprovalRules, permit: RunPermit) async throws {
        try await validatePrompt(candidate, rules: rules, permit: permit)
        guard let expected = candidate.plan.fallback else { throw ApprovalFailure("没有此任务内允许回退按钮") }
        let controls: [ApprovalControl]
        var references: [String: AXUIElement] = [:]
        if candidate.method == .accessibility {
            let snapshot = try axSnapshot(candidate, rules: rules, permit: permit)
            controls = snapshot.controls; references = snapshot.references
        } else { controls = OCRMatcher.controls(try await capture(candidate, rect: candidate.frame, permit: permit), in: candidate.frame, rules: rules) }
        let tasks = controls.filter { rules.isButton($0.label) && $0.kind != .menuItem }
        guard tasks.count == 1, let task = tasks.first, task.kind != .menuButton, task.actionable,
              PromptPlanner.close(task.rect, expected.rect), !controls.contains(where: { rules.isAlways($0.label) }) else {
            throw ApprovalFailure("此任务内允许按钮或授权选项改变，不执行回退")
        }
        try inject(task, reference: references[task.id], candidate: candidate, permit: permit, menu: false)
    }

    private func axMenu(_ candidate: Candidate, rules: ApprovalRules, permit: RunPermit) throws -> AXMenuRead {
        try check(candidate, permit: permit)
        let app = AXUIElementCreateApplication(candidate.pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        let prompt = try axSnapshot(candidate, rules: rules, permit: permit)
        var menus = prompt.menus
        // Do not traverse every control/menu-bar item in a potentially very large app.
        // Popup menus are attached to the prompt, exposed as app children, or ancestors of focus.
        menus.append(contentsOf: AXReader.elements(app, kAXChildrenAttribute).filter { AXReader.string($0, kAXRoleAttribute) == kAXMenuRole })
        if let focused = AXReader.element(app, kAXFocusedUIElementAttribute) {
            var node: AXUIElement? = focused
            for _ in 0..<7 {
                guard let item = node else { break }
                if AXReader.string(item, kAXRoleAttribute) == kAXMenuRole { menus.append(item) }
                node = AXReader.element(item, kAXParentAttribute)
            }
        }
        var seen = Set<CFHashCode>()
        var matches: [AXMenuRead] = []
        var unreadable = false
        for menu in menus where seen.insert(CFHash(menu)).inserted {
            var owner: pid_t = 0
            guard AXUIElementGetPid(menu, &owner) == .success, owner == candidate.pid,
                  (AXReader.value(menu, "AXHidden") as? Bool) != true,
                  let frame = AXReader.frame(menu), PromptPlanner.adjacentMenu(frame, to: candidate.plan.primary.rect) else { continue }
            // A separate popup must be a new AX window of this app, never an existing sibling.
            if let window = AXReader.element(menu, kAXWindowAttribute), let expected = candidate.window,
               !CFEqual(window, expected) {
                var popupPID: pid_t = 0
                guard AXUIElementGetPid(window, &popupPID) == .success, popupPID == candidate.pid,
                      !candidate.baselineAXWindows.contains(CFHash(window)),
                      let popupFrame = AXReader.frame(window), popupFrame.contains(frame),
                      AXReader.elements(app, kAXWindowsAttribute).contains(where: { CFEqual($0, window) }) else { continue }
            }
            let snapshot = AXReader.snapshot(menu, rules: rules, permit: permit)
            let controls = snapshot.controls.filter { $0.kind == .menuItem && frame.contains($0.rect) }
            guard snapshot.complete, !controls.isEmpty else { unreadable = true; continue }
            let result = MenuSnapshot(id: "ax-menu-\(CFHash(menu))", controls: controls, bounds: frame)
            matches.append(AXMenuRead(observation: .visible(result), menu: menu, references: snapshot.references))
        }
        if unreadable { return AXMenuRead(observation: .waiting) }
        guard matches.count <= 1 else { throw ApprovalFailure("发现多个可能的下拉菜单，已跳过") }
        return matches.first ?? AXMenuRead()
    }

    private func menuOverlays(_ candidate: Candidate, in windows: [WindowRecord]) -> [WindowRecord] {
        guard candidate.plan.choice == .dropdown else { return [] }
        return windows.filter {
            $0.pid == candidate.pid && !candidate.baselineWindows.contains($0.id) &&
                PromptPlanner.adjacentMenu($0.frame, to: candidate.plan.primary.rect)
        }
    }

    private func ocrMenu(_ candidate: Candidate, rules: ApprovalRules, permit: RunPermit) async throws -> MenuObservation {
        try check(candidate, permit: permit, allowMenuOverlay: true)
        let newWindows = menuOverlays(candidate, in: WindowRecord.visible())
        guard newWindows.count <= 1 else { throw ApprovalFailure("出现多个新窗口，无法确认下拉菜单") }
        var captureRect = candidate.frame
        for window in newWindows { captureRect = captureRect.union(window.frame) }
        let regions = try await capture(candidate, rect: captureRect, permit: permit, allowMenuOverlay: true)
        return OCRMenuMatcher.observe(regions: regions, frame: captureRect, baseline: candidate.baselineControls,
                                      anchor: candidate.plan.primary.rect, hasNewOverlay: !newWindows.isEmpty, rules: rules,
                                      owned: { WindowRecord.isTopmost(nil, pid: candidate.pid, at: $0) })
    }

    private func readMenu(_ candidate: Candidate, rules: ApprovalRules, permit: RunPermit) async throws -> MenuObservation {
        if candidate.method == .accessibility { return try axMenu(candidate, rules: rules, permit: permit).observation }
        return try await ocrMenu(candidate, rules: rules, permit: permit)
    }

    private func chooseMenu(_ expected: ApprovalControl, candidate: Candidate, rules: ApprovalRules, permit: RunPermit) async throws {
        try await validatePrompt(candidate, rules: rules, permit: permit)
        let observation: MenuObservation
        var references: [String: AXUIElement] = [:]
        if candidate.method == .accessibility {
            let result = try axMenu(candidate, rules: rules, permit: permit)
            observation = result.observation; references = result.references
        } else { observation = try await ocrMenu(candidate, rules: rules, permit: permit) }
        guard case .visible(let menu) = observation, let current = try menu.always(rules: rules),
              PromptPlanner.close(current.rect, expected.rect) else { throw ApprovalFailure("菜单项已改变，跳过始终允许") }
        try inject(current, reference: references[current.id], candidate: candidate, permit: permit, menu: true)
    }

    private func dismissMenu(_ candidate: Candidate, rules: ApprovalRules, permit: RunPermit) async throws {
        try await validatePrompt(candidate, rules: rules, permit: permit)
        if candidate.method == .accessibility {
            let result = try axMenu(candidate, rules: rules, permit: permit)
            guard case .visible(let menu) = result.observation, try menu.always(rules: rules) == nil,
                  let element = result.menu else { throw ApprovalFailure("菜单已改变，不发送关闭操作") }
            if AXReader.supports(element, action: kAXCancelAction) {
                try check(candidate, permit: permit)
                let error = AXUIElementPerformAction(element, kAXCancelAction as CFString)
                guard error == .success else { throw ApprovalFailure("AXCancel 未成功（\(error.rawValue)），不执行回退") }
                return
            }
            let snapshot = try axSnapshot(candidate, rules: rules, permit: permit)
            // Some custom popups expose a toggle with AXExpanded instead of AXCancel.
            if let opener = snapshot.controls.first(where: {
                $0.kind == candidate.plan.primary.kind &&
                ApprovalRules.normalize($0.label) == ApprovalRules.normalize(candidate.plan.primary.label) &&
                PromptPlanner.close($0.rect, candidate.plan.primary.rect)
            }), let reference = snapshot.references[opener.id],
               (AXReader.value(reference, kAXExpandedAttribute) as? Bool) == true {
                try inject(opener, reference: reference, candidate: candidate, permit: permit, menu: false)
                return
            }
            // Keep the existing Escape fallback only for a menu verified in the foreground.
            let menuPoint = CGPoint(x: menu.bounds.midX, y: menu.bounds.midY)
            try check(candidate, permit: permit)
            let windows = WindowRecord.visible()
            let focused = AXReader.element(AXUIElementCreateApplication(candidate.pid), kAXFocusedWindowAttribute)
            guard candidate.desktopState.allows(.ocr),
                  let focused, let expected = candidate.window,
                  CFEqual(focused, expected) ||
                    AXReader.element(element, kAXWindowAttribute).map({ CFEqual(focused, $0) }) == true,
                  let record = currentCGWindow(for: candidate, in: windows),
                  record.desktopState(in: windows, frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                      ignoring: Set(menuOverlays(candidate, in: windows).map(\.id))).allows(.ocr),
                  WindowRecord.isTopmost(nil, pid: candidate.pid, at: menuPoint) else {
                throw ApprovalFailure("目标菜单没有提供可验证的 AX 关闭动作，不执行后台回退")
            }
            try sendEscape(to: candidate, permit: permit)
            return
        }
        guard case .visible(let menu) = try await ocrMenu(candidate, rules: rules, permit: permit),
              try menu.always(rules: rules) == nil else { throw ApprovalFailure("菜单已改变，不发送关闭操作") }
        try check(candidate, permit: permit, allowMenuOverlay: true)
        try sendEscape(to: candidate, permit: permit)
    }

    private func sendEscape(to candidate: Candidate, permit: RunPermit) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false) else { throw ApprovalFailure("无法创建关闭菜单事件") }
        guard permit.isActive(), NSWorkspace.shared.frontmostApplication?.processIdentifier == candidate.pid else {
            throw ApprovalFailure("已暂停或目标应用离开前台，未发送 Escape")
        }
        down.postToPid(candidate.pid)
        up.postToPid(candidate.pid)
    }

    private func inject(_ control: ApprovalControl, reference: AXUIElement?, candidate: Candidate, permit: RunPermit, menu: Bool) throws {
        try check(candidate, permit: permit, allowMenuOverlay: menu)
        guard control.actionable else { throw ApprovalFailure("按钮不可点击，已跳过") }
        if candidate.method == .accessibility {
            guard let reference else { throw ApprovalFailure("缺少目标 AX 控件，已跳过") }
            var pid: pid_t = 0
            let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute, kAXIdentifierAttribute]
                .compactMap { AXReader.string(reference, $0) }
            let unlabeledMenu = control.label.isEmpty && [kAXMenuButtonRole, kAXPopUpButtonRole].contains(AXReader.string(reference, kAXRoleAttribute) ?? "")
            guard AXUIElementGetPid(reference, &pid) == .success, pid == candidate.pid,
                  unlabeledMenu || labels.contains(where: { ApprovalRules.normalize($0) == ApprovalRules.normalize(control.label) }),
                  (AXReader.value(reference, kAXEnabledAttribute) as? Bool) != false,
                  let frame = AXReader.frame(reference), PromptPlanner.close(frame, control.rect),
                  AXReader.supports(reference) else { throw ApprovalFailure("AX 控件状态改变，已跳过") }
            if !menu, let owner = AXReader.element(reference, kAXWindowAttribute),
               let expected = candidate.window, !CFEqual(owner, expected) {
                throw ApprovalFailure("AX 控件不再属于目标窗口，已跳过")
            }
            try check(candidate, permit: permit)
            let error = AXUIElementPerformAction(reference, kAXPressAction as CFString)
            guard error == .success else { throw ApprovalFailure("AXPress 未成功（\(error.rawValue)）；当前已暂停") }
        } else {
            guard let cgID = candidate.promptID.cgWindowID,
                  WindowRecord.isTopmost(menu ? nil : cgID, pid: candidate.pid, at: control.center),
                  let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: control.center, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: control.center, mouseButton: .left),
                  permit.isActive() else { throw ApprovalFailure("无法安全发送鼠标点击") }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}
