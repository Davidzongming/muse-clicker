import AppKit
import ApplicationServices

struct MuseScanEvidence {
    let window: PromptWindowIdentity
    let presentFingerprints: Set<String>
    let redlineCount: Int
    let complete: Bool
}

enum MuseMainAX {
    private struct Surface {
        let window: AXUIElement
        let identity: PromptWindowIdentity
        let frame: CGRect
        let webArea: Int
        let nodes: [MuseCardNode]
        let elements: [AXUIElement]
        let review: MuseApprovalPolicy.Result
    }

    private struct Tree {
        var nodes: [MuseCardNode] = []
        var elements: [AXUIElement] = []
        var urls: [Int: URL] = [:]
    }

    static func inspect(target: TargetIdentity, pid: pid_t, permit: RunPermit) -> InspectionResult {
        guard permit.isActive(), AXIsProcessTrusted(), target.matches(pid) else {
            return InspectionResult(outcome: .pauseRun("Muse 或辅助功能权限已改变"), emptyWindows: [])
        }
        guard let surface = capture(target: target, pid: pid, permit: permit) else {
            return InspectionResult(outcome: .blocked("等待可核验的 Muse 主聊天 AX 窗口"), emptyWindows: [])
        }
        let review = surface.review
        let evidence = MuseScanEvidence(window: surface.identity,
            presentFingerprints: Set(review.cards.map(\.fingerprint)),
            redlineCount: review.redline,
            complete: review.incomplete == 0 && (!review.pending || !review.cards.isEmpty || review.redline > 0))
        let candidates: [Candidate] = review.cards.compactMap { card in
            let element = surface.elements[card.allow]
            guard permit.isActive(),
                  let label = surface.nodes[card.allow].labels.first(where: {
                      ApprovalRules.equals($0, MuseApprovalPolicy.ordinaryAllow)
                  }), let rect = AXReader.frame(element), rect.hasUsableBounds, surface.frame.contains(rect),
                  (AXReader.value(element, kAXEnabledAttribute) as? Bool) != false,
                  AXReader.supports(element) else { return nil }
            let control = ApprovalControl(id: "muse-\(card.allow)", label: label, rect: rect)
            let plan = ApprovalPlan(choice: .task, primary: control, anchor: control, fallback: nil)
            var key = surface.identity
            key.cardFingerprint = card.fingerprint
            return Candidate(target: target, pid: pid, method: .accessibility, plan: plan, frame: surface.frame,
                promptID: key, window: surface.window, capturedAt: Date(), baselineWindows: [], baselineAXWindows: [],
                baselineControls: [], desktopState: DesktopWindowState(
                    targetIsFrontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, isCovered: false),
                museCard: card)
        }
        if !candidates.isEmpty {
            return InspectionResult(outcome: .found(candidates), emptyWindows: [], museEvidence: evidence)
        }
        if review.redline > 0 {
            return InspectionResult(outcome: .blocked("主聊批准：命中红线，不发送点击"), emptyWindows: [], museEvidence: evidence)
        }
        if review.pending {
            return InspectionResult(outcome: .blocked("主聊批准：待批卡未能完整核验，继续读取"), emptyWindows: [], museEvidence: evidence)
        }
        return InspectionResult(outcome: .absent("等待 Muse 主聊天及批准侧栏的待批卡", axConfirmed: true),
                                emptyWindows: [surface.identity], museEvidence: evidence)
    }

    static func perform(_ candidate: Candidate, permit: RunPermit) -> ApprovalReport {
        guard let old = candidate.museCard, let expectedWindow = candidate.window,
              let current = capture(target: candidate.target, pid: candidate.pid, permit: permit),
              CFEqual(current.window, expectedWindow) else {
            return unsent("主聊天窗口已改变或复核读取不完整")
        }
        let possible = current.review.cards.compactMap { card -> (MuseCard, CGRect)? in
            guard card.fingerprint == old.fingerprint,
                  let rect = AXReader.frame(current.elements[card.allow]),
                  current.frame.contains(rect), PromptPlanner.close(rect, candidate.plan.primary.rect) else { return nil }
            return (card, rect)
        }
        guard possible.count == 1, let (card, _) = possible.first else {
            return unsent("待批卡内容、按钮位置已变化，或位置有歧义")
        }

        let reference = current.elements[card.allow]
        let ancestorProof = MuseApprovalPolicy.contains(current.webArea, under: 0, in: current.nodes)
            && MuseApprovalPolicy.contains(card.container, under: current.webArea, in: current.nodes)
            && MuseApprovalPolicy.contains(card.allow, under: card.container, in: current.nodes)
        var buttonPID: pid_t = 0
        let sameProcess = AXUIElementGetPid(reference, &buttonPID) == .success && buttonPID == candidate.pid
        let owner = reportedOwner(reference, window: current.window, expectedPID: candidate.pid)
        guard MuseOwnership.accepts(descendsFromWindow: ancestorProof, sameProcess: sameProcess, reportedOwner: owner)
        else { return unsent("控件未通过新主聊窗口子树归属复核（\(owner)）") }

        let currentNames = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            .compactMap { AXReader.string(reference, $0) }
        guard currentNames.contains(where: { ApprovalRules.equals($0, [candidate.plan.primary.label]) }),
              (AXReader.value(reference, kAXEnabledAttribute) as? Bool) != false,
              AXReader.supports(reference),
              url(AXReader.value(current.elements[current.webArea], kAXURLAttribute)).map(MuseApprovalPolicy.isMainChat) == true,
              candidate.target.matches(candidate.pid), AXIsProcessTrusted() else {
            return unsent("发送前 Muse 页面、按钮或权限已变")
        }
        AXUIElementSetMessagingTimeout(reference, 0.5)
        defer { AXUIElementSetMessagingTimeout(reference, 0) }
        guard permit.authorizeInput() else { return unsent("运行已取消") }
        let result = AXUIElementPerformAction(reference, kAXPressAction as CFString)
        if result == .success {
            return ApprovalReport(choice: .task, logs: ["主聊归属复核通过：新读窗口 → 主聊天 → 同一待批容器 → Allow；AXWindow=\(owner)"])
        }
        return ApprovalReport(abort: .skipCard("主聊 AXPress 已调用，结果未确认（\(result.rawValue)）"))
    }

