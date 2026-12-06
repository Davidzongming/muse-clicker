import CryptoKit
import Foundation

// Nodes retain their actual traversal parent. The planner never pairs text
// from one request with buttons from another request or from the transcript.
struct MuseCardNode {
    let parent: Int?
    let role: String
    let labels: [String]
}

struct MuseCard: Equatable {
    let container: Int
    let allow: Int
    let fingerprint: String
    let summary: String
}

enum MuseApprovalPolicy {
    static let bundleID = "com.meta.endo"
    static let review = ["需要审核", "Needs review"]
    static let history = ["批准记录", "Approvals history", "Approval history"]
    static let ordinaryAllow = ApprovalRules().buttonLabels + ["允许这项任务", "允许", "Allow"]
    private static let disclosure = ["See details", "Hide details", "查看详情", "显示详情", "隐藏详情"]

    struct Result {
        var cards: [MuseCard] = []
        var redline = 0
        var incomplete = 0
        var pending = false
    }

    static func isMainChat(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "muse.ai" && url.port == nil && url.user == nil
            && url.password == nil && (url.path.isEmpty || url.path == "/")
    }

    static func requestLabel(_ label: String) -> Bool {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.hasPrefix("approval request for ") || normalized.hasSuffix("的批准请求")
    }

    static func contains(_ index: Int, under ancestor: Int, in nodes: [MuseCardNode]) -> Bool {
        var parent = nodes[index].parent
        // Parent indices always precede their children. A malformed fixture or
        // duplicate AX link cannot establish ancestry.
        var child = index
        while let current = parent, current >= 0, current < child {
            if current == ancestor { return true }
            child = current
            parent = nodes[current].parent
        }
        return false
    }

    static func inspect(_ nodes: [MuseCardNode], webArea: Int) -> Result {
        var result = Result()
        let inside = nodes.indices.filter { contains($0, under: webArea, in: nodes) }
        let histories = inside.filter { index in
            nodes[index].role == "AXGroup" && nodes[index].labels.contains { ApprovalRules.equals($0, history) }
        }
        let visible = inside.filter { index in
            !histories.contains { contains(index, under: $0, in: nodes) }
        }
        let requests = visible.filter { index in
            nodes[index].role == "AXGroup" && nodes[index].labels.contains(where: requestLabel)
        }
        result.pending = !requests.isEmpty || visible.contains { index in
            nodes[index].labels.contains { ApprovalRules.equals($0, review) }
        }
        for request in requests {
            // If a parent wraps multiple real requests, process the inner
            // requests independently and never concatenate their controls.
            if requests.contains(where: { contains($0, under: request, in: nodes) }) { continue }
            let subtree = visible.filter { contains($0, under: request, in: nodes) }
            let allText = nodes[request].labels + subtree.flatMap { nodes[$0].labels }
            guard RuntimeApprovalPolicy.permits(allText) else {
                result.redline += 1
                continue
            }
            let buttons = subtree.filter { nodes[$0].role == "AXButton" }
            let allow = buttons.filter { nodes[$0].labels.contains { ApprovalRules.equals($0, ordinaryAllow) } }
            let deny = buttons.filter { nodes[$0].labels.contains { ApprovalRules.equals($0, ApprovalRules.denyLabels) } }
            let body = subtree.filter { ["AXStaticText", "AXHeading"].contains(nodes[$0].role) }
                .flatMap { nodes[$0].labels }
                .filter { !ApprovalRules.equals($0, disclosure + ordinaryAllow + ApprovalRules.denyLabels) }
            guard allow.count == 1, deny.count == 1, let button = allow.first, allow != deny,
                  body.contains(where: { !ApprovalRules.normalize($0).isEmpty }) else {
                result.incomplete += 1
                continue
            }
            let semantic = nodes[request].labels + body + nodes[button].labels + nodes[deny[0]].labels
            let canonical = Array(Set(semantic.map(ApprovalRules.normalize))).sorted()
            guard let data = try? JSONEncoder().encode(canonical) else { continue }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let summary = ([nodes[request].labels.first(where: requestLabel)].compactMap { $0 } + body)
                .map { $0.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined() }
                .joined(separator: " ")
            result.cards.append(MuseCard(container: request, allow: button, fingerprint: digest,
                                         summary: String(summary.prefix(240))))
        }
        return result
    }
}

enum MuseOwnerReport: Equatable {
    case expectedWindow, application, unavailable, other
}

enum MuseOwnership {
    static func accepts(descendsFromWindow: Bool, sameProcess: Bool, reportedOwner: MuseOwnerReport) -> Bool {
        // The observed AXApplication fallback proves no specific window. The
        // separately verified child path from the fresh window is mandatory.
        descendsFromWindow && sameProcess && reportedOwner != .other
    }
}

struct MuseActionEvidence {
    let id: UInt64
    let prompt: PromptWindowIdentity
    let fingerprint: String
    let sentAt: Date
    private(set) var missing = 0

    mutating func observe(window: PromptWindowIdentity, present: Set<String>) -> Bool {
        var expected = prompt
        expected.cardFingerprint = nil
        guard expected.mayReferToSameWindow(as: window) else { missing = 0; return false }
        missing = present.contains(fingerprint) ? 0 : missing + 1
        return missing >= 2
    }

    mutating func interrupt() { missing = 0 }
}
