import Foundation
import CoreGraphics

extension CGRect {
    var hasUsableBounds: Bool {
        !isNull && !isInfinite && width > 0 && height > 0 &&
            [minX, minY, maxX, maxY, width, height].allSatisfy(\.isFinite)
    }
}

func coordinateKey(_ coordinate: CGFloat) -> String {
    Int(exactly: coordinate.rounded(.towardZero)).map { String($0) } ?? "invalid"
}

struct ApprovalRules: Equatable, Sendable {
    var buttonLabels = ["此任务内允许", "Allow for this task", "Allow in this task"]
    // Match the observed request cores regardless of assistant spelling or trailing task text.
    var contextPhrases = [
        "wants to control your computer",
        "wants to use computer control",
        "wants to control the computer",
        "wants to take control of your computer",
        "控制你的电脑",
        "控制您的电脑",
        "控制你的计算机",
        "控制您的计算机"
    ]
    static let alwaysLabels = ["始终允许", "Always Allow"]
    static let denyLabels = ["拒绝", "Deny", "Don't allow", "Don’t allow", "不允许"]
    static let chevrons = ["⌄", "▾", "▼", "˅", "⌵", "∨"]
    static let axArrowLabels = chevrons + ["chevron.down", "展开菜单", "显示菜单", "show menu", "show options"]

    static func normalize(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.lowercased()
            .filter { !$0.isWhitespace && !$0.isNewline && $0 != "\u{200B}" }
    }
    static func split(_ value: String) -> [String] {
        value.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    static func equals(_ text: String, _ labels: [String]) -> Bool { labels.contains { normalize($0) == normalize(text) } }
    func isButton(_ text: String) -> Bool { Self.equals(text, buttonLabels) }
    func isAlways(_ text: String) -> Bool { Self.equals(text, Self.alwaysLabels) }
    func isAllowFamily(_ text: String) -> Bool { isButton(text) || isAlways(text) || Self.equals(text, ["允许", "Allow"]) }
    func hasContext(_ texts: [String]) -> Bool {
        let joined = Self.normalize(texts.joined(separator: " "))
        return contextPhrases.contains { !Self.normalize($0).isEmpty && joined.contains(Self.normalize($0)) }
    }
    func hasDeny(_ texts: [String]) -> Bool { texts.contains { Self.equals($0, Self.denyLabels) } }
    var isValid: Bool { !buttonLabels.isEmpty && !contextPhrases.isEmpty && !buttonLabels.contains(where: isAlways) }
}

enum ApprovalChoice: String, Sendable { case always = "始终允许", dropdown = "下拉里的始终允许", task = "此任务内允许" }
enum ControlKind: Sendable { case button, menuButton, arrow, menuItem, other }

struct ApprovalControl: Sendable {
    let id: String
    let label: String
    let rect: CGRect // Always global or local top-left coordinates, never Vision coordinates.
    var kind: ControlKind = .button
    var actionable = true
    var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
}

struct ApprovalPlan: Sendable {
    let choice: ApprovalChoice
    let primary: ApprovalControl
    let anchor: ApprovalControl
    let fallback: ApprovalControl?
    var description: String {
        choice == .dropdown ? "会点：下拉里的始终允许（展开后复核；没有则关菜单，再选此任务内允许）" : "会点：\(choice.rawValue)"
    }
    // Only validated approval options identify content; whole-window AX metadata is volatile.
    var contentKey: String {
        "\(choice.rawValue):\(ApprovalRules.normalize(anchor.label)):\(fallback.map { ApprovalRules.normalize($0.label) } ?? "")"
    }
    var stableKey: String {
        "\(choice.rawValue):\(ApprovalRules.normalize(primary.label)):\(coordinateKey(primary.center.x / 6)):\(coordinateKey(primary.center.y / 6))"
    }
}

enum PlanResult {
    case found(ApprovalPlan), absent, unsafe(String)
    var plan: ApprovalPlan? { if case .found(let value) = self { return value }; return nil }
}

enum DetectionMethod: String { case accessibility = "辅助功能", ocr = "文字识别" }

struct DesktopWindowState {
    let targetIsFrontmost: Bool
    let isCovered: Bool
    var isOnCurrentDesktop = true

