import Foundation
import CoreGraphics

@main
struct RulesChecks {
    static func main() {
        let rules = ApprovalRules()
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            count += 1
        }
        check(rules.isButton("此任务内允许"), "Chinese exact button")
        check(rules.isButton("ALLOW FOR THIS TASK"), "English button")
        check(rules.isButton("此 任 务 内 允 许\n"), "OCR whitespace")
        check(!rules.isButton("始终允许"), "No other permission scope")
        check(!rules.isButton("允许"), "No generic Allow")
        check(!rules.isButton("不要点击此任务内允许"), "No substring button matches")
        check(rules.hasContext(["Yo wants to control your", "computer to perform actions"]), "Wrapped context")
        check(!rules.hasContext(["Your assistant wants to control your ..."]), "Truncated unrelated text insufficient")
        check(!ApprovalRules(buttonLabels: [], contextPhrases: []).isValid, "No empty matching rules")

        // Cover the six observed English variants, plus the full background-task card.
        let observedContexts = [
            "Your assistant wants to use computer control.",
            "Your assistant wants to control the computer.",
            "Your assistant wants to take control of your computer.",
            "Your assistant wants to control your computer.",
            "Your assistant wants to control your computer to perform actions you requested.",
            "Your assistant wants to control your computer to complete your request.",
            "Your assistant wants to control the computer.\n此任务来自 Muse 后台工作。"
        ]
        for (index, text) in observedContexts.enumerated() {
            check(rules.hasContext([text]), "Observed English context \(index + 1)")
            check(rules.hasContext(text.uppercased().components(separatedBy: " ")),
                  "Observed context survives case changes and separate OCR regions \(index + 1)")
            check(rules.hasContext([text.replacingOccurrences(of: " ", with: "\n\u{200B}")]),
                  "Observed context survives wrapping and zero-width spaces \(index + 1)")
        }
        for text in ["控制你的电脑", "控制您的电脑", "控制你的计算机", "控制您的计算机"] {
            check(rules.hasContext([text]), "Existing Chinese context: \(text)")
            check(rules.hasContext(text.map { String($0) }), "Chinese context across OCR regions: \(text)")
        }
        for text in [
            "Your assistant wants to use computer.",
            "Your assistant wants to control the microphone.",
            "Your assistant wants to take control of your ...",
            "此任务来自 Muse 后台工作。"
        ] {
            check(!rules.hasContext([text]), "Incomplete or unrelated context remains rejected: \(text)")
        }
        let customRules = ApprovalRules(contextPhrases: ["custom request text"])
        check(customRules.hasContext(["Custom request text"]), "Custom context phrases still apply")
        check(!customRules.hasContext([observedContexts[0]]), "Defaults do not override custom context phrases")

        func region(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 0.3, _ confidence: Float = 0.99) -> TextRegion {
            TextRegion(text: text, rect: CGRect(x: x, y: y, width: width, height: 0.035), confidence: confidence)
        }
        let allow = region("此任务内允许", 0.08, 0.04)
        let deny = region("拒绝", 0.52, 0.04, 0.12)
        let context = region("Yo wants to control your computer", 0.08, 0.29, 0.8)
        for (index, text) in observedContexts.enumerated() {
            let observed = region(text, 0.08, 0.29, 0.8)
            check(OCRMatcher.match([allow, deny, observed], rules: rules) != nil,
                  "Observed English context reaches OCR prompt matching \(index + 1)")
            check(OCRMatcher.match([allow, observed], rules: rules) == nil,
                  "Observed English context still requires Deny \(index + 1)")
        }
        check(OCRMatcher.match([allow, deny, context], rules: rules) != nil, "Complete prompt")
        check(OCRMatcher.match([allow, deny, region("wants to control your computer to", 0.08, 0.29, 0.8, 0.5)], rules: rules) != nil,
              "Real mixed-language screenshot context has confidence 0.5")
        check(OCRMatcher.match([allow, deny], rules: rules) == nil, "Context required")
        check(OCRMatcher.match([allow, context], rules: rules) == nil, "Deny required")
        check(OCRMatcher.match([allow, context, region("拒绝", 0.52, 0.6)], rules: rules) == nil, "Unrelated Deny row")
        check(OCRMatcher.match([allow, allow, context, deny], rules: rules) == nil, "Ambiguous buttons")
        check(OCRMatcher.match([region("此任务内允许", 0.08, 0.04, 0.3, 0.3), deny, context], rules: rules) == nil, "Low confidence")
        check(OCRMatcher.match([region("允许", 0.08, 0.04), deny, context], rules: rules) == nil, "Generic OCR Allow rejected")
        let rect = OCRMatcher.screenRect(for: allow, in: CGRect(x: -1000, y: 200, width: 800, height: 1000))
        check(abs(rect.midX - (-816)) < 0.01 && abs(rect.midY - 1142.5) < 0.01, "Retina-independent, negative display coordinates, Y flip")