    private static func unsent(_ message: String) -> ApprovalReport {
        ApprovalReport(skippedFrame: .init(message: message, primaryWasSent: false))
    }

    private static func reportedOwner(_ reference: AXUIElement, window: AXUIElement, expectedPID: pid_t) -> MuseOwnerReport {
        guard let owner = AXReader.element(reference, kAXWindowAttribute) else { return .unavailable }
        if CFEqual(owner, window) { return .expectedWindow }
        var pid: pid_t = 0
        // The same PID only identifies the AXApplication fallback and never
        // replaces the child proof from the freshly enumerated AX window.
        if AXReader.string(owner, kAXRoleAttribute) == kAXApplicationRole,
           AXUIElementGetPid(owner, &pid) == .success && pid == expectedPID { return .application }
        return .other
    }

    private static func capture(target: TargetIdentity, pid: pid_t, permit: RunPermit) -> Surface? {
        guard permit.isActive(), AXIsProcessTrusted(), target.bundleID == MuseApprovalPolicy.bundleID, target.matches(pid)
        else { return nil }
        let app = AXUIElementCreateApplication(pid)
        let windows = AXReader.inspectWindows(app, mayRetry: permit.isActive).filter {
            AXReader.string($0, kAXRoleAttribute) == kAXWindowRole
                && (AXReader.value($0, kAXMinimizedAttribute) as? Bool) != true
        }
        let fullWindows = windows.filter { AXReader.string($0, kAXIdentifierAttribute) == "hatch-full" }
        let search = fullWindows.isEmpty ? windows : fullWindows
        var matches: [Surface] = []
        for window in search {
            guard permit.isActive(), let frame = AXReader.inspectFrame(window, mayRetry: permit.isActive) else { continue }
            let tree = AXSnapshotBudget.inspect(mayRetry: permit.isActive, isComplete: { $0 != nil }) {
                walk(window, budget: $0, permit: permit)
            }
            guard let tree else { continue }
            let main = tree.urls.keys.filter {
                tree.nodes[$0].role == "AXWebArea" && tree.urls[$0].map(MuseApprovalPolicy.isMainChat) == true
            }
            guard main.count == 1, let index = main.first else { continue }
            let identity = PromptWindowIdentity(pid: pid, accessibilityID: CFHash(window))
            matches.append(Surface(window: window, identity: identity, frame: frame, webArea: index,
                                   nodes: tree.nodes, elements: tree.elements,
                                   review: MuseApprovalPolicy.inspect(tree.nodes, webArea: index)))
        }
        guard matches.count == 1, permit.isActive() else { return nil }
        return matches[0]
    }

    private static func url(_ value: Any?) -> URL? {
        (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
    }

    private static func walk(_ root: AXUIElement, budget: AXSnapshotBudget, permit: RunPermit) -> Tree? {
        let deadline = ProcessInfo.processInfo.systemUptime + min(permit.remaining, budget.seconds)
        let names = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute,
                     kAXURLAttribute, kAXChildrenAttribute, "AXContents", "AXHidden"]
        var tree = Tree()
        var stack: [(AXUIElement, Int?)] = [(root, nil)]
        var visited = Set<AXUIElement>()
        while let (element, parent) = stack.popLast() {
            guard permit.isActive(), tree.nodes.count < budget.elementLimit else { return nil }
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { return nil }
            guard visited.insert(element).inserted else { continue }
            AXUIElementSetMessagingTimeout(element, Float(min(left, 0.25)))
            var raw: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw)
            AXUIElementSetMessagingTimeout(element, 0)
            if status == .invalidUIElement { return nil }
            // Some WK leaf elements reject the batched read entirely. Try the
            // ordinary API within the same budget before declaring the read incomplete.
            let fields: [Any]
            if status == .success, let values = raw as? [Any], values.count == names.count {
                fields = values
            } else {
                guard permit.isActive(), deadline > ProcessInfo.processInfo.systemUptime,
                      let role = AXReader.string(element, kAXRoleAttribute) else { return nil }
                fields = [role] + names.dropFirst().map { AXReader.value(element, $0) as Any }
            }
            guard permit.isActive(), deadline > ProcessInfo.processInfo.systemUptime else { return nil }
            if (fields[8] as? Bool) == true { continue }
            let role = fields[0] as? String ?? ""
            let labels = fields[1...4].compactMap { $0 as? String }.filter { !$0.isEmpty }
            let index = tree.nodes.count
            tree.nodes.append(MuseCardNode(parent: parent, role: role, labels: labels))
            tree.elements.append(element)
            if let document = url(fields[5]) { tree.urls[index] = document }
            let children = (fields[6] as? [AXUIElement] ?? []) + (fields[7] as? [AXUIElement] ?? [])
            stack.append(contentsOf: children.reversed().map { ($0, index) })
        }
        return tree
    }
}

extension Detector {
    func inspectMuse(pid: pid_t, target: TargetIdentity, permit: RunPermit) -> InspectionResult {
        MuseMainAX.inspect(target: target, pid: pid, permit: permit)
    }

    func performMuse(_ candidate: Candidate, permit: RunPermit) -> ApprovalReport {
        MuseMainAX.perform(candidate, permit: permit)
    }
}