    func allows(_ method: DetectionMethod) -> Bool {
        method == .accessibility || (isOnCurrentDesktop && targetIsFrontmost && !isCovered)
    }

    var description: String {
        let appState = targetIsFrontmost ? "前台应用" : "后台应用"
        guard isOnCurrentDesktop else { return "\(appState) · 窗口不在当前桌面或无法确认" }
        return "\(appState) · \(isCovered ? "窗口被遮挡" : "窗口未被遮挡")"
    }
}

struct WindowRecord {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect

    func desktopState(in windows: [WindowRecord], frontmostPID: pid_t?, ignoring overlays: Set<CGWindowID> = []) -> DesktopWindowState {
        guard windows.contains(where: { $0.id == id }) else {
            return DesktopWindowState(targetIsFrontmost: frontmostPID == pid, isCovered: false, isOnCurrentDesktop: false)
        }
        let above = windows.prefix { $0.id != id }
        let covered = above.contains {
            !overlays.contains($0.id) && $0.frame.intersects(frame)
        }
        return DesktopWindowState(targetIsFrontmost: frontmostPID == pid, isCovered: covered)
    }
}

struct PromptWindowIdentity: Hashable {
    let pid: pid_t
    var accessibilityID: CFHashCode?
    var cgWindowID: CGWindowID?
    var cardFingerprint: String?

    func mayReferToSameWindow(as other: Self) -> Bool {
        guard pid == other.pid else { return false }
        if let cardFingerprint, let otherCard = other.cardFingerprint, cardFingerprint != otherCard { return false }
        if let ax = accessibilityID, ax == other.accessibilityID { return true }
        if let cg = cgWindowID, let otherCG = other.cgWindowID { return cg == otherCG }
        if accessibilityID != nil, other.accessibilityID != nil { return false }
        // One route has only an AX identity and the other only a CG identity.
        // Do not approve again until a missing prompt has been observed.
        return true
    }
}

struct WindowCandidates<Value> {
    private(set) var values: [Value] = []

    mutating func consider(_ candidate: Value) { values.append(candidate) }
}

enum PromptPlanner {
    static func sameRow(_ a: CGRect, _ b: CGRect) -> Bool { abs(a.midY - b.midY) < max(a.height, b.height) * 1.5 }
    static func close(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 8) -> Bool {
        hypot(a.midX - b.midX, a.midY - b.midY) < tolerance && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
    }
    static func adjacentMenu(_ menu: CGRect, to anchor: CGRect) -> Bool {
        let dx = max(0, max(menu.minX - anchor.maxX, anchor.minX - menu.maxX))
        let dy = max(0, max(menu.minY - anchor.maxY, anchor.minY - menu.maxY))
        return menu.width > 0 && menu.height > 0 && menu.width <= 700 && menu.height <= 850 && dx <= 100 && dy <= 100
    }
    static func selectAX(controls: [ApprovalControl], texts: [String], frame: CGRect, rules: ApprovalRules) -> PlanResult {
        select(controls: controls.filter { frame.contains($0.rect) }, texts: texts, rules: rules)
    }

