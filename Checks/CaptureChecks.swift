import CoreGraphics
import Foundation

@main
struct CaptureChecks {
    static func main() async throws {
        let simulated = NSError(domain: "ScreenshotTest", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "simulated capture error"
        ])
        guard let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = context.makeImage() else {
            throw ApprovalFailure("Cannot create the in-memory test image")
        }

        try await expectFailure(containing: "simulated capture error") { complete in
            DispatchQueue.global(qos: .userInitiated).async { complete(nil, simulated) }
        }
        try await expectFailure(containing: "未返回图像") { $0(nil, nil) }
        try await expectFailure(containing: "simulated capture error") { $0(image, simulated) }
        let recovered = try await ScreenshotCapture.awaitImage { complete in
            complete(image, nil)
            complete(nil, simulated)
        }
        precondition(recovered.width == 1 && recovered.height == 1, "Valid image returned exactly once")

        do {
            _ = try await ScreenshotCapture.image(in: .null)
            preconditionFailure("Invalid geometry must not call the screen capture API")
        } catch let error as OCRFrameFailure {
            precondition(error.message.contains("截图范围无效"))
        }
        precondition(coordinateKey(CGFloat.nan) == "invalid" && coordinateKey(-0.5) == "0",
                     "Malformed coordinates cannot trap and valid values still truncate")

        let opener = ApprovalControl(id: "arrow", label: "⌄", rect: CGRect(x: 12, y: 24, width: 10, height: 10))
        let plan = ApprovalPlan(choice: .dropdown, primary: opener, anchor: opener, fallback: nil)
        let failure = OCRFrameFailure("截图回调未返回图像，已跳过本轮")
        var input: [String] = []
        var operations = ApprovalOperations(
            validate: {},
            primary: { input.append("opened") },
            readMenu: { throw failure },
            chooseMenu: { _ in input.append("selected") },
            dismissMenu: { input.append("dismissed") },
            fallback: { input.append("fallback") },
            wait: {})

        let afterOpening = await ApprovalWorkflow.run(plan: plan, rules: ApprovalRules(), dryRun: false, operations: operations)
        precondition(afterOpening.error == nil && afterOpening.skippedFrame?.primaryWasSent == true && input == ["opened"],
                     "A capture failure after opening a menu leaves it alone")

        input.removeAll()
        operations.primary = { throw failure }
        let beforeOpening = await ApprovalWorkflow.run(plan: plan, rules: ApprovalRules(), dryRun: false, operations: operations)
        precondition(beforeOpening.error == nil && beforeOpening.skippedFrame?.primaryWasSent == false && input.isEmpty,
                     "A capture failure before the first action sends no input")

        let prompt = PromptWindowIdentity(pid: 10, cgWindowID: 42)
        var gate = DetectionGate()
        gate.clicked(prompt, method: .ocr)
        gate.skipFrame(prompt, primaryWasSent: false)
        let firstAfterFailure = gate.observe("stable", promptID: prompt)
        let secondAfterFailure = gate.observe("stable", promptID: prompt)
        precondition(!firstAfterFailure && secondAfterFailure, "A skipped frame requires two fresh stable observations")
        gate.clicked(prompt, method: .ocr)
        gate.skipFrame(prompt, primaryWasSent: true)
        _ = gate.observe("stable", promptID: prompt)
        let whileLatched = gate.observe("stable", promptID: prompt)
        precondition(!whileLatched, "A capture failure must not release a latch after sending input")

        print("PASS: 10 capture callback, geometry, no-input recovery, and latch checks")
    }

    private static func expectFailure(containing text: String, _ capture: (@escaping ScreenshotCapture.Completion) -> Void) async throws {
        do {
            _ = try await ScreenshotCapture.awaitImage(capture)
            preconditionFailure("Invalid capture must not produce an image")
        } catch let error as OCRFrameFailure {
            precondition(error.message.contains(text), "Expected a descriptive OCR frame failure")
        }
    }
}
