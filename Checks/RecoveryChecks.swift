import Foundation

@main
struct RecoveryChecks {
    static func main() async throws {
        var count = 0
        func check(_ value: Bool, _ description: String) {
            precondition(value, description); count += 1
        }
        let window = PromptWindowIdentity(pid: 10, accessibilityID: 11, cgWindowID: 12)
        let other = PromptWindowIdentity(pid: 10, accessibilityID: 21, cgWindowID: 22)
        let method = DetectionMethod.accessibility
        let task = ApprovalControl(id: "task", label: "此任务内允许", rect: CGRect(x: 10, y: 10, width: 100, height: 30))
        let deny = ApprovalControl(id: "deny", label: "拒绝", rect: CGRect(x: 140, y: 10, width: 80, height: 30))
        let plan = ApprovalPlan(choice: .task, primary: task, anchor: task, fallback: task)
        let rules = ApprovalRules()
        var inputs = 0
        var operations = ApprovalOperations(validate: {}, primary: { throw PreInputFailure("AX 控件不再属于目标窗口；身份诊断") },
            readMenu: { .closed }, chooseMenu: { _ in }, dismissMenu: {}, fallback: {})
        let ownership = await ApprovalWorkflow.run(plan: plan, rules: rules, dryRun: false, operations: operations)
        check(ownership.skippedFrame?.primaryWasSent == false && ownership.abort == nil, "Ownership failure is known unsent")
        var gate = DetectionGate()
        gate.clicked(window, method: method, now: 10)
        let firstFailure = gate.preflightFailed(window, method: method, now: 10)
        check(firstFailure.contains("2 秒") && !gate.isSkipping(window), "No full-card skip on pre-input failure")
        check(gate.nextCandidate([window], window: { $0 }, now: 11.9) == nil, "No selection during first backoff")
        check(!gate.observe("card", promptID: window, now: 11.9), "No click during first backoff")
        check(!gate.observe("card", promptID: window, now: 12), "Retry begins a fresh pair")
        check(gate.observe("card", promptID: window, now: 12.1), "Stable retry becomes ready")
        operations.primary = { inputs += 1 }
        let recovered = await ApprovalWorkflow.run(plan: plan, rules: rules, dryRun: false, operations: operations)
        gate.clicked(window, method: method, now: 12.1); gate.succeeded(window)
        check(recovered.choice == .task && inputs == 1, "Recovered ownership can send one action")

        var failed = DetectionGate()
        var now: TimeInterval = 100
        for (index, delay) in [2.0, 5, 15, 600].enumerated() {
            failed.clicked(window, method: method, now: now)
            let message = failed.preflightFailed(window, method: method, now: now)
            check(message.contains("\(Int(delay)) 秒"), "Finite retry delay \(index)")
            check(!failed.observe("card", promptID: window, now: now + delay - 0.1), "Backoff contains no eligible click \(index)")
            var probes = 0
            check(!failed.observe("card", promptID: window, now: now + delay, onCooldownProbe: { probes += 1 }), "Fresh pair after delay \(index)")
            check(failed.observe("card", promptID: window, now: now + delay + 0.1), "Revalidation remains possible \(index)")
            check(probes == (index == 3 ? 1 : 0), "Exhausted retry has a cooldown release")
            now += delay + 0.1
        }
        failed.clicked(window, method: method, now: now)
        check(failed.preflightFailed(window, method: method, now: now).contains("2 秒"), "Cooldown starts a bounded preflight series without spending credits")

        var capped = DetectionGate()
        var limits = 0
        now = 0
        // Flicker, pause, real-settings stop and skipped-card recovery must not create credits.
        for index in 0..<6 {
            if index > 0 { now += 27 }
            _ = capped.observe("moving-\(index)", promptID: window, contentKey: "drifting-\(index)", now: now, onReclickLimit: { limits += 1 })
            check(capped.observe("moving-\(index)", promptID: window, contentKey: "drifting-\(index)", now: now + 0.1), "Budget allows initial plus five \(index)")
            capped.clicked(window, method: method, now: now + 0.1); capped.succeeded(window)
            capped.interrupted() // Same operation used by pause/settings and observation gaps.
            capped.observeEmptyWindows([])
        }
        now += 27
        check(!capped.observe("same", promptID: window, now: now, onReclickLimit: { limits += 1 }), "Seventh click prohibited")
        check(limits == 1, "Limit logged once")
        for delta in [1.0, 26, 599] {
            capped.interrupted()
            check(capped.nextCandidate([window], window: { $0 }, now: now + delta) == nil, "Cooling cap receives no candidate or click")
        }
        var probes = 0
        check(capped.nextCandidate([window], window: { $0 }, now: now + 600) == window, "Capped card becomes eligible for verification")
        check(!capped.observe("same", promptID: window, now: now + 600, onReclickLimit: { limits += 1 }, onCooldownProbe: { probes += 1 }), "Cooling never refunds click budget")
        check(probes == 1 && limits == 1, "One cooldown probe and no duplicate cap log")
        capped.skipCard(window, method: method, now: now + 601)
        check(capped.nextCandidate([window, other], window: { $0 }, now: now + 602) == other, "Skipped card cannot starve another chat window")
        check(!capped.observe("same", promptID: window, now: now + 1201, onReclickLimit: { limits += 1 }), "Skip/cooldown cannot bypass exhausted credits")
        check(!capped.observe("same", promptID: window, now: now + 1801, onReclickLimit: { limits += 1 }), "Repeated cooldown cannot renew batches")
        check(limits == 1, "Flicker and skip/cooldown retain cap log flag")
        capped.observeEmptyWindows([window]); capped.interrupted(); capped.observeEmptyWindows([])
        check(!capped.observe("same", promptID: window, now: now + 1802), "Single empty frame plus gap does not clear cap")
        capped.observeEmptyWindows([window]); capped.observeEmptyWindows([window])
        check(!capped.observe("new", promptID: window, now: now + 1803) && capped.observe("new", promptID: window, now: now + 1804), "Confirmed absence clears budget")

        var uncertain = DetectionGate()
        uncertain.clicked(window, method: method, now: 0)
        uncertain.skipCard(window, method: method, now: 0)
        uncertain.interrupted() // pause/resume keeps skipped hold
        check(uncertain.isSkipping(window) && !uncertain.observe("card", promptID: window, now: 599), "Paused skipped card retains cooldown")
        check(!uncertain.observe("card", promptID: window, now: 600) && uncertain.observe("card", promptID: window, now: 601), "Uncertain card recovers after cooldown and stable pair")
        operations.primary = { throw ApprovalFailure("AXPress 未成功，结果未获确认") }
        var due = DetectionGate()
        due.clicked(window, method: method, now: 0)
        due.skipCard(window, method: method, now: 0)
        let dueRotation = (0..<4).map { _ in due.nextCandidate([window, other], window: { $0 }, now: 600)! }
        check(dueRotation == [other, other, window, window], "A fresh unstable window cannot starve a cooled card")
        let ambiguous = await ApprovalWorkflow.run(plan: plan, rules: rules, dryRun: false, operations: operations)
        if case .skipCard = ambiguous.abort { check(true, "Ambiguous AXPress remains quarantined") }
        else { check(false, "Ambiguous AXPress remains quarantined") }

        var status = ScanStatusLog()
        check(status.change("held", message: "候选全隔离") != nil, "All-isolated state logged")
        check(status.change("held", message: "候选全隔离") == nil, "Same state deduplicated")
        check(status.change("blocked", message: "等待 AX 命中") != nil, "Observation gap visible")
        check(status.change("held", message: "候选全隔离") != nil, "Flicker back to skipped visible")
        var fair = DetectionGate()
        check((0..<6).map { _ in fair.nextCandidate([window, other], window: { $0 }, now: 0)! } == [window, window, other, other, window, window], "Exposed chat windows receive stable pairs fairly")
        check(ExposedWindowOrder.rotated([1, 2, 3], offset: 4) == [2, 3, 1] && ExposedWindowOrder.rotated([Int](), offset: 1).isEmpty, "Bounded inspection rotates through all exposed windows")
        let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let context = ["Yo wants to control your computer", "拒绝"]
        check(RuntimeApprovalPolicy.selectAX(controls: [task, deny], texts: context, frame: frame, rules: rules).plan != nil, "Ordinary exposed-chat approval stays matchable")
        for sensitive in ["payment", "send message", "production approval", "购买", "发送邮件", "生产环境"] {
            check(RuntimeApprovalPolicy.selectAX(controls: [task, deny], texts: context + [sensitive], frame: frame, rules: rules).plan == nil, "Sensitive request not approved: \(sensitive)")
        }
        check(RuntimeApprovalPolicy.selectAX(controls: [task, task, deny], texts: context, frame: frame, rules: rules).plan == nil, "Multiple same-window cards stay fail-closed")
        let diagnostic = WindowIdentityDiagnostic(role: "AXWindow\n", subrole: "AXStandardWindow", axHash: 123, pid: 10, expectedCG: 12, matchedCG: nil, frame: frame).description
        check(diagnostic.contains("AXWindow ") && diagnostic.contains("AXStandardWindow") && diagnostic.contains("AXhash=123") && diagnostic.contains("候选CG=12") && diagnostic.contains("不可确认"), "Identity diagnostics contain both AX and CG evidence without assuming a CG match")

        var health = ScanHealth()
        let old = health.begin(now: 0)!
        check(health.begin(now: 1) == nil, "Only one active round")
        health.phase("输入前复核", ticket: old)
        check(health.active?.phase == "输入前复核", "Round phase tracked")
        health.invalidate()
        let next = health.begin(now: 2)!
        check(!health.accepts(old) && !health.finish(old, now: 3) && health.busy, "Stale round cannot release current busy flag")
        check(health.finish(next, now: 4) && !health.busy, "Current round releases busy")
        check(health.heartbeat(now: 4) != nil && health.heartbeat(now: 5) == nil && health.heartbeat(now: 304) != nil, "Health logging bounded to five minutes")
        let parent = RunPermit()
        let child = RunPermit(parent: parent, deadline: ProcessInfo.processInfo.systemUptime + 1)
        parent.cancel()
        check(!child.authorizeInput() && !child.inputMayHaveBeenSent, "Paused parent prevents late input")
        let expired = RunPermit(deadline: ProcessInfo.processInfo.systemUptime - 1)
        check(!expired.authorizeInput(), "Expired round cannot dispatch input")
        let inputPermit = RunPermit()
        check(inputPermit.authorizeInput() && inputPermit.inputMayHaveBeenSent, "Dispatch uncertainty recorded before action")
        let start = Date()
        do {
            _ = try await AsyncDeadline.run(seconds: 0.02) {
                try await Task.sleep(nanoseconds: 150_000_000)
                return 1
            }
            check(false, "Missing completion must time out")
        } catch is ScanTimeout { check(Date().timeIntervalSince(start) < 1, "Round deadline returns without awaiting stalled task") }
        let cancelled = RunPermit()
        let late = DeadlineProbe()
        do {
            _ = try await AsyncDeadline.run(seconds: 0.02, onTimeout: { cancelled.cancel() }) {
                try await Task.sleep(nanoseconds: 100_000_000)
                await late.record(cancelled.authorizeInput())
                return 2
            }
        } catch is ScanTimeout { }
        try await Task.sleep(nanoseconds: 180_000_000)
        let sent = await late.sent
        check(!sent, "Late completion cannot send input or overwrite timed-out result")
        print("Passed \(count) recovery/health/policy checks")
    }
}
actor DeadlineProbe {
    var sent = false
    func record(_ value: Bool) { sent = value }
}