    static func select(controls: [ApprovalControl], texts: [String], rules: ApprovalRules, requireDenyRow: Bool = false) -> PlanResult {
        guard rules.isValid, rules.hasContext(texts), rules.hasDeny(texts) else { return .absent }
        let denies = controls.filter { rules.hasDeny([$0.label]) }
        func inRow(_ control: ApprovalControl) -> Bool {
            !requireDenyRow || denies.contains { $0.rect.midX > control.rect.minX && sameRow($0.rect, control.rect) }
        }
        let tasks = controls.filter { rules.isButton($0.label) && $0.kind != .menuItem && inRow($0) }
        let always = controls.filter { rules.isAlways($0.label) && $0.kind != .menuItem && inRow($0) }
        guard tasks.count <= 1, always.count <= 1 else { return .unsafe("同一提示出现多个允许选项，已跳过") }
        if let direct = always.first {
            guard direct.actionable else { return .unsafe("始终允许选项不可点击，已跳过") }
            return .found(ApprovalPlan(choice: .always, primary: direct, anchor: direct, fallback: tasks.first))
        }
        let anchors = controls.filter { rules.isAllowFamily($0.label) && $0.kind != .menuItem && inRow($0) }
        var pairs: [(ApprovalControl, ApprovalControl)] = []
        for anchor in anchors {
            if anchor.kind == .menuButton { pairs.append((anchor, anchor)) }
            for arrow in controls where arrow.kind == .arrow && arrow.id != anchor.id {
                let gap = arrow.rect.minX - anchor.rect.maxX
                if sameRow(arrow.rect, anchor.rect), arrow.rect.midX > anchor.rect.midX,
                   gap >= -4, gap <= max(48, anchor.rect.height * 2),
                   arrow.rect.width <= max(80, anchor.rect.height * 2) { pairs.append((arrow, anchor)) }
            }
        }
        // One native menu button and its inner glyph refer to a single control.
        let unique = Dictionary(grouping: pairs, by: { $0.0.id }).compactMap { $0.value.first }
        guard unique.count <= 1 else { return .unsafe("允许按钮附近有多个下拉入口，已跳过") }
        if let (arrow, anchor) = unique.first {
            guard arrow.actionable else { return .unsafe("下拉箭头无法可靠识别或点击，已跳过") }
            return .found(ApprovalPlan(choice: .dropdown, primary: arrow, anchor: anchor, fallback: tasks.first))
        }
        guard let task = tasks.first, task.actionable else { return .absent }
        // A menu button's center opens its menu; it is not a standalone fallback action.
        guard task.kind != .menuButton else { return .unsafe("下拉按钮不能直接作为此任务内允许点击") }
        return .found(ApprovalPlan(choice: .task, primary: task, anchor: task, fallback: task))
    }
}

struct TextRegion: Sendable {
    let text: String
    let rect: CGRect // Vision normalized bottom-left coordinates.
    let confidence: Float
}

enum OCRMatcher {
    static func screenRect(for region: TextRegion, in frame: CGRect) -> CGRect {
        CGRect(x: frame.minX + region.rect.minX * frame.width, y: frame.minY + (1 - region.rect.maxY) * frame.height,
               width: region.rect.width * frame.width, height: region.rect.height * frame.height)
    }
    static func controls(_ regions: [TextRegion], in frame: CGRect, rules: ApprovalRules) -> [ApprovalControl] {
        regions.enumerated().compactMap { index, region in
            let arrow = ApprovalRules.equals(region.text, ApprovalRules.chevrons)
            // An explicitly recognized but uncertain arrow/Always label blocks lower-priority
            // approval instead of being silently treated as absent.
            guard arrow || rules.isAlways(region.text) || region.confidence >= 0.75 else { return nil }
            let relevant = arrow || rules.isAllowFamily(region.text) || rules.hasDeny([region.text])
            guard relevant else { return nil }
            return ApprovalControl(id: "ocr-\(index)", label: region.text, rect: screenRect(for: region, in: frame),
                                   kind: arrow ? .arrow : .button, actionable: region.confidence >= 0.75)
        }
    }
    static func plan(_ regions: [TextRegion], rules: ApprovalRules, frame: CGRect) -> PlanResult {
        PromptPlanner.select(controls: controls(regions, in: frame, rules: rules),
                             texts: regions.filter { $0.confidence >= 0.4 }.map(\.text), rules: rules, requireDenyRow: true)
    }
    // Kept for the offline image checker: now returns the selected action, including Always Allow/chevrons.
    static func match(_ regions: [TextRegion], rules: ApprovalRules) -> TextRegion? {
        let frame = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        guard let plan = plan(regions, rules: rules, frame: frame).plan,
              let index = Int(plan.primary.id.dropFirst(4)), regions.indices.contains(index) else { return nil }
        return regions[index]
    }
}

struct MenuSnapshot: Sendable {
    let id: String
    let controls: [ApprovalControl]
    let bounds: CGRect
    var complete = true
    var stableKey: String {
        id + controls.map { "\(ApprovalRules.normalize($0.label)):\(coordinateKey($0.center.x / 6)):\(coordinateKey($0.center.y / 6)):\($0.actionable)" }.sorted().joined(separator: "|")
    }
    func always(rules: ApprovalRules) throws -> ApprovalControl? {
        guard complete else { throw ApprovalFailure("菜单读取不完整，已跳过") }
        let matches = controls.filter { rules.isAlways($0.label) }
        guard matches.count <= 1 else { throw ApprovalFailure("菜单中有多个始终允许，已跳过") }
        if let match = matches.first, !match.actionable { throw ApprovalFailure("菜单中始终允许不可点击，已跳过") }
        return matches.first
    }
}

enum MenuObservation { case waiting, closed, visible(MenuSnapshot) }

enum OCRMenuMatcher {
    static func observe(regions: [TextRegion], frame: CGRect, baseline: [ApprovalControl], anchor: CGRect,
                        hasNewOverlay: Bool, rules: ApprovalRules, owned: (CGPoint) -> Bool) -> MenuObservation {
        let neutral = ApprovalRules.chevrons + ["⌃", "▴", "▲", "^"]
        let labels = ApprovalRules.alwaysLabels + rules.buttonLabels + ["仅本次允许", "仅此次允许", "Allow once", "Ask every time", "每次询问"]
        var occluded = false
        let added = regions.enumerated().compactMap { index, region -> ApprovalControl? in
            let rect = OCRMatcher.screenRect(for: region, in: frame)
            guard !ApprovalRules.equals(region.text, neutral), PromptPlanner.adjacentMenu(rect, to: anchor),
                  !baseline.contains(where: { ApprovalRules.normalize($0.label) == ApprovalRules.normalize(region.text) && PromptPlanner.close($0.rect, rect) }) else { return nil }
            guard owned(CGPoint(x: rect.midX, y: rect.midY)) else { occluded = true; return nil }
            return ApprovalControl(id: "ocr-menu-\(index)", label: region.text, rect: rect, kind: .menuItem, actionable: region.confidence >= 0.85)
        }
        guard !occluded else { return .waiting }
        let known = added.filter { ApprovalRules.equals($0.label, labels) }
        guard !known.isEmpty else { return added.isEmpty && !hasNewOverlay ? .closed : .waiting }
        // An unreadable or unknown extra row means we cannot conclude Always Allow is absent.
        guard known.contains(where: { rules.isAlways($0.label) }) || known.count == added.count else { return .waiting }
        guard let first = known.first else { return .waiting }
        let bounds = known.dropFirst().reduce(first.rect) { $0.union($1.rect) }.insetBy(dx: -6, dy: -6)
        return .visible(MenuSnapshot(id: "ocr-menu", controls: known, bounds: bounds))
    }
}

struct ApprovalFailure: Error, LocalizedError {
    let message: String
    let global: Bool
    init(_ message: String, global: Bool = false) { self.message = message; self.global = global }
    var errorDescription: String? { message }
}

struct PreInputFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ScanFrameFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The same transaction runner is used by real AX/OCR actions and fake-driver checks.
struct ApprovalOperations {
    var validate: () async throws -> Void
    var primary: () async throws -> Void
    var readMenu: () async throws -> MenuObservation
    var chooseMenu: (ApprovalControl) async throws -> Void
    var dismissMenu: () async throws -> Void
    var fallback: () async throws -> Void
    var wait: () async throws -> Void = { try await Task.sleep(nanoseconds: 160_000_000) }
}

struct ApprovalReport {
    enum Abort {
        case skipCard(String)
        case pauseRun(String)

    }

