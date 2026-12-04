import Foundation

enum ArmingMode: String, Codable, Equatable {
    case paused, dryRun, automatic

    var label: String {
        switch self {
        case .paused: "暂停"
        case .dryRun: "仅识别"
        case .automatic: "自动点击"
        }
    }
}

struct SavedClickerState: Codable, Equatable {
    let settings: SettingsSnapshot
    let arming: ArmingMode
    let launchAtLogin: Bool

    var restorableMode: ArmingMode {
        guard settings.target != nil, (0...2).contains(settings.recognitionMode) else { return .paused }
        switch arming {
        case .dryRun where settings.detectOnly, .automatic where !settings.detectOnly: return arming
        default: return .paused
        }
    }
}

struct ClickerStateStore {
    var url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MuseClicker/state.json")

    func load() throws -> SavedClickerState? {
        do { return try JSONDecoder().decode(SavedClickerState.self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    func save(_ state: SavedClickerState) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    func invalidate() throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }
}

struct RunLifecycle {
    enum Suspension: Hashable { case sleep, sessionInactive }

    var requestedMode: ArmingMode = .paused
    private var suspensions: Set<Suspension> = []

    var suspended: Bool { !suspensions.isEmpty }
    var activeMode: ArmingMode? { suspended || requestedMode == .paused ? nil : requestedMode }

    mutating func suspend(_ reason: Suspension) { suspensions.insert(reason) }

    mutating func resume(_ reason: Suspension) -> ArmingMode? {
        guard suspensions.remove(reason) != nil else { return nil }
        return activeMode
    }
}