        let prompt = PromptWindowIdentity(pid: 10, accessibilityID: 42)
        var gate = DetectionGate()
        check(!gate.observe("positionA", promptID: prompt), "First sample never clicks")
        check(gate.observe("positionA", promptID: prompt), "Second stable sample ready")
        gate.clicked(prompt, method: .accessibility)
        check(!gate.observe("positionA", promptID: prompt), "No repeat click")
        check(!gate.observe("positionB", promptID: prompt), "Moved prompt needs stable sample")
        check(!gate.observe("positionB", promptID: prompt), "Moving prompt never bypasses latch")
        gate.interrupted()
        check(!gate.observe("positionB", promptID: prompt), "App switch resets stability")
        check(!gate.observe("positionB", promptID: prompt), "App switch preserves latch")
        gate.absent()
        check(!gate.observe("positionB", promptID: prompt), "Single absence does not rearm")
        gate.absent()
        gate.absent()
        check(!gate.observe("positionB", promptID: prompt), "New prompt still needs stability")
        check(gate.observe("positionB", promptID: prompt), "Disappearance rearms next prompt")

        // Deterministic monotonic times: no sleeping or real application input.
        for method in [DetectionMethod.accessibility, .ocr] {
            let window = PromptWindowIdentity(pid: 20, accessibilityID: 50, cgWindowID: 60)
            let alias = PromptWindowIdentity(pid: 20, cgWindowID: 60)
            let other = PromptWindowIdentity(pid: 20, accessibilityID: 51, cgWindowID: 61)
            var timed = DetectionGate()
            var releases = 0
            func observe(_ key: String, at now: TimeInterval, in window: PromptWindowIdentity) -> Bool {
                timed.observe(key, promptID: window, now: now, onTimeoutRelease: { releases += 1 })
            }
            check(!observe("same", at: 99, in: window), "Timeout setup first observation")
            check(observe("same", at: 100, in: window), "Timeout setup stable pair")
            timed.clicked(window, method: method, now: 100)
            check(!observe("same", at: 124.999, in: alias), "No repeat before 25 seconds across AX/OCR identities")
            check(!observe("same", at: 125, in: alias), "Exactly 25 seconds still holds")
            check(releases == 0, "No premature timeout notification")
            check(!observe("same", at: 125.001, in: alias), "Timeout resets accumulated stable observations")
            check(releases == 1, "Timeout release notifies the log caller once")
            check(observe("same", at: 125.1, in: alias), "Second fresh stable observation rearms without any empty frame")
            check(releases == 1, "Released hold does not emit repeated timeout notifications")
            timed.clicked(alias, method: method, now: 126)
            check(!observe("same", at: 151, in: window), "New click refreshes the full 25-second hold")
            check(!observe("same", at: 151.001, in: window), "Next timeout also resets stability")
            check(!observe("moved", at: 151.1, in: window), "A changed prompt after timeout resets stability again")
            check(observe("moved", at: 151.2, in: window), "Changed prompt needs its own stable pair")
            check(releases == 2, "Each expired click hold produces one notification")

            timed.clicked(window, method: method, now: 200)
            timed.clicked(other, method: method, now: 220)
            check(!observe("first", at: 226, in: window), "Timeout applies to the observed window")
            check(observe("first", at: 226.1, in: window), "Observed window can rearm")
            check(!observe("other", at: 226.2, in: other), "Another window remains held")
            check(!observe("other", at: 226.3, in: other), "Timeout does not clear another window's fresh hold")
            check(releases == 3, "Unrelated hold is not released or logged")

            timed = DetectionGate()
            timed.clicked(window, method: method, now: 300)
            timed.interrupted() // Incomplete/blocked inspection never calls observe.
            check(releases == 3, "Interrupted inspection does not trigger timeout")
            check(!observe("after incomplete", at: 400, in: window), "Complete prompt after interruption starts fresh validation")
            timed.interrupted()
            check(!observe("after incomplete", at: 401, in: window), "Interruption after timeout resets stable count")
            check(observe("after incomplete", at: 402, in: window), "Two uninterrupted observations are still required")

            timed.clicked(window, method: method, now: 500)
            timed.skipCard(window, method: method, now: 500)
            check(timed.isSkipping(alias), "Skip marker follows the window identity")
            let beforeSkip = releases
            check(!observe("skipped", at: 700, in: alias), "Skipped hold cannot use the normal 25-second timeout")
            check(!observe("skipped", at: 701, in: alias), "Stable skipped prompt still cannot click")
            check(timed.isSkipping(window) && releases == beforeSkip, "Skipped hold is preserved without timeout notification")
            timed.observeEmptyWindows([window])
            check(timed.isSkipping(window), "One empty frame cannot release skipped hold")
            timed.observeEmptyWindows([window])
            check(!timed.isSkipping(window), "Original two-empty-frame path releases skipped hold")

            timed = DetectionGate()
            timed.clicked(window, method: method, now: 600)
            timed.observeEmptyWindows([window])
            check(!observe("empty once", at: 601, in: window), "One empty frame cannot release clicked hold")
            check(!observe("empty once", at: 602, in: window), "Clicked hold survives a single empty frame")
            timed.observeEmptyWindows([window])
            check(!observe("seen again", at: 603, in: window), "A positive sighting breaks the empty-window streak")
            timed.observeEmptyWindows([window])
            timed.observeEmptyWindows([window])
            check(!observe("empty twice", at: 604, in: window), "Confirmed empty-window release starts with first observation")
            check(observe("empty twice", at: 605, in: window), "Two consecutive empty windows release before timeout")

            timed = DetectionGate()
            timed.clicked(window, method: method, now: 700)
            timed.absent(axConfirmed: false)
            timed.absent(axConfirmed: false)
            check(!observe("absent", at: 701, in: window), "Absent release still requires stability")
            check(observe("absent", at: 702, in: window) == (method == .ocr), "OCR absence only releases OCR holds")
            timed.absent()
            timed.absent()
            check(!observe("AX absent", at: 703, in: window), "Confirmed absence resets stability")
            check(observe("AX absent", at: 704, in: window), "Original confirmed AX absence releases either method")
        }