    struct SkippedFrame {
        let message: String
        let primaryWasSent: Bool
    }

    var choice: ApprovalChoice?
    var logs: [String] = []
    var abort: Abort?
    var skippedFrame: SkippedFrame?
}

enum ApprovalWorkflow {
    static func run(plan: ApprovalPlan, rules: ApprovalRules, dryRun: Bool, operations: ApprovalOperations) async -> ApprovalReport {
        var report = ApprovalReport(logs: [plan.description])
        // Dry-run never opens a menu, sends Escape, or invokes an action callback.
        guard !dryRun else { report.logs.append("仅识别：未点击，未展开菜单"); return report }
        var primaryWasSent = false
        var validating = true
        do {
            try await operations.validate()
            validating = false
            try await operations.primary()
            primaryWasSent = true
            if plan.choice != .dropdown { report.choice = plan.choice; return report }
            report.logs.append("已展开下拉，等待菜单内容稳定")
            var previous: String?
            var stableMenu: MenuSnapshot?
            for _ in 0..<8 {
                try await operations.wait()
                try await operations.validate()
                let observation = try await operations.readMenu()
                if case .visible(let menu) = observation {
                    guard menu.complete, PromptPlanner.adjacentMenu(menu.bounds, to: plan.primary.rect) else {
                        throw ApprovalFailure("菜单不完整或不在允许按钮旁，已跳过")
                    }
                    _ = try menu.always(rules: rules)
                    if previous == menu.stableKey { stableMenu = menu; break }
                    previous = menu.stableKey
                } else { previous = nil }
            }
            guard let menu = stableMenu else { throw ApprovalFailure("无法确认稳定的下拉菜单，已跳过，不猜测菜单内容") }
            if let always = try menu.always(rules: rules) {
                try await operations.validate()
                try await operations.chooseMenu(always)
                report.choice = .dropdown
                report.logs.append("已复核菜单，选择：下拉里的始终允许")
                return report
            }
            report.logs.append("菜单没有始终允许，关闭菜单后回退：此任务内允许")
            try await operations.validate()
            try await operations.dismissMenu()
            var closed = 0
            for _ in 0..<8 {
                try await operations.wait()
                try await operations.validate()
                if case .closed = try await operations.readMenu() { closed += 1 } else { closed = 0 }
                if closed == 2 { break }
            }
            guard closed == 2 else { throw ApprovalFailure("无法确认菜单已关闭，不点击回退按钮") }
            guard let fallback = plan.fallback, fallback.kind != .menuButton else {
                throw ApprovalFailure("没有独立的此任务内允许按钮，已跳过回退")
            }
            try await operations.validate()
            try await operations.fallback()
            report.choice = .task
        } catch let failure as PreInputFailure {
            report.skippedFrame = ApprovalReport.SkippedFrame(message: failure.message, primaryWasSent: primaryWasSent)
        } catch let failure as ScanFrameFailure {
            report.skippedFrame = ApprovalReport.SkippedFrame(message: failure.message, primaryWasSent: primaryWasSent)
        } catch let failure as ApprovalFailure {
            if failure.global { report.abort = .pauseRun(failure.message) }
            else if validating && !primaryWasSent {
                report.skippedFrame = ApprovalReport.SkippedFrame(message: failure.message, primaryWasSent: false)
            } else { report.abort = .skipCard(failure.message) }
        } catch { report.abort = .skipCard(error.localizedDescription) }
        return report
    }
}

struct DetectionGate {
    private struct WindowHold {
        let method: DetectionMethod
        let clickedAt: TimeInterval?
        var wasSkipped = false
        var emptyCount = 0
        var recheckAt: TimeInterval?
    }

