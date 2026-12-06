import ApplicationServices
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
            _ = try await ScreenshotCapture.awaitImage(timeout: 0.02) { _ in }
            preconditionFailure("Missing capture callback must expire")
        } catch let failure as ScanFrameFailure { precondition(failure.message.contains("截止")) }
        do {
            _ = try await ScreenshotCapture.awaitImage(timeout: 0.02) { complete in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) { complete(image, nil); complete(nil, simulated) }
            }
            preconditionFailure("A callback after expiry cannot return an image")
        } catch let failure as ScanFrameFailure { precondition(failure.message.contains("截止")) }
        try await Task.sleep(nanoseconds: 120_000_000)

        do {
            _ = try await ScreenshotCapture.image(in: .null)
            preconditionFailure("Invalid geometry must not call the screen capture API")
        } catch let error as ScanFrameFailure {
            precondition(error.message.contains("截图范围无效"))
        }
        precondition(coordinateKey(CGFloat.nan) == "invalid" && coordinateKey(-0.5) == "0",
                     "Malformed coordinates cannot trap and valid values still truncate")

        let opener = ApprovalControl(id: "arrow", label: "⌄", rect: CGRect(x: 12, y: 24, width: 10, height: 10))
        let plan = ApprovalPlan(choice: .dropdown, primary: opener, anchor: opener, fallback: nil)
        let failure = ScanFrameFailure("截图回调未返回图像，已跳过本轮")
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
        precondition(afterOpening.abort == nil && afterOpening.skippedFrame?.primaryWasSent == true && input == ["opened"],
                     "A capture failure after opening a menu leaves it alone")

        input.removeAll()
        operations.primary = { throw failure }
        let beforeOpening = await ApprovalWorkflow.run(plan: plan, rules: ApprovalRules(), dryRun: false, operations: operations)
        precondition(beforeOpening.abort == nil && beforeOpening.skippedFrame?.primaryWasSent == false && input.isEmpty,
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

        operations.validate = { throw ScanFrameFailure("AX 界面读取不完整，本轮停止操作") }
        let transient = await ApprovalWorkflow.run(plan: plan, rules: ApprovalRules(), dryRun: false, operations: operations)
        precondition(transient.skippedFrame?.primaryWasSent == false && transient.abort == nil && input.isEmpty,
                     "A transient revalidation failure before input permits another stable pair")
        operations.validate = {}
        operations.primary = { throw ApprovalFailure("AXPress 未成功，结果未获确认") }
        let uncertain = await ApprovalWorkflow.run(plan: plan, rules: ApprovalRules(), dryRun: false, operations: operations)
        guard case .skipCard = uncertain.abort, uncertain.skippedFrame == nil else {
            preconditionFailure("An ambiguous AXPress must still quarantine the card")
        }

        var attempts: [AXSnapshotBudget] = []
        func inspect(firstComplete: Bool, retryComplete: Bool, allowRetry: Bool = true) -> Bool {
            attempts.removeAll()
            return AXSnapshotBudget.inspect(mayRetry: { allowRetry }, isComplete: { $0 }) { budget in
                attempts.append(budget)
                return budget == .firstPass ? firstComplete : retryComplete
            }
        }
        precondition(AXSnapshotBudget.firstPass.seconds == 0.8 && AXSnapshotBudget.firstPass.elementLimit == 900 &&
                     AXSnapshotBudget.retry.seconds >= 3 &&
                     AXSnapshotBudget.firstPass.seconds + AXSnapshotBudget.retry.seconds <= 4 &&
                     AXSnapshotBudget.retry.elementLimit > AXSnapshotBudget.firstPass.elementLimit,
                     "The first pass is unchanged and the retry has larger bounded budgets")
        let complete = inspect(firstComplete: true, retryComplete: false)
        precondition(complete && attempts == [.firstPass], "Complete first pass never retries")
        let recoveredSnapshot = inspect(firstComplete: false, retryComplete: true)
        precondition(recoveredSnapshot && attempts == [.firstPass, .retry], "Incomplete first pass gets the larger budget immediately")
        let incomplete = inspect(firstComplete: false, retryComplete: false)
        precondition(!incomplete && attempts == [.firstPass, .retry], "Incomplete retry produces no third attempt")
        let cancelled = inspect(firstComplete: false, retryComplete: true, allowRetry: false)
        precondition(!cancelled && attempts == [.firstPass], "A cancelled scan does not retry")

        print("PASS: 14 capture callback, geometry, no-input recovery, and latch checks")
        print("PASS: 5 AX inspection budget and retry checks")
        checkDiscoveryRetry()
    }

    private static func checkDiscoveryRetry() {
        precondition(AXDiscoveryRetry.appTimeout == 0.12 && (2...3).contains(AXDiscoveryRetry.retryTimeout),
                     "Discovery preserves the initial app timeout and bounds the elevated timeout")

        var retries = 0
        func windows(_ first: (AXError, [Int]?), _ second: (AXError, [Int]?), mayRetry: Bool = true) -> [Int] {
            retries = 0
            return AXDiscoveryRetry.windows(mayRetry: { mayRetry }, read: { first }) {
                retries += 1
                return second
            }
        }
        let initialWindows = windows((.success, [1]), (.success, [2]))
        precondition(initialWindows == [1] && retries == 0, "A nonempty first list never retries")
        let fromEmpty = windows((.success, []), (.success, [2]))
        precondition(fromEmpty == [2] && retries == 1, "An empty first list gets one elevated read")
        let fromTimeout = windows((.cannotComplete, nil), (.success, [2]))
        precondition(fromTimeout == [2] && retries == 1, "An AX timeout gets one elevated read")
        let noWindows = windows((.noValue, nil), (.success, [2]))
        precondition(noWindows.isEmpty && retries == 0, "An explicit AX no-value response does not retry")
        let stopped = windows((.cannotComplete, nil), (.success, [2]), mayRetry: false)
        precondition(stopped.isEmpty && retries == 0, "Discovery does not retry for a stopped target or run")
        let failedWindows = windows((.cannotComplete, nil), (.failure, nil))
        precondition(failedWindows.isEmpty && retries == 1, "A failed retry yields no windows and no third read")

        func frame(_ first: CGRect?, _ second: CGRect?, mayRetry: Bool = true) -> CGRect? {
            retries = 0
            return AXDiscoveryRetry.frame(mayRetry: { mayRetry }, read: { first }) {
                retries += 1
                return second
            }
        }
        let bounds = CGRect(x: 10, y: 20, width: 200, height: 150)
        let initialFrame = frame(bounds, nil)
        precondition(initialFrame == bounds && retries == 0, "A usable first frame never retries")
        let recoveredFrame = frame(nil, bounds)
        precondition(recoveredFrame == bounds && retries == 1, "A missing frame gets one elevated read")
        let replacedFrame = frame(.zero, bounds)
        precondition(replacedFrame == bounds && retries == 1, "An unusable first frame can recover on retry")
        let failedFrame = frame(nil, .zero)
        precondition(failedFrame == nil && retries == 1, "An unusable retry frame skips the window")
        let cancelledFrame = frame(nil, bounds, mayRetry: false)
        precondition(cancelledFrame == nil && retries == 0, "A cancelled run does not retry the frame")
        print("PASS: 12 AX discovery timeout and retry checks")
    }

    private static func expectFailure(containing text: String, _ capture: (@escaping ScreenshotCapture.Completion) -> Void) async throws {
        do {
            _ = try await ScreenshotCapture.awaitImage(capture)
            preconditionFailure("Invalid capture must not produce an image")
        } catch let error as ScanFrameFailure {
            precondition(error.message.contains(text), "Expected a descriptive OCR frame failure")
        }
    }
}
