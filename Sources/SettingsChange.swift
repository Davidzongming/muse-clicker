import Foundation

struct SettingsSnapshot: Codable, Equatable {
    struct Target: Codable, Equatable {
        let bundleID: String
        let path: String
    }

    var target: Target?
    var recognitionMode: Int
    var detectOnly: Bool
    var buttonText: String
    var contextText: String
}

struct SettingsChangeMonitor {
    private var previous: SettingsSnapshot

    init(_ initial: SettingsSnapshot) { previous = initial }

    mutating func record(_ current: SettingsSnapshot, recognitionTitle: (Int) -> String) -> String? {
        let old = previous
        previous = current
        guard old != current else { return nil }

        var changes: [(control: String, value: String)] = []
        if old.target != current.target {
            let value = current.target.map { "\($0.bundleID) · \($0.path)" } ?? "未选择"
            changes.append(("目标应用", value))
        }
        if old.recognitionMode != current.recognitionMode {
            changes.append(("识别方式", recognitionTitle(current.recognitionMode)))
        }
        if old.detectOnly != current.detectOnly {
            changes.append(("仅识别", current.detectOnly ? "已勾选" : "已取消勾选"))
        }
        if old.buttonText != current.buttonText {
            changes.append(("允许按钮文字", Self.logText(current.buttonText)))
        }
        if old.contextText != current.contextText {
            changes.append(("电脑控制说明", Self.logText(current.contextText)))
        }
        let controls = changes.map(\.control).joined(separator: "、")
        let values = changes.map { "\($0.control) → \($0.value)" }.joined(separator: "；")
        return "设置已更改（\(controls)），当前暂停。\(values)"
    }

    private static func logText(_ value: String) -> String {
        let prefix = value.prefix(100)
        return String(prefix).debugDescription + (prefix.endIndex == value.endIndex ? "" : "…")
    }
}