    private struct ReclickHistory {
        var method: DetectionMethod
        // One initial attempt plus five re-clicks until this card is confirmed gone.
        // Neither content drift nor timeout release creates a fresh budget.
        var attempts = 0
        var loggedLimit = false
        var chargedAttempt = false
        var emptyCount = 0
        var preflightFailures = 0
        var retryAt: TimeInterval?
        var retryCooling = false
        var capProbeAt: TimeInterval?
    }

    static let cooldown: TimeInterval = 600
    static let preflightDelays: [TimeInterval] = [2, 5, 15]
    private static let reclickLimit = 5
    private var selectedWindow: PromptWindowIdentity?
    private var selectedPasses = 0
    private var reclicks: [PromptWindowIdentity: ReclickHistory] = [:]
    private var previous: String?
    private var previousContent: String?
    private var observations = 0
    private var absentCount = 0
    private var axAbsentCount = 0
    private var latched: [PromptWindowIdentity: WindowHold] = [:]
    // Called only for a complete, compliant prompt returned by inspection.
    mutating func observe(_ key: String, promptID: PromptWindowIdentity, contentKey: String? = nil,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                          onReclickLimit: () -> Void = {}, onCooldownProbe: () -> Void = {},
                          onTimeoutRelease: () -> Void = {}) -> Bool {
        absentCount = 0
        axAbsentCount = 0
        // Cooling restores inspection eligibility, never a fresh six-click budget.
        if let historyKey = reclickKey(for: promptID), var history = reclicks[historyKey] {
            if let retryAt = history.retryAt {
                guard now >= retryAt else { interrupted(); return false }
                history.retryAt = nil
                if history.retryCooling {
                    history.retryCooling = false
                    history.preflightFailures = 0
                    onCooldownProbe()
                    interrupted()
                }
                reclicks[historyKey] = history
            }
        }
        let coolingHolds = latched.filter { $0.key.mayReferToSameWindow(as: promptID) && $0.value.wasSkipped }
        if !coolingHolds.isEmpty {
            guard coolingHolds.values.allSatisfy({ now >= ($0.recheckAt ?? .infinity) }) else { return false }
            for key in coolingHolds.keys { latched.removeValue(forKey: key) }
            interrupted()
            onCooldownProbe()
        }
        let expired = latched.filter { window, hold in
            guard window.mayReferToSameWindow(as: promptID), !hold.wasSkipped,
                  let clickedAt = hold.clickedAt else { return false }
            return now - clickedAt > 25
        }
        let content = contentKey ?? key
        // A positive sighting breaks any streak of empty-window evidence, even after a gap.
        for window in latched.keys.filter({ $0.mayReferToSameWindow(as: promptID) }) {
            latched[window]?.emptyCount = 0
        }
        if let historyKey = reclickKey(for: promptID), var history = reclicks[historyKey] {
            history.emptyCount = 0
            let limited = !isSkipping(promptID) && history.attempts >= 1 + Self.reclickLimit
            if limited && !history.loggedLimit {
                history.loggedLimit = true
                history.capProbeAt = now + Self.cooldown
                onReclickLimit()
            }
            if limited, history.loggedLimit, let due = history.capProbeAt, now >= due {
                history.capProbeAt = now + Self.cooldown
                onCooldownProbe()
            }
            reclicks[historyKey] = history
            if limited {
                previous = nil
                observations = 0
                return false
            }
        }
        if !expired.isEmpty {
            for window in expired.keys { latched.removeValue(forKey: window) }
            // The current compliant observation is the first of a new stable pair.
            previous = nil
            observations = 0
            onTimeoutRelease()
        }
        if previous == key && previousContent == content {
            observations += 1
        } else {
            previous = key
            previousContent = content
            observations = 1
        }
        return observations >= 2 && !latched.keys.contains { $0.mayReferToSameWindow(as: promptID) }
    }
    private func reclickKey(for prompt: PromptWindowIdentity) -> PromptWindowIdentity? {
        if reclicks[prompt] != nil { return prompt }
        return reclicks.keys.first { $0.mayReferToSameWindow(as: prompt) }
    }

