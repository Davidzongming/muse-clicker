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

        func region(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 0.3, _ confidence: Float = 0.99) -> TextRegion {
            TextRegion(text: text, rect: CGRect(x: x, y: y, width: width, height: 0.035), confidence: confidence)
        }
        let allow = region("此任务内允许", 0.08, 0.04)
        let deny = region("拒绝", 0.52, 0.04, 0.12)
        let context = region("Yo wants to control your computer", 0.08, 0.29, 0.8)
        check(OCRMatcher.match([allow, deny, context], rules: rules) != nil, "Complete prompt")
        check(OCRMatcher.match([allow, deny, region("wants to control your computer to", 0.08, 0.29, 0.8, 0.5)], rules: rules) != nil,
              "Real mixed-language screenshot context has confidence 0.5")
        check(OCRMatcher.match([allow, deny], rules: rules) == nil, "Context required")
        check(OCRMatcher.match([allow, context], rules: rules) == nil, "Deny required")
        check(OCRMatcher.match([allow, context, region("拒绝", 0.52, 0.6)], rules: rules) == nil, "Unrelated Deny row")
        check(OCRMatcher.match([allow, allow, context, deny], rules: rules) == nil, "Ambiguous buttons")
        check(OCRMatcher.match([region("此任务内允许", 0.08, 0.04, 0.3, 0.3), deny, context], rules: rules) == nil, "Low confidence")
        check(OCRMatcher.match([region("允许", 0.08, 0.04), deny, context], rules: rules) == nil, "Generic OCR Allow rejected")
        let point = OCRMatcher.screenPoint(for: allow, in: CGRect(x: -1000, y: 200, width: 800, height: 1000))
        check(abs(point.x - (-816)) < 0.01 && abs(point.y - 1142.5) < 0.01, "Retina-independent, negative display coordinates, Y flip")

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

        let permit = RunPermit()
        check(permit.isActive(), "Fresh permit")
        permit.cancel()
        check(!permit.isActive(), "Paused worker cannot click")
        print("PASS: \(count) rule, geometry, debounce, and cancellation checks")
    }
}
