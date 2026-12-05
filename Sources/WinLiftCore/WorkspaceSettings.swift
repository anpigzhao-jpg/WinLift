import Foundation

public struct WorkspaceSettings: Codable, Sendable {
    public var language: AppLanguage?
    public var runtimeID: String = ""
    public var customPath: String = ""
    public var bottle: String = ""
    public var autoLaunch: Bool = true
    public var graphicsTarget: String = ""

    public init() {}
}

extension LibraryStore {
    public func loadSettings() throws -> WorkspaceSettings {
        let url = configurationDirectory.appendingPathComponent("settings.json")
        if FileManager.default.fileExists(atPath: url.path) {
            var settings = try JSONDecoder().decode(WorkspaceSettings.self, from: Data(contentsOf: url))
            settings.runtimeID = absolutePath(settings.runtimeID)
            settings.customPath = absolutePath(settings.customPath)
            return settings
        }
        let legacy = UserDefaults.standard
        var settings = WorkspaceSettings()
        settings.language = legacy.string(forKey: "interfaceLanguage").flatMap(AppLanguage.init(rawValue:))
        settings.runtimeID = legacy.string(forKey: "runtimeID") ?? ""
        settings.customPath = legacy.string(forKey: "customPath") ?? ""
        settings.bottle = legacy.string(forKey: "bottle") ?? ""
        settings.autoLaunch = legacy.object(forKey: "autoLaunch") as? Bool ?? true
        settings.graphicsTarget = legacy.string(forKey: "graphicsTarget") ?? ""
        return settings
    }

    public func saveSettings(_ settings: WorkspaceSettings) throws {
        var portable = settings
        portable.runtimeID = portablePath(settings.runtimeID)
        portable.customPath = portablePath(settings.customPath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: configurationDirectory, withIntermediateDirectories: true)
        try encoder.encode(portable).write(to: configurationDirectory.appendingPathComponent("settings.json"), options: .atomic)
    }
}