        let permit = RunPermit()
        check(permit.isActive(), "Fresh permit")
        permit.cancel()
        check(!permit.isActive(), "Paused worker cannot click")
        // One initial click plus exactly five timeout re-clicks, with both pre/post-action latches.
        for method in [DetectionMethod.accessibility, .ocr] {
            let window = PromptWindowIdentity(pid: 50, accessibilityID: 70, cgWindowID: 80)
            let alias = PromptWindowIdentity(pid: 50, cgWindowID: 80)
            let other = PromptWindowIdentity(pid: 50, accessibilityID: 71, cgWindowID: 81)
            var capped = DetectionGate()
            var now: TimeInterval = 1_000
            var releases = 0
            var limits = 0
            func sample(_ content: String = "card A", key: String = "stable", in prompt: PromptWindowIdentity? = nil) -> Bool {
                capped.observe(key, promptID: prompt ?? window, contentKey: content, now: now,
                               onReclickLimit: { limits += 1 }, onTimeoutRelease: { releases += 1 })
            }
            func click(_ content: String = "card A", in prompt: PromptWindowIdentity? = nil) {
                capped.clicked(prompt ?? window, method: method, now: now)
                now += 0.2
                capped.clicked(prompt ?? window, method: method, now: now)
            }
            func exhaustRetries(_ content: String = "card A") {
                for retry in 1...5 {
                    now += 26
                    check(!sample(content, in: alias), "Retry \(retry) starts with a fresh stable pair")
                    now += 0.1
                    check(sample(content, in: alias), "Retry \(retry) remains eligible")
                    click(content)
                }
            }
            check(!sample() && sample(), "Initial card needs a stable pair")
            click()
            exhaustRetries()
            check(releases == 5 && limits == 0, "Five re-clicks exclude the initial click and completion refreshes")
            now += 26
            for offset in [0.0, 26.0, 1_000_000_000.0] {
                now += offset
                check(!sample(key: "moved", in: alias), "Movement and arbitrarily long waits cannot bypass the cap")
            }
            check(limits == 1 && releases == 5, "The cap logs exactly once without another timeout release")
            capped.interrupted()
            capped.suspend()
            check(!sample() && limits == 1, "Incomplete inspection and sleep retain the cap")
            check(capped.nextCandidate([window, other], window: { $0 }) == other,
                  "A capped window does not starve a new window")
            check(!sample(in: other) && sample(in: other), "Another identity with identical content is eligible")

            check(!sample("changed window text") && !sample("changed window text") && limits == 1,
                  "Content drift cannot create a fresh card budget without confirmed disappearance")
            check(!sample() && limits == 1, "Returning content retains the same single cap log")

            capped.observeEmptyWindows([window])
            check(!sample(), "One verified empty window cannot clear a cap")
            capped.observeEmptyWindows([window])
            check(!sample(), "Empty observations separated by a hit cannot clear a cap")
            capped.observeEmptyWindows([window])
            capped.observeEmptyWindows([window])
            check(!sample() && sample(), "Two consecutive verified empty windows clear counts for the next card")
            click()
            exhaustRetries()
            now += 26
            check(!sample() && limits == 2, "Disappearance restores all five re-clicks and a new cap log")
            capped.absent(axConfirmed: false)
            capped.absent(axConfirmed: false)
            check((!sample() && sample()) == (method == .ocr), "OCR absence clears only OCR retry budgets")
            capped.absent()
            capped.absent()
            check(!sample() && sample(), "Confirmed AX disappearance clears either retry budget")
            click()
            exhaustRetries()
            now += 26
            check(!sample() && limits == 3, "Global disappearance also restores the full budget")

            let beforeSkipReleases = releases
            capped.skipCard(window, method: method)
            now += 1_000_000_000
            check(!sample("new skipped content") && !sample("new skipped content") && limits == 3 && releases == beforeSkipReleases,
                  "Skipped cards retain quarantine without timeout releases or cap logs")
        }

