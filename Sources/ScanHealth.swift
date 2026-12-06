import Foundation

struct ScanTimeout: Error, LocalizedError {
    var errorDescription: String? { "扫描轮次超时，已取消旧代次并释放扫描占用" }
}

// An unstructured operation may finish late. Only one completion wins; never wait for a
// cancelled/unresponsive operation before returning the timeout to the UI actor.
final class DeadlineCompletion<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var timer: DispatchWorkItem?
    init(_ continuation: CheckedContinuation<Value, Error>) { self.continuation = continuation }
    func arm(after seconds: TimeInterval, error: Error = ScanTimeout(), timeout: @escaping @Sendable () -> Void) {
        let work = DispatchWorkItem { [self] in
            if resolve(.failure(error)) { timeout() }
        }
        lock.lock()
        if continuation != nil { timer = work } else { work.cancel() }
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0.001, seconds), execute: work)
    }
    @discardableResult func resolve(_ result: Result<Value, Error>) -> Bool {
        lock.lock()
        let saved = continuation
        continuation = nil
        let work = timer
        timer = nil
        lock.unlock()
        guard let saved else { return false }
        work?.cancel()
        saved.resume(with: result)
        return true
    }
}

enum AsyncDeadline {
    static func run<Value>(seconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void = {},
                           operation: @escaping () async throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let completion = DeadlineCompletion<Value>(continuation)
            completion.arm(after: seconds, timeout: onTimeout)
            Task {
                do { completion.resolve(.success(try await operation())) }
                catch { completion.resolve(.failure(error)) }
            }
        }
    }
}

struct ScanHealth {
    struct Ticket: Equatable { let generation: UInt64; let sequence: UInt64 }
    struct Round {
        let ticket: Ticket
        let startedAt: TimeInterval
        var phase = "读取界面"
    }
    static let roundTimeout: TimeInterval = 30
    static let heartbeatInterval: TimeInterval = 300
    private(set) var generation: UInt64 = 0
    private var sequence: UInt64 = 0
    private(set) var active: Round?
    private(set) var lastStartedAt: TimeInterval?
    private(set) var lastFinishedAt: TimeInterval?
    private(set) var completed: UInt64 = 0
    private var lastHeartbeat: TimeInterval?
    var busy: Bool { active != nil }
    mutating func begin(now: TimeInterval) -> Ticket? {
        guard active == nil else { return nil }
        sequence &+= 1
        let ticket = Ticket(generation: generation, sequence: sequence)
        active = Round(ticket: ticket, startedAt: now)
        lastStartedAt = now
        return ticket
    }
    func accepts(_ ticket: Ticket) -> Bool { active?.ticket == ticket && generation == ticket.generation }
    mutating func phase(_ value: String, ticket: Ticket) {
        if accepts(ticket) { active?.phase = value }
    }
    @discardableResult mutating func finish(_ ticket: Ticket, now: TimeInterval) -> Bool {
        guard accepts(ticket) else { return false }
        active = nil
        lastFinishedAt = now
        completed &+= 1
        return true
    }
    mutating func invalidate() {
        generation &+= 1
        active = nil
    }
    mutating func heartbeat(now: TimeInterval) -> String? {
        guard lastHeartbeat == nil || now - lastHeartbeat! >= Self.heartbeatInterval else { return nil }
        lastHeartbeat = now
        let phase = active.map { "\($0.phase)，已用 \(Int(max(0, now - $0.startedAt))) 秒" } ?? "空闲"
        return "扫描健康：代次 \(generation)，已开始 \(sequence) 轮、完成 \(completed) 轮；\(phase)；上轮起/止 \(lastStartedAt.map { String(Int($0)) } ?? "无")/\(lastFinishedAt.map { String(Int($0)) } ?? "无")（单调时钟秒）"
    }
}

struct ScanStatusLog {
    private(set) var key: String?
    mutating func change(_ newKey: String, message: String) -> String? {
        guard newKey != key else { return nil }
        key = newKey
        return message
    }
    mutating func reset() { key = nil }
}

struct WindowIdentityDiagnostic {
    let role: String?
    let subrole: String?
    let axHash: UInt64
    let pid: Int32?
    let expectedCG: UInt32?
    let matchedCG: UInt32?
    let frame: CGRect?
    var description: String {
        func clean(_ value: String?) -> String {
            String((value ?? "不可读").replacingOccurrences(of: "\n", with: " ").prefix(80))
        }
        let bounds = frame.map { "\(coordinateKey($0.minX)),\(coordinateKey($0.minY)),\(coordinateKey($0.width)),\(coordinateKey($0.height))" } ?? "不可读"
        return "role=\(clean(role)),subrole=\(clean(subrole)),AXhash=\(axHash),pid=\(pid.map(String.init) ?? "不可读"),候选CG=\(expectedCG.map(String.init) ?? "无"),同几何CG=\(matchedCG.map(String.init) ?? "不可确认（可能不在当前 Space）"),frame=\(bounds)"
    }
}

// Keep the established computer-control matcher and its ambiguity checks. Never broaden
// generic Allow to cover purchases, messaging or production approvals across other chats.
enum RuntimeApprovalPolicy {
    static func permits(_ texts: [String]) -> Bool {
        let text = ApprovalRules.normalize(texts.joined(separator: " "))
        let prohibited = ["purchase", "payment", "checkout", "buy now", "send message", "send email",
                          "production", "付款", "支付", "购买", "发消息", "发送消息", "发送邮件", "生产批准", "生产环境"]
        return !prohibited.contains { text.contains(ApprovalRules.normalize($0)) }
    }
    static func selectAX(controls: [ApprovalControl], texts: [String], frame: CGRect, rules: ApprovalRules) -> PlanResult {
        guard permits(texts) else { return .unsafe("检测到付款、发消息或生产相关内容，不自动批准") }
        return PromptPlanner.selectAX(controls: controls, texts: texts, frame: frame, rules: rules)
    }
    static func selectOCR(_ regions: [TextRegion], rules: ApprovalRules, frame: CGRect) -> PlanResult {
        guard permits(regions.filter { $0.confidence >= 0.4 }.map(\.text)) else {
            return .unsafe("检测到付款、发消息或生产相关内容，不自动批准")
        }
        return OCRMatcher.plan(regions, rules: rules, frame: frame)
    }
}

// Two successive rounds share the same start window, allowing the stable-pair gate to
// complete even when an unusually large AX tree consumes most of the round budget.
enum ExposedWindowOrder {
    static func rotated<T>(_ values: [T], offset: Int) -> [T] {
        guard !values.isEmpty else { return [] }
        let start = max(0, offset) % values.count
        return Array(values[start...]) + Array(values[..<start])
    }
}