    mutating func clicked(_ key: PromptWindowIdentity, method: DetectionMethod,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let historyKey = reclickKey(for: key) ?? key
        var history = reclicks[historyKey] ?? ReclickHistory(method: method)
        // The success callback refreshes the existing latch without charging twice.
        // Every fresh attempt uses the retained budget, independently of timeout/content changes.
        if !latched.keys.contains(where: { $0.mayReferToSameWindow(as: key) }) {
            history.attempts += 1
            history.chargedAttempt = true
        }
        history.method = method
        history.emptyCount = 0
        reclicks[historyKey] = history
        latched[key] = WindowHold(method: method, clickedAt: now)
    }

    mutating func skipCard(_ key: PromptWindowIdentity, method: DetectionMethod,
                           now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // The attempt is over. Keep a separate skip marker until the card is confirmed gone.
        // An AX timeout may have performed an action even if its result was an error.
        latched[key] = WindowHold(method: method, clickedAt: nil, wasSkipped: true, recheckAt: now + Self.cooldown)
        interrupted()
    }

    // Prefer a window that has not already been handled. If all have holds,
    // observe the first non-skipped candidate so its normal timeout can run.
    private func mayInspect(_ prompt: PromptWindowIdentity, now: TimeInterval) -> Bool {
        if latched.contains(where: { $0.key.mayReferToSameWindow(as: prompt) && $0.value.wasSkipped &&
            now < ($0.value.recheckAt ?? .infinity) }) { return false }
        if let key = reclickKey(for: prompt), let history = reclicks[key] {
            if let retryAt = history.retryAt, now < retryAt { return false }
            if history.attempts >= 1 + Self.reclickLimit, history.loggedLimit,
               now < (history.capProbeAt ?? .infinity) { return false }
        }
        return true
    }

