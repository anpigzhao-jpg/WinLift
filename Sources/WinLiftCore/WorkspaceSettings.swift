import Foundation

public enum LibraryScanMode: String, Codable, CaseIterable, Sendable {
    case quick, full, off

    public var automaticRefreshInterval: TimeInterval? {
        switch self {
        case .quick: 10 * 60
        case .full: 30 * 60
        case .off: nil
        }
    }
}

public struct WorkspaceSettings: Codable, Sendable {
    public var language: AppLanguage?
    public var runtimeID: String = ""
    public var customPath: String = ""
    public var bottle: String = ""
    public var autoLaunch: Bool = true
    public var automaticGraphics: Bool?
    public var steamAdaptiveDPI: Bool?
    public var libraryScanMode: LibraryScanMode?
    public var scanFolders: [String]?
    public var removedDiscoveries: Set<String>?

    public init() {}
}

extension LibraryStore {
    public func loadSettings() throws -> WorkspaceSettings {
        let url = configurationDirectory.appendingPathComponent("settings.json")
        if FileManager.default.fileExists(atPath: url.path) {
            var settings = try JSONDecoder().decode(WorkspaceSettings.self, from: Data(contentsOf: url))
            settings.runtimeID = absolutePath(settings.runtimeID)
            settings.customPath = absolutePath(settings.customPath)
            settings.scanFolders = settings.scanFolders?.map(absolutePath)
            return settings
        }
        let legacy = UserDefaults.standard
        var settings = WorkspaceSettings()
        settings.language = legacy.string(forKey: "interfaceLanguage").flatMap(AppLanguage.init(rawValue:))
        settings.runtimeID = legacy.string(forKey: "runtimeID") ?? ""
        settings.customPath = legacy.string(forKey: "customPath") ?? ""
        settings.bottle = legacy.string(forKey: "bottle") ?? ""
        settings.autoLaunch = legacy.object(forKey: "autoLaunch") as? Bool ?? true
        return settings
    }

    public func saveSettings(_ settings: WorkspaceSettings) throws {
        var portable = settings
        portable.runtimeID = portablePath(settings.runtimeID)
        portable.customPath = portablePath(settings.customPath)
        portable.scanFolders = settings.scanFolders?.map(portablePath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: configurationDirectory, withIntermediateDirectories: true)
        try encoder.encode(portable).write(to: configurationDirectory.appendingPathComponent("settings.json"), options: .atomic)
    }
}