        // Mirror the reported covered-window sequence for 13 would-be attempts, with drifting
        // AX metadata, isolated empty snapshots, unavailable OCR and arbitrarily long gaps.
        for method in [DetectionMethod.accessibility, .ocr] {
            let window = PromptWindowIdentity(pid: 55, accessibilityID: 75, cgWindowID: 85)
            let other = PromptWindowIdentity(pid: 55, accessibilityID: 76, cgWindowID: 86)
            var flickering = DetectionGate()
            var clicks = 0
            var releases = 0
            var limits = 0
            for cycle in 0..<13 {
                flickering.observeEmptyWindows([window]) // one transient empty snapshot is insufficient
                flickering.observeEmptyWindows([])       // the next incomplete scan supplies no evidence
                flickering.interrupted()                // "等待 AX 命中" / blocked OCR
                flickering.absent(axConfirmed: false)
                if method == .accessibility { flickering.absent(axConfirmed: false) }
                flickering.interrupted()
                let now = TimeInterval(100 + cycle * 90)
                let content = "same card; volatile AX window metadata \(cycle)"
                func sample(at now: TimeInterval) -> Bool {
                    flickering.observe("same approval action", promptID: window, contentKey: content, now: now,
                                       onReclickLimit: { limits += 1 }, onTimeoutRelease: { releases += 1 })
                }
                check(!sample(at: now), "Every hit after a gap needs a fresh stable pair, cycle \(cycle)")
                let ready = sample(at: now + 1)
                check(ready == (cycle < 6), "A flickering card permits exactly one initial click plus five retries")
                if ready {
                    flickering.clicked(window, method: method, now: now + 1)
                    flickering.clicked(window, method: method, now: now + 2)
                    clicks += 1
                }
            }
            check(clicks == 6 && releases == 5 && limits == 1,
                  "13 flickering cycles retain one budget, stop at six total clicks and log the cap once")
            flickering.observeEmptyWindows([other])
            flickering.observeEmptyWindows([other])
            check(!flickering.observe("same", promptID: window, contentKey: "further drift", now: 10_000,
                                     onReclickLimit: { limits += 1 }) && limits == 1,
                  "Another window's absence cannot reset the cap or its log marker")
            flickering.observeEmptyWindows([window])
            flickering.observeEmptyWindows([window])
            check(!flickering.observe("same", promptID: window, now: 10_001) &&
                  flickering.observe("same", promptID: window, now: 10_002),
                  "The same window is eligible again only after confirmed disappearance")
        }

