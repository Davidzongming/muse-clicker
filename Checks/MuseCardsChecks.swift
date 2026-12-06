import Foundation

@main
struct MuseCardsChecks {
    static func main() {
        var count = 0
        func check(_ allowed: @autoclosure () -> Bool, _ description: String) {
            precondition(allowed(), description)
            count += 1
        }

        var nodes: [MuseCardNode] = []
        @discardableResult
        func add(_ parent: Int?, _ role: String, _ label: String = "") -> Int {
            nodes.append(MuseCardNode(parent: parent, role: role, labels: label.isEmpty ? [] : [label]))
            return nodes.count - 1
        }
        let window = add(nil, "AXWindow")
        let web = add(window, "AXWebArea", "Hatch")
        let transcript = add(web, "AXGroup", "聊天消息")
        add(transcript, "AXStaticText", "这条历史消息讨论 production、付款和发消息")
        add(transcript, "AXButton", "允许")
        let pane = add(web, "AXGroup", "需要审核")
        let explanation = "Your assistant wants to operate your computer."
        let first = add(pane, "AXGroup", "Computer control的批准请求")
        add(first, "AXStaticText", explanation)
        add(first, "AXButton", "查看详情")
        let footer = add(first, "AXGroup")
        let firstAllow = add(footer, "AXButton", "此任务内允许")
        add(footer, "AXButton", "拒绝")
        let second = add(transcript, "AXGroup", "Approval request for Computer control")
        add(second, "AXStaticText", "Read the name of the active application")
        let secondAllow = add(second, "AXButton", "Allow")
        add(second, "AXButton", "Deny")
        let blocked = add(pane, "AXGroup", "Approval request for Computer control")
        add(blocked, "AXStaticText", "Send message to a recipient")
        add(blocked, "AXButton", "Allow for this task")
        add(blocked, "AXButton", "Deny")
        let history = add(web, "AXGroup", "批准记录")
        let historyRequest = add(history, "AXGroup", "Computer control的批准请求")
        add(historyRequest, "AXStaticText", explanation)
        add(historyRequest, "AXButton", "此任务内允许")
        add(historyRequest, "AXButton", "拒绝")

        let result = MuseApprovalPolicy.inspect(nodes, webArea: web)
        check(result.cards.count == 2, "Two independent approvals in one window must both become candidates")
        check(result.cards.map(\.allow) == [firstAllow, secondAllow], "Only the two own-container action buttons are selected")
        check(result.redline == 1, "Hard block applies to the full content of the individual card")
        check(result.cards[0].fingerprint != result.cards[1].fingerprint, "Independent cards have independent budgets")
        check(!ApprovalRules().hasContext([explanation]), "The captured wording is outside the old context list")
        check(!RuntimeApprovalPolicy.permits(nodes.flatMap(\.labels)), "Ordinary transcript redline words used to block the whole window")
        check(result.cards[0].summary.contains(explanation), "Audit summary retains the actual request description")

        let original = nodes
        let unchanged = result.cards[0].fingerprint
        add(transcript, "AXStaticText", "new chat text outside the card")
        check(MuseApprovalPolicy.inspect(nodes, webArea: web).cards.first?.fingerprint == unchanged, "Other transcript changes do not reset card stability")
        nodes = original
        add(first, "AXStaticText", "Different request scope")
        check(MuseApprovalPolicy.inspect(nodes, webArea: web).cards.first?.fingerprint != unchanged, "Card content replacement forces a new stable pair")
        nodes = original
        add(footer, "AXButton", "Allow for this task")
        let ambiguous = MuseApprovalPolicy.inspect(nodes, webArea: web)
        check(ambiguous.cards.map(\.allow) == [secondAllow] && ambiguous.incomplete == 1,
              "Ambiguity inside one card does not suppress the independent normal card")

        nodes = []
        let shell = add(nil, "AXWindow")
        let page = add(shell, "AXWebArea", "Hatch")
        let a = add(page, "AXGroup", "Approval request for Computer control")
        add(a, "AXStaticText", "Your assistant wants to control your computer")
        let b = add(page, "AXGroup", "Approval request for Computer control")
        add(b, "AXButton", "Allow for this task")
        add(b, "AXButton", "Deny")
        check(MuseApprovalPolicy.inspect(nodes, webArea: page).cards.isEmpty, "A's description never pairs with B's buttons")
        add(a, "AXButton", "Always Allow")
        add(a, "AXButton", "Deny")
        check(MuseApprovalPolicy.inspect(nodes, webArea: page).cards.isEmpty, "Never presses Always Allow")

        for text in ["payment", "send message", "production approval", "付款", "发消息", "生产批准"] {
            nodes = original
            add(first, "AXStaticText", text)
            let strict = MuseApprovalPolicy.inspect(nodes, webArea: web)
            check(strict.cards.map(\.allow) == [secondAllow] && strict.redline == 2,
                  "Existing redline remains hard blocked: \(text)")
        }
        check(MuseApprovalPolicy.isMainChat(URL(string: "https://muse.ai/")!), "Verified origin and main path")
        for other in ["https://muse.ai/thread/new", "https://muse.ai/thread/123", "https://muse.ai.example.com/",
                      "http://muse.ai/", "https://other.example/"] {
            check(!MuseApprovalPolicy.isMainChat(URL(string: other)!), "No candidate outside Muse main route: \(other)")
        }
        check(MuseOwnership.accepts(descendsFromWindow: true, sameProcess: true, reportedOwner: .application),
            "Observed AXApplication fallback is compatible with positive window-subtree proof")
        check(!MuseOwnership.accepts(descendsFromWindow: false, sameProcess: true, reportedOwner: .application),
            "Same app or PID alone cannot establish ownership")
        check(!MuseOwnership.accepts(descendsFromWindow: true, sameProcess: true, reportedOwner: .other),
            "Contradictory second-window ownership fails closed")
        check(!MuseOwnership.accepts(descendsFromWindow: true, sameProcess: false, reportedOwner: .unavailable),
            "Child from a different process cannot be pressed")

        let root = PromptWindowIdentity(pid: 20, accessibilityID: 62)
        var firstKey = root
        firstKey.cardFingerprint = result.cards[0].fingerprint
        var secondKey = root
        secondKey.cardFingerprint = result.cards[1].fingerprint
        var gate = DetectionGate()
        for attempt in 0...5 {
            let t = Double(attempt * 28)
            check(!gate.observe("one", promptID: firstKey, contentKey: unchanged, now: t),
                  "Every real attempt starts with a single non-authorizing observation")
            check(gate.observe("one", promptID: firstKey, contentKey: unchanged, now: t + 1), "The second stable read is ready")
            gate.clicked(firstKey, method: .accessibility, now: t + 1)
            gate.succeeded(firstKey)
        }
        var limit = 0
        check(!gate.observe("one", promptID: firstKey, contentKey: unchanged, now: 170, onReclickLimit: { limit += 1 })
            && limit == 1, "First plus five hard limit, logged once")
        check(!gate.observe("one", promptID: firstKey, contentKey: unchanged, now: 771),
              "Cooldown recheck cannot return credits to the same card")
        check(!gate.observe("two", promptID: secondKey, now: 772) && gate.observe("two", promptID: secondKey, now: 773),
              "A second request in the same native window keeps a separate click budget")
        gate.clicked(secondKey, method: .accessibility, now: 773)
        let backoff = gate.preflightFailed(secondKey, method: .accessibility, now: 774)
        check(backoff.contains("2 秒") && !gate.observe("two", promptID: secondKey, now: 775),
              "Definitely unsent clicks retain existing finite backoff")
        check(!gate.observe("two", promptID: secondKey, now: 776) && gate.observe("two", promptID: secondKey, now: 777),
              "Retry still requires two new stable observations")
        gate.observeEmptyWindows([root]); gate.observeEmptyWindows([])
        check(!gate.observe("one", promptID: firstKey, now: 778), "An AX observation gap does not reset a capped card")
        gate.observeEmptyWindows([root]); gate.observeEmptyWindows([root])
        check(!gate.observe("one", promptID: firstKey, now: 779) && gate.observe("one", promptID: firstKey, now: 780),
              "Two verified empty observations release the card budget")

        let permit = RunPermit()
        check(permit.inputDispatchTime == nil && permit.authorizeInput() && permit.inputDispatchTime != nil,
              "Audit can distinguish actual dispatch from planned input")
        var evidence = MuseActionEvidence(id: 4, prompt: firstKey, fingerprint: unchanged, sentAt: Date())
        check(!evidence.observe(window: root, present: []), "One absent frame is not verified removal")
        evidence.interrupt()
        check(!evidence.observe(window: root, present: []), "Missing frame gap invalidates the removal streak")
        check(!evidence.observe(window: root, present: [unchanged]), "Present card cannot be recorded as dismissed")
        check(!evidence.observe(window: root, present: []) && evidence.observe(window: root, present: []),
              "Two complete same-window absence frames can be audited")
        print("PASS: \(count) Muse main-view card, redline, recovery and action-evidence checks")
    }
}
