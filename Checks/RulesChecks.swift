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
                timed.observe(key, promptID: window, now: now) { releases += 1 }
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
            timed.skipCard(window, method: method)
            check(timed.isSkipping(alias), "Skip marker follows the window identity")
            let beforeSkip = releases
            check(!observe("skipped", at: 1_000_000_000, in: alias), "Skipped hold never times out")
            check(!observe("skipped", at: 1_000_000_001, in: alias), "Stable skipped prompt still cannot click")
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
            check(!observe("empty twice", at: 603, in: window), "Empty-window release still starts with first observation")
            check(observe("empty twice", at: 604, in: window), "Original empty-window path can release before timeout")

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
        print("PASS: \(count) rule, geometry, debounce, and cancellation checks")
    }
}
