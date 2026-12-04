import CoreGraphics
import Foundation

@main
struct RunStateChecks {
    static func main() async throws {
        var settings = SettingsSnapshot(target: .init(bundleID: "example.agent", path: "/Applications/Agent.app"),
                                        recognitionMode: 1, detectOnly: false,
                                        buttonText: "Allow for this task", contextText: "control your computer")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ClickerStateStore(url: root.appendingPathComponent("state.json"))
        let initial = try store.load()
        precondition(initial == nil, "Missing state is safe for first launch")
        let armed = SavedClickerState(settings: settings, arming: .automatic, launchAtLogin: true)
        try store.save(armed)
        let restored = try ClickerStateStore(url: store.url).load()
        precondition(restored == armed && restored?.restorableMode == .automatic, "A different reader restores all saved values and automatic mode")

        let paused = SavedClickerState(settings: settings, arming: .paused, launchAtLogin: false)
        try store.save(paused)
        let afterPause = try store.load()
        precondition(afterPause == paused && afterPause?.restorableMode == .paused, "Pause and login off immediately replace armed state")
        try Data("bad JSON".utf8).write(to: store.url)
        do {
            _ = try store.load()
            preconditionFailure("Corrupt state must not enable recovery")
        } catch is DecodingError {}
        settings.detectOnly = true
        let dryRun = SavedClickerState(settings: settings, arming: .dryRun, launchAtLogin: true)
        try store.save(dryRun)
        let restoredDryRun = try store.load()
        precondition(restoredDryRun?.restorableMode == .dryRun, "Dry-run restarts in dry-run")
        precondition(SavedClickerState(settings: settings, arming: .automatic, launchAtLogin: true).restorableMode == .paused,
                     "Mismatched armed mode and checkbox fail closed")
        settings.target = nil
        precondition(SavedClickerState(settings: settings, arming: .dryRun, launchAtLogin: true).restorableMode == .paused,
                     "A missing target cannot restore armed")

        var lifecycle = RunLifecycle()
        lifecycle.requestedMode = .automatic
        lifecycle.suspend(.sleep)
        precondition(lifecycle.activeMode == nil && lifecycle.requestedMode == .automatic, "Sleep preserves arming intent while canceling scanning")
        let waking = lifecycle.resume(.sleep)
        let duplicateWake = lifecycle.resume(.sleep)
        precondition(waking == .automatic && duplicateWake == nil, "Wake resumes exactly once")
        lifecycle.requestedMode = .dryRun
        lifecycle.suspend(.sessionInactive)
        lifecycle.suspend(.sleep)
        let wakeWithInactiveSession = lifecycle.resume(.sleep)
        let activeSession = lifecycle.resume(.sessionInactive)
        precondition(wakeWithInactiveSession == nil && activeSession == .dryRun, "Wait for active user session and resume original mode")
        lifecycle.suspend(.sleep)
        lifecycle.requestedMode = .paused
        let wakeAfterPause = lifecycle.resume(.sleep)
        precondition(wakeAfterPause == nil && lifecycle.activeMode == nil, "A manual or global pause prevents wake restoration")

        let control = ApprovalControl(id: "button", label: "Allow for this task", rect: CGRect(x: 0, y: 0, width: 80, height: 20))
        let plan = ApprovalPlan(choice: .task, primary: control, anchor: control, fallback: control)
        var events: [String] = []
        var operations = ApprovalOperations(validate: {},
                                            primary: { throw ApprovalFailure("点击前允许选项发生变化") },
                                            readMenu: { .waiting },
                                            chooseMenu: { _ in events.append("selected") },
                                            dismissMenu: { events.append("dismissed") },
                                            fallback: { events.append("fallback") }, wait: {})
        let abort = await ApprovalWorkflow.run(plan: plan, rules: ApprovalRules(), dryRun: false, operations: operations)
        guard case .skipCard(let reason) = abort.abort else { preconditionFailure("Card revalidation must keep the run armed") }
        precondition(events.isEmpty && reason == "点击前允许选项发生变化", "The changed card dispatches no input and explains the skip")
        operations.validate = { throw ApprovalFailure("辅助功能权限失效", global: true) }
        let denied = await ApprovalWorkflow.run(plan: plan, rules: ApprovalRules(), dryRun: false, operations: operations)
        guard case .pauseRun = denied.abort else { preconditionFailure("Global permission failures must pause") }

        let skipped = PromptWindowIdentity(pid: 41, accessibilityID: 10)
        let later = PromptWindowIdentity(pid: 41, accessibilityID: 11)
        var gate = DetectionGate()
        gate.clicked(skipped, method: .accessibility)
        precondition(gate.nextCandidate([skipped, later], window: { $0 }) == later,
                     "A clicked window must not starve a later exposed window")
        precondition(gate.nextCandidate([skipped], window: { $0 }) == skipped,
                     "Continue observing a clicked window for its normal timeout")
        gate.skipCard(skipped, method: .accessibility)
        precondition(gate.nextCandidate([skipped], window: { $0 }) == nil,
                     "An uncertain input must never be selected for a retry")
        precondition(gate.isSkipping(skipped) && !gate.isSkipping(later), "A skipped card is quarantined and another window remains eligible")
        let laterFirst = gate.observe("later", promptID: later)
        let laterSecond = gate.observe("later", promptID: later)
        precondition(!laterFirst && laterSecond, "The next window still requires a new stable pair")
        gate.observeEmptyWindows([skipped])
        precondition(gate.isSkipping(skipped), "One absence cannot clear a skipped window")
        gate.observeEmptyWindows([skipped])
        precondition(!gate.isSkipping(skipped), "Two verified absences clear only the skipped window")

        print("PASS: 21 durable state, launch/wake recovery, and per-card abort checks")
    }
}
