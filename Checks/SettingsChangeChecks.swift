import Foundation

@main
struct SettingsChangeChecks {
    static func main() {
        let original = SettingsSnapshot(
            target: .init(bundleID: "com.example.muse", path: "/Applications/Muse.app"),
            recognitionMode: 0, detectOnly: false, buttonText: "此任务内允许", contextText: "控制你的电脑"
        )
        let modeTitle: (Int) -> String = { $0 == 1 ? "仅辅助功能" : "自动" }
        var monitor = SettingsChangeMonitor(original)
        var armed = true
        var pauseLog: [String] = []
        func simulateInteraction(_ current: SettingsSnapshot) {
            if let reason = monitor.record(current, recognitionTitle: modeTitle) {
                armed = false
                pauseLog.append(reason)
            }
        }
        simulateInteraction(original)
        precondition(armed && pauseLog.isEmpty, "Focusing, cancelling a menu, or reselecting the current value leaves detection armed")

        var updated = original
        updated.recognitionMode = 1
        simulateInteraction(updated)
        precondition(!armed && pauseLog.count == 1 && pauseLog.last?.contains("设置已更改（识别方式），当前暂停") == true
                     && pauseLog.last?.contains("仅辅助功能") == true, "A real mode change pauses and logs the control name and new value")
        simulateInteraction(updated)
        precondition(pauseLog.count == 1, "Repeated notifications of the saved value do not generate another pause")

        func reason(after update: (inout SettingsSnapshot) -> Void) -> String {
            var next = original
            update(&next)
            var monitor = SettingsChangeMonitor(original)
            return monitor.record(next, recognitionTitle: modeTitle) ?? ""
        }
        precondition(reason { $0.target = .init(bundleID: "com.example.other", path: "/Applications/Other.app") }
            .contains("目标应用 → com.example.other"), "Switching apps identifies the new bundle")
        precondition(reason { $0.target = .init(bundleID: "com.example.muse", path: "/tmp/Muse.app") }
            .contains("目标应用 → com.example.muse · /tmp/Muse.app"), "A different path for the same bundle is a new target")
        precondition(reason { $0.detectOnly = true }.contains("仅识别 → 已勾选"), "A real checkbox change reports the new state")
        precondition(reason { $0.buttonText = "允许此操作" }.contains("允许按钮文字 → \"允许此操作\""), "Allow text changes identify the field and value")
        precondition(reason { $0.contextText = "请求电脑控制" }.contains("电脑控制说明 → \"请求电脑控制\""), "Context changes identify the field and value")
        precondition(reason {
            $0.buttonText = "Allow"
            $0.contextText = "Control your computer"
        }.contains("设置已更改（允许按钮文字、电脑控制说明）"), "A grouped rules reset names both changed fields")
        print("PASS: 9 settings change, pause logging, and target identity checks")
    }
}