        // The production content key excludes whole-window text, AX IDs, child order and position.
        do {
            let first = ApprovalControl(id: "ax-original", label: "Allow for this task",
                                        rect: CGRect(x: 10, y: 10, width: 80, height: 20))
            let changed = ApprovalControl(id: "ax-rebuilt", label: "ALLOW FOR THIS TASK",
                                          rect: CGRect(x: 300, y: 200, width: 80, height: 20))
            let deny = ApprovalControl(id: "deny", label: "Deny", rect: CGRect(x: 400, y: 200, width: 80, height: 20))
            func content(_ control: ApprovalControl, texts: [String]) -> String? {
                PromptPlanner.select(controls: [control, deny], texts: texts, rules: rules).plan?.contentKey
            }
            let originalTexts = ["Your assistant wants to control your computer", "Deny", "ax-id-1", "10:24:34"]
            let changingTexts = ["10:36:57", "ax-id-2", "Deny", "Your assistant wants to control your computer"]
            check(ApprovalRules.normalize(originalTexts.joined()) != ApprovalRules.normalize(changingTexts.joined()),
                  "Regression fixture reproduces the old whole-window fingerprint drift")
            check(content(first, texts: originalTexts) != nil &&
                  content(first, texts: originalTexts) == content(changed, texts: changingTexts),
                  "Validated approval content stays identical despite unrelated text, order, AX IDs and geometry")
        }

        // A failure known to have sent no input refunds only that attempt, retaining prior retries.
        do {
            let window = PromptWindowIdentity(pid: 60, accessibilityID: 90)
            var gate = DetectionGate()
            var now: TimeInterval = 100
            var limits = 0
            func observe() -> Bool {
                gate.observe("stable", promptID: window, contentKey: "same", now: now,
                             onReclickLimit: { limits += 1 })
            }
            check(!observe() && observe(), "No-input setup")
            gate.clicked(window, method: .accessibility, now: now)
            for _ in 1...4 {
                now += 26
                check(!observe() && observe(), "Four real retries remain available")
                gate.clicked(window, method: .accessibility, now: now)
            }
            now += 26
            check(!observe() && observe(), "Fifth retry is ready")
            gate.clicked(window, method: .accessibility, now: now)
            gate.skipFrame(window, primaryWasSent: false)
            check(!observe() && observe(), "No-input failure retries after a fresh stable pair")
            gate.clicked(window, method: .accessibility, now: now)
            now += 26
            check(!observe() && !observe() && limits == 1, "No-input recovery retains the four earlier retries")
        }

        print("PASS: \(count) rule, geometry, debounce, and cancellation checks")
    }
}