    mutating func nextCandidate<T>(_ candidates: [T], window: (T) -> PromptWindowIdentity,
                                  now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> T? {
        let eligible = candidates.filter { mayInspect(window($0), now: now) }
        let fresh = eligible.filter { candidate in
            !latched.keys.contains { $0.mayReferToSameWindow(as: window(candidate)) }
        }
        // Prefer fresh windows initially, but keep due holds in the rotation. Otherwise
        // one perpetually unstable fresh window could starve a cooled card forever.
        let held = eligible.filter { candidate in
            latched.keys.contains { $0.mayReferToSameWindow(as: window(candidate)) }
        }
        let pool = fresh + held
        guard !pool.isEmpty else { return nil }
        // Give every exposed window two samples before rotating, so an unstable/capped first
        // window cannot starve a sidebar-chat window. Never navigate or activate chats here.
        if let selectedWindow, selectedPasses < 2,
           let same = pool.first(where: { window($0).mayReferToSameWindow(as: selectedWindow) }) {
            selectedPasses += 1
            return same
        }
        let last = selectedWindow.flatMap { selected in pool.firstIndex { window($0).mayReferToSameWindow(as: selected) } }
        let candidate = pool[last.map { ($0 + 1) % pool.count } ?? 0]
        selectedWindow = window(candidate)
        selectedPasses = 1
        return candidate
    }

    mutating func preflightFailed(_ prompt: PromptWindowIdentity, method: DetectionMethod,
                                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String {
        skipFrame(prompt, primaryWasSent: false)
        let key = reclickKey(for: prompt) ?? prompt
        var history = reclicks[key] ?? ReclickHistory(method: method)
        history.preflightFailures += 1
        let retry = history.preflightFailures
        let delay = retry <= Self.preflightDelays.count ? Self.preflightDelays[retry - 1] : Self.cooldown
        history.retryAt = now + delay
        history.retryCooling = retry > Self.preflightDelays.count
        reclicks[key] = history
        return history.retryCooling
            ? "点前重验已耗尽，冷却 600 秒后重新核验；点击预算未清零"
            : "点前动作未发送，退避 \(Int(delay)) 秒后重验（\(retry)/3）"
    }

    mutating func succeeded(_ prompt: PromptWindowIdentity) {
        if let key = reclickKey(for: prompt) {
            reclicks[key]?.preflightFailures = 0
            reclicks[key]?.retryAt = nil
            reclicks[key]?.retryCooling = false
            reclicks[key]?.chargedAttempt = false
        }
    }

    var waitingSummary: String {
        let skipped = latched.values.filter(\.wasSkipped).count
        let limited = reclicks.values.filter { $0.attempts >= 1 + Self.reclickLimit }.count
        let retrying = reclicks.values.filter { $0.retryAt != nil }.count
        return "隔离 \(skipped)，达限 \(limited)，退避/冷却 \(retrying)；继续扫描，等待冷却核验或确认提示消失"
    }

    func isSkipping(_ prompt: PromptWindowIdentity) -> Bool {
        latched.contains { $0.value.wasSkipped && $0.key.mayReferToSameWindow(as: prompt) }
    }

    mutating func suspend() {
        interrupted()
        observeEmptyWindows([])
    }

    // Both latch and budget require two consecutive positive empty-window observations.
    // A missing window, incomplete AX read or unavailable OCR supplies no empty evidence.
    private func hasEmptyEvidence(_ evidence: [PromptWindowIdentity], for key: PromptWindowIdentity,
                                  method: DetectionMethod) -> Bool {
        evidence.contains { empty in
            guard empty.pid == key.pid else { return false }
            if method == .accessibility, let ax = key.accessibilityID { return empty.accessibilityID == ax }
            if method == .ocr, let cg = key.cgWindowID { return empty.cgWindowID == cg }
            return false
        }
    }

    mutating func observeEmptyWindows(_ evidence: [PromptWindowIdentity]) {
        // Retry budgets outlive a timeout release, including the gap before the next input.
        for (key, previousHistory) in reclicks {
            var history = previousHistory
            let exists = hasEmptyEvidence(evidence, for: key, method: history.method)
            history.emptyCount = exists ? history.emptyCount + 1 : 0
            reclicks[key] = history.emptyCount < 2 ? history : nil
        }
        for (key, previousHold) in latched {
            var hold = previousHold
            let exists = hasEmptyEvidence(evidence, for: key, method: hold.method)
            hold.emptyCount = exists ? hold.emptyCount + 1 : 0
            latched[key] = hold.emptyCount < 2 ? hold : nil
        }
    }
    mutating func skipFrame(_ key: PromptWindowIdentity, primaryWasSent: Bool) {
        // Only release a latch when the current operation sent no input at all.
        if !primaryWasSent {
            latched.removeValue(forKey: key)
            if let historyKey = reclickKey(for: key), var history = reclicks[historyKey], history.chargedAttempt {
                history.attempts -= 1
                history.chargedAttempt = false
                reclicks[historyKey] = history
            }
        }
        interrupted()
    }
    mutating func absent(axConfirmed: Bool = true) {
        previous = nil; observations = 0; absentCount += 1
        axAbsentCount = axConfirmed ? axAbsentCount + 1 : 0
        if axAbsentCount >= 2 {
            latched.removeAll()
            reclicks.removeAll()
        } else if absentCount >= 2 {
            // OCR cannot confirm that an AX prompt in another Space disappeared.
            latched = latched.filter { $0.value.method == .accessibility }
            reclicks = reclicks.filter { $0.value.method == .accessibility }
        }
    }
    mutating func interrupted() { previous = nil; observations = 0; absentCount = 0; axAbsentCount = 0 }
}

final class RunPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var dispatched = false
    private var dispatchTime: Date?
    private let parent: RunPermit?
    let deadline: TimeInterval?
    init(parent: RunPermit? = nil, deadline: TimeInterval? = nil) {
        self.parent = parent
        self.deadline = deadline
    }
    func cancel() { lock.lock(); active = false; lock.unlock() }
    func isActive() -> Bool {
        lock.lock(); let enabled = active; lock.unlock()
        return enabled && (deadline.map { ProcessInfo.processInfo.systemUptime < $0 } ?? true) && (parent?.isActive() ?? true)
    }
    var inputMayHaveBeenSent: Bool { lock.lock(); defer { lock.unlock() }; return dispatched }
    var inputDispatchTime: Date? { lock.lock(); defer { lock.unlock() }; return dispatchTime }
    func authorizeInput() -> Bool {
        guard isActive() else { return false }
        lock.lock(); defer { lock.unlock() }
        guard active, deadline.map({ ProcessInfo.processInfo.systemUptime < $0 }) ?? true else { return false }
        dispatched = true
        dispatchTime = Date()
        return true
    }
    var remaining: TimeInterval { deadline.map { max(0.001, $0 - ProcessInfo.processInfo.systemUptime) } ?? ScanHealth.roundTimeout }
}
