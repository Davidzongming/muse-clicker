import Foundation
import CoreGraphics

final class FakeOperations {
    var events: [String] = []
    var observations: [MenuObservation] = []
    var reads = 0
    var validations = 0
    var failValidation: Int?
    var chooseFails = false
    var errorMessage = "窗口移动、提示消失或暂停"
    var operations: ApprovalOperations {
        ApprovalOperations(
            validate: {
                self.validations += 1
                if self.failValidation == self.validations { throw ApprovalFailure(self.errorMessage) }
            },
            primary: { self.events.append("primary") },
            readMenu: {
                self.events.append("read")
                let index = min(self.reads, max(0, self.observations.count - 1)); self.reads += 1
                return self.observations.isEmpty ? .waiting : self.observations[index]
            },
            chooseMenu: { control in
                if self.chooseFails { throw ApprovalFailure("菜单项改变") }
                self.events.append("choose:\(control.label)")
            },
            dismissMenu: { self.events.append("dismiss") },
            fallback: { self.events.append("fallback") },
            wait: {})
    }
}

@main
struct WorkflowChecks {
    static func main() async throws {
        let rules = ApprovalRules()
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message); count += 1
        }
        let context = ["Yo wants to control your computer", "拒绝"]
        let task = ApprovalControl(id: "task", label: "此任务内允许", rect: CGRect(x: 80, y: 400, width: 220, height: 40))
        let deny = ApprovalControl(id: "deny", label: "拒绝", rect: CGRect(x: 520, y: 400, width: 100, height: 40), kind: .other)
        let arrow = ApprovalControl(id: "arrow", label: "chevron.down", rect: CGRect(x: 308, y: 400, width: 28, height: 40), kind: .arrow)
        let direct = ApprovalControl(id: "always", label: "Always Allow", rect: CGRect(x: 350, y: 400, width: 150, height: 40))
        func select(_ controls: [ApprovalControl], _ texts: [String]? = nil) -> PlanResult {
            PromptPlanner.select(controls: controls, texts: texts ?? context, rules: rules)
        }
        let taskPlan = select([task, deny]).plan!
        let dropPlan = select([task, deny, arrow]).plan!
        let directPlan = select([task, deny, arrow, direct]).plan!
        let targetWindow = WindowRecord(id: 1, pid: 10, frame: CGRect(x: 0, y: 0, width: 720, height: 600))
        let cover = WindowRecord(id: 2, pid: 11, frame: CGRect(x: 100, y: 350, width: 420, height: 350))
        let covered = targetWindow.desktopState(in: [cover, targetWindow], frontmostPID: cover.pid)
        check(covered.isCovered && !covered.targetIsFrontmost, "Background window records its occlusion")
        check(covered.allows(.accessibility) && !covered.allows(.ocr), "Covered background window admits only AX")
        check(covered.description.contains("后台应用") && covered.description.contains("窗口被遮挡"), "Dry-run visibility wording")
        let backgroundUncovered = targetWindow.desktopState(in: [targetWindow], frontmostPID: cover.pid)
        check(!backgroundUncovered.isCovered && !backgroundUncovered.allows(.ocr), "Uncovered background still prohibits OCR input")
        let foregroundVisible = targetWindow.desktopState(in: [targetWindow, cover], frontmostPID: targetWindow.pid)
        check(foregroundVisible.allows(.ocr), "Foreground uncovered permits OCR fallback")
        let foregroundCovered = targetWindow.desktopState(in: [cover, targetWindow], frontmostPID: targetWindow.pid)
        check(!foregroundCovered.allows(.ocr), "Foreground with an overlapping window prohibits OCR")
        let ownMenu = WindowRecord(id: 3, pid: targetWindow.pid, frame: cover.frame)
        check(targetWindow.desktopState(in: [ownMenu, targetWindow], frontmostPID: targetWindow.pid,
                                        ignoring: [ownMenu.id]).allows(.ocr), "Verified own popup can overlap prompt")
        check(!targetWindow.desktopState(in: [cover, ownMenu, targetWindow], frontmostPID: targetWindow.pid,
                                         ignoring: [ownMenu.id]).allows(.ocr), "Own popup exception does not allow foreign occlusion")
        var backgroundCandidates = WindowCandidates<ApprovalPlan>()
        if covered.allows(.accessibility) {
            // The first tree is ambiguous, the second has a menu, the third has direct Always.
            for controls in [[task, task, deny], [task, arrow, deny], [direct, deny]] {
                if let plan = select(controls).plan { backgroundCandidates.consider(plan) }
            }
        }
        check(backgroundCandidates.values.first?.choice == .dropdown && backgroundCandidates.values.count == 2,
              "Covered AX scan selects the first valid window and counts later matches")
        check(taskPlan.choice == .task, "Task fallback when no Always or dropdown")
        check(dropPlan.choice == .dropdown, "Dropdown before task")
        check(directPlan.choice == .always, "Direct Always before dropdown and task")
        check(rules.isAlways("始终允许") && rules.isAlways("ALWAYS ALLOW"), "Chinese and English exact Always")
        check(!rules.isAlways("不要始终允许") && !rules.isAlways("Always allow all apps"), "No substring Always")
        check(select([task, deny, arrow], ["拒绝"]).plan == nil, "Context still required")
        check(select([task, arrow], ["wants to control your computer"]).plan == nil, "Deny still required")
        check(select([task, task, deny, direct]).plan == nil, "Ambiguous task never overridden by Always")
        check(select([task, deny, direct, direct]).plan == nil, "Ambiguous Always rejected")
        let verticalOption = ApprovalControl(id: "radio", label: "始终允许", rect: CGRect(x: 80, y: 340, width: 150, height: 24))
        check(select([task, deny, verticalOption]).plan?.choice == .always, "AX direct radio/option can be above action row")
        var disabled = direct; disabled.actionable = false
        check(select([task, deny, disabled]).plan == nil, "Disabled Always does not downgrade")
        var unsureArrow = arrow; unsureArrow.actionable = false
        check(select([task, deny, unsureArrow]).plan == nil, "Uncertain arrow does not downgrade")
        var secondArrow = arrow
        secondArrow = ApprovalControl(id: "arrow2", label: "▼", rect: CGRect(x: 340, y: 400, width: 20, height: 40), kind: .arrow)
        check(select([task, deny, arrow, secondArrow]).plan == nil, "Multiple dropdowns rejected")
        let unrelated = ApprovalControl(id: "unrelated", label: "▼", rect: CGRect(x: 308, y: 220, width: 28, height: 30), kind: .arrow)
        check(select([task, deny, unrelated]).plan?.choice == .task, "Unrelated description dropdown ignored")
        var nativeMenu = task; nativeMenu.kind = .menuButton
        check(select([nativeMenu, deny]).plan?.choice == .dropdown, "Native AXMenuButton semantics")
        let generic = ApprovalControl(id: "generic", label: "允许", rect: task.rect)
        check(select([generic, deny]).plan == nil, "Generic Allow never approves task")
        let genericPlan = select([generic, deny, arrow]).plan!
        check(genericPlan.choice == .dropdown && genericPlan.fallback == nil, "Generic Allow can anchor dropdown without unsafe fallback")

        let menuItem = ApprovalControl(id: "menu-always", label: "始终允许", rect: CGRect(x: 200, y: 450, width: 180, height: 30), kind: .menuItem)
        let otherItem = ApprovalControl(id: "menu-task", label: "此任务内允许", rect: CGRect(x: 200, y: 490, width: 180, height: 30), kind: .menuItem)
        let menu = MenuSnapshot(id: "menu", controls: [menuItem, otherItem], bounds: CGRect(x: 190, y: 445, width: 210, height: 90))
        let missing = MenuSnapshot(id: "menu", controls: [otherItem], bounds: menu.bounds)
        let matchedMenuItem = try menu.always(rules: rules)
        let missingMenuItem = try missing.always(rules: rules)
        check(matchedMenuItem?.label == "始终允许", "Exact menu match")
        check(missingMenuItem == nil, "Verified missing Always")

        for plan in [taskPlan, dropPlan, directPlan] {
            let fake = FakeOperations()
            let report = await ApprovalWorkflow.run(plan: plan, rules: rules, dryRun: true, operations: fake.operations)
            check(fake.events.isEmpty && fake.validations == 0, "Dry-run has zero side effects for \(plan.choice)")
            check(report.logs.contains(where: { $0.contains(plan.choice.rawValue) }), "Dry-run names intended choice")
        }
        let directFake = FakeOperations()
        let directReport = await ApprovalWorkflow.run(plan: directPlan, rules: rules, dryRun: false, operations: directFake.operations)
        check(directFake.events == ["primary"] && directReport.choice == .always, "Direct Always never opens menu")
        let taskFake = FakeOperations()
        let taskReport = await ApprovalWorkflow.run(plan: taskPlan, rules: rules, dryRun: false, operations: taskFake.operations)
        check(taskFake.events == ["primary"] && taskReport.choice == .task, "Task only path")

        // Expiry only rearms the gate; the original workflow must still validate before input.
        let timeoutWindow = PromptWindowIdentity(pid: 30, accessibilityID: 80)
        var timeoutGate = DetectionGate()
        timeoutGate.clicked(timeoutWindow, method: .accessibility, now: 100)
        check(!timeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 126), "Expired hold starts a new stable pair")
        check(timeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 127), "Expired hold requires second stable observation")
        timeoutGate.clicked(timeoutWindow, method: .accessibility, now: 127)
        let timeoutFailure = FakeOperations(); timeoutFailure.failValidation = 1
        let timeoutReport = await ApprovalWorkflow.run(plan: taskPlan, rules: rules, dryRun: false, operations: timeoutFailure.operations)
        check(timeoutReport.skippedFrame?.primaryWasSent == false && timeoutFailure.validations == 1 && timeoutFailure.events.isEmpty,
              "Failed original pre-click validation after timeout sends no input")
        _ = timeoutGate.preflightFailed(timeoutWindow, method: .accessibility, now: 127)
        check(!timeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 128) &&
              !timeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 129) &&
              timeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 130),
              "Known unsent validation backs off then requires two fresh observations")

        var successfulTimeoutGate = DetectionGate()
        successfulTimeoutGate.clicked(timeoutWindow, method: .accessibility, now: 200)
        check(!successfulTimeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 226) &&
              successfulTimeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 227),
              "Successful retry also requires two stable observations after expiry")
        successfulTimeoutGate.clicked(timeoutWindow, method: .accessibility, now: 227)
        let timeoutSuccess = FakeOperations()
        let timeoutSuccessReport = await ApprovalWorkflow.run(plan: taskPlan, rules: rules, dryRun: false, operations: timeoutSuccess.operations)
        check(timeoutSuccessReport.choice == .task && timeoutSuccess.validations == 1 && timeoutSuccess.events == ["primary"],
              "Successful timeout retry passes original validation and sends exactly one action")
        successfulTimeoutGate.clicked(timeoutWindow, method: .accessibility, now: 230)
        check(!successfulTimeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 253),
              "Successful completion refreshes the pre-action timestamp after workflow delay")
        check(!successfulTimeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 255),
              "Successful completion preserves the full 25-second hold")
        check(!successfulTimeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 255.001) &&
              successfulTimeoutGate.observe(taskPlan.stableKey, promptID: timeoutWindow, now: 255.1),
              "Refreshed completion hold also requires a new stable pair after expiry")

        let success = FakeOperations(); success.observations = [.visible(menu), .visible(menu)]
        let successReport = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: success.operations)
        check(successReport.abort == nil && successReport.choice == .dropdown, "Menu Always selected")
        check(success.events == ["primary", "read", "read", "choose:始终允许"], "Open then two stable reads then select")
        let noAlways = FakeOperations(); noAlways.observations = [.visible(missing), .visible(missing), .closed, .closed]
        let missingReport = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: noAlways.operations)
        check(missingReport.abort == nil && missingReport.choice == .task, "Missing Always falls back")
        check(noAlways.events == ["primary", "read", "read", "dismiss", "read", "read", "fallback"], "Dismiss and confirm closed before fallback")
        let noFallback = FakeOperations(); noFallback.observations = noAlways.observations
        let noFallbackReport = await ApprovalWorkflow.run(plan: genericPlan, rules: rules, dryRun: false, operations: noFallback.operations)
        check(noFallbackReport.abort != nil && !noFallback.events.contains("fallback"), "No task button never guesses generic Allow")
        let stuck = FakeOperations(); stuck.observations = [.visible(missing)]
        let stuckReport = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: stuck.operations)
        check(stuckReport.abort != nil && !stuck.events.contains("fallback"), "Menu still open blocks fallback")
        let unknown = FakeOperations()
        let unknownReport = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: unknown.operations)
        check(unknownReport.abort != nil && unknown.events.filter { $0 == "read" }.count == 8, "Bounded wait for unknown menu")
        check(!unknown.events.contains("dismiss") && !unknown.events.contains("fallback"), "Unknown menu never guesses or closes blindly")

        for failure in 1...4 {
            let fake = FakeOperations(); fake.observations = [.visible(menu)]; fake.failValidation = failure
            let report = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: fake.operations)
            check((report.abort != nil || report.skippedFrame != nil) && !fake.events.contains(where: { $0.hasPrefix("choose:") }), "Movement/lost prompt/pause blocks menu step \(failure)")
        }
        for failure in 4...7 {
            let fake = FakeOperations(); fake.observations = noAlways.observations; fake.failValidation = failure
            let report = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: fake.operations)
            check(report.abort != nil && !fake.events.contains("fallback"), "Revalidation blocks fallback step \(failure)")
        }
        let changed = FakeOperations(); changed.observations = [.visible(menu)]; changed.chooseFails = true
        let changedReport = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: changed.operations)
        check(changedReport.abort != nil && !changed.events.contains("fallback"), "Changed item does not fall through")
        let ambiguousMenu = MenuSnapshot(id: "menu", controls: [menuItem, menuItem], bounds: menu.bounds)
        let ambiguous = FakeOperations(); ambiguous.observations = [.visible(ambiguousMenu)]
        let ambiguousReport = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: ambiguous.operations)
        check(ambiguousReport.abort != nil && ambiguous.events == ["primary", "read"], "Duplicate menu item stops")
        var unreadable = menu; unreadable.complete = false
        let incomplete = FakeOperations(); incomplete.observations = [.visible(unreadable)]
        let incompleteReport = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: incomplete.operations)
        check(incompleteReport.abort != nil, "Incomplete menu never fallback")
        let unstable = FakeOperations(); unstable.observations = [.visible(menu), .visible(missing), .visible(menu), .visible(missing), .visible(menu), .visible(missing), .visible(menu), .visible(missing)]
        let unstableReport = await ApprovalWorkflow.run(plan: dropPlan, rules: rules, dryRun: false, operations: unstable.operations)
        check(unstableReport.abort != nil && !unstable.events.contains("dismiss"), "Unstable menu skipped")

        let frame = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        func text(_ label: String, _ rect: CGRect, confidence: Float = 0.99) -> TextRegion {
            TextRegion(text: label, rect: CGRect(x: rect.minX / 1000, y: 1 - rect.maxY / 1000, width: rect.width / 1000, height: rect.height / 1000), confidence: confidence)
        }
        let contextText = text("wants to control your computer", CGRect(x: 80, y: 180, width: 600, height: 30), confidence: 0.5)
        let base = [text(task.label, task.rect), text(deny.label, deny.rect), contextText]
        check(OCRMatcher.plan(base, rules: rules, frame: frame).plan?.choice == .task, "OCR task path")
        let arrowText = text("▼", arrow.rect)
        check(OCRMatcher.plan(base + [arrowText], rules: rules, frame: frame).plan?.choice == .dropdown, "OCR arrow text and position")
        check(OCRMatcher.plan(base + [arrowText, text(direct.label, direct.rect)], rules: rules, frame: frame).plan?.choice == .always, "OCR direct priority")
        check(OCRMatcher.plan(base + [text("▼", arrow.rect, confidence: 0.5)], rules: rules, frame: frame).plan == nil, "OCR unsure arrow skips task fallback")
        check(OCRMatcher.plan(base + [text("▼", arrow.rect, confidence: 0.3)], rules: rules, frame: frame).plan == nil, "Very low confidence arrow never appears absent")
        check(OCRMatcher.plan(base + [text("始终允许", direct.rect, confidence: 0.3)], rules: rules, frame: frame).plan == nil, "Uncertain direct Always never downgrades to task")
        check(OCRMatcher.plan(base + [text("▼", unrelated.rect)], rules: rules, frame: frame).plan?.choice == .task, "OCR unrelated dropdown ignored")
        let baseline = base.map { ApprovalControl(id: $0.text, label: $0.text, rect: OCRMatcher.screenRect(for: $0, in: frame)) }
        func menuObservation(_ regions: [TextRegion], overlay: Bool = false, owned: Bool = true) -> MenuObservation {
            OCRMenuMatcher.observe(regions: regions, frame: frame, baseline: baseline, anchor: arrow.rect,
                                   hasNewOverlay: overlay, rules: rules, owned: { _ in owned })
        }
        if case .visible(let snapshot) = menuObservation(base + [text(menuItem.label, menuItem.rect)]) {
            let item = try snapshot.always(rules: rules)
            check(item != nil, "OCR newly appeared Always near arrow")
        } else { check(false, "OCR menu should be visible") }
        if case .closed = menuObservation(base) { check(true, "Baseline text is not menu") } else { check(false, "Baseline must be closed") }
        if case .waiting = menuObservation(base, overlay: true) { check(true, "Unreadable new overlay unknown") } else { check(false, "Overlay not closed") }
        if case .waiting = menuObservation(base + [text("不确定的选项", otherItem.rect)]) { check(true, "Unknown option never missing") } else { check(false, "Unknown option must wait") }
        if case .waiting = menuObservation(base + [text(menuItem.label, menuItem.rect)], owned: false) { check(true, "Foreign window text blocks selection and closed inference") } else { check(false, "Foreign option must not select or imply closed menu") }
        if case .visible(let snapshot) = menuObservation(base + [text(menuItem.label, menuItem.rect, confidence: 0.3)]) {
            do { _ = try snapshot.always(rules: rules); check(false, "Low confidence Always must throw") }
            catch { check(true, "Low confidence Always blocks fallback") }
        } else { check(false, "Low confidence Always must remain uncertain") }

        print("PASS: \(count) priority, AX/OCR planning, menu transaction, dry-run, and revalidation checks")
    }
}
