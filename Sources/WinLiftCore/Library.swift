import Foundation

public enum AppSource: String, Codable, Sendable {
    case steam, epic, standalone
}

public struct AppEntry: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var executablePath: String
    public var architecture: PEArchitecture
    public var addedAt: Date
    public var lastLaunchedAt: Date?
    public var adaptivePerformance: Bool?
    public var lowInputLatency: Bool?
    public var gameSettings: GameSettings?
    public var steamGame: SteamGame?
    public var source: AppSource?
    public var isHidden: Bool?
    public var importedFrom: String?
    public var wineBottleID: UUID?
    public var libraryPath: String { steamGame?.gameExecutablePath ?? steamGame?.installationPath ?? executablePath }
    public var librarySource: AppSource {
        if steamGame != nil || isSteamClient || isSteamInstaller { return .steam }
        if let source { return source }
        let parts = URL(fileURLWithPath: executablePath).pathComponents.map { $0.lowercased() }
        if parts.contains("steamapps") { return .steam }
        let filename = parts.last ?? ""
        if parts.contains("epic games") || filename.hasPrefix("epicgameslauncher") || filename.hasPrefix("epicinstaller") {
            return .epic
        }
        return .standalone
    }
    public var isSteamClient: Bool {
        steamGame == nil && URL(fileURLWithPath: executablePath).lastPathComponent.lowercased() == "steam.exe"
    }
    public var isSteamInstaller: Bool {
        guard steamGame == nil else { return false }
        let file = URL(fileURLWithPath: executablePath).deletingPathExtension().lastPathComponent
        return file.range(of: #"^steamsetup(?:[ -][0-9]+| \([0-9]+\))?$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public init(id: UUID = UUID(), name: String, executablePath: String,
                architecture: PEArchitecture, addedAt: Date = Date(), lastLaunchedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.executablePath = executablePath
        self.architecture = architecture
        self.addedAt = addedAt
        self.lastLaunchedAt = lastLaunchedAt
    }
}

public struct LibraryStore: Sendable {
    public let root: URL
    public static var defaultRoot: URL { WorkspacePaths.root }
    public var configurationDirectory: URL { root.appendingPathComponent("Config", isDirectory: true) }
    public var downloadsDirectory: URL { root.appendingPathComponent("Downloads", isDirectory: true) }
    public var bottlesDirectory: URL { root.appendingPathComponent("GameData", isDirectory: true) }
    public var cacheDirectory: URL { root.appendingPathComponent("Cache", isDirectory: true) }
    public var logsDirectory: URL { root.appendingPathComponent("Logs", isDirectory: true) }
    var libraryURL: URL { configurationDirectory.appendingPathComponent("library.json") }

    public init(root: URL = LibraryStore.defaultRoot) { self.root = root }

    public func load() throws -> [AppEntry] {
        guard FileManager.default.fileExists(atPath: libraryURL.path) else { return [] }
        let entries = try JSONDecoder().decode([AppEntry].self, from: Data(contentsOf: libraryURL))
        return entries.map { $0.mappingPaths(absolutePath) }
    }

    public func save(_ entries: [AppEntry]) throws {
        try FileManager.default.createDirectory(at: configurationDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(entries.map { $0.mappingPaths(portablePath) }).write(to: libraryURL, options: .atomic)
    }

    public func discoveryKey(for entry: AppEntry) -> String {
        let path = portablePath(URL(fileURLWithPath: entry.executablePath).resolvingSymlinksInPath().path)
        return entry.steamGame.map { "\(path)#steam:\($0.appID)" } ?? path
    }

    func portablePath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        let source = path.split(separator: "/")
        if !source.contains("..") {
            for alias in [root, root.standardizedFileURL, root.resolvingSymlinksInPath()] {
                let base = alias.path.split(separator: "/")
                if source.count > base.count, source.starts(with: base) {
                    return source.dropFirst(base.count).joined(separator: "/")
                }
            }
        }
        guard let components = relativeComponents(URL(fileURLWithPath: path), in: root) else { return path }
        return components.joined(separator: "/")
    }

    func absolutePath(_ path: String) -> String {
        let relative = path.hasPrefix("/") ? portablePath(path) : path
        let parts = relative.split(separator: "/")
        guard !relative.hasPrefix("/"), let first = parts.first, !parts.contains("..") else { return path }
        let updated = Self.legacyDirectoryNames[String(first)] ?? String(first)
        var components = [updated] + parts.dropFirst().map(String.init)
        if updated == bottlesDirectory.lastPathComponent, components.count >= 3,
           let id = WorkspacePaths.identifier(in: components[1]),
           !FileManager.default.fileExists(atPath: bottlesDirectory.appendingPathComponent(components[1]).path) {
            let bottle = bottleURL(for: id)
            if FileManager.default.fileExists(atPath: bottle.path) { components[1] = bottle.lastPathComponent }
        }
        return root.appendingPathComponent(components.joined(separator: "/"))
            .standardizedFileURL.path
    }

    func relativeComponents(_ location: URL, in directory: URL) -> [String]? {
        let parent = directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let child = location.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard child.count > parent.count, child.starts(with: parent) else { return nil }
        return Array(child.dropFirst(parent.count))
    }

    public func makeEntry(for url: URL) throws -> AppEntry {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let info = try PEInspector.inspect(canonical)
        guard !info.isDLL else { throw WinLiftError.invalidExecutable(AppLanguage.text("此文件是 DLL，不能作为应用启动。", "A DLL cannot be launched as an app.")) }
        return AppEntry(name: url.deletingPathExtension().lastPathComponent,
                        executablePath: canonical.path, architecture: info.architecture)
    }

    public func importExecutable(_ url: URL, includingFolder: Bool = false) throws -> AppEntry {
        let entry = try makeEntry(for: url)
        let executable = URL(fileURLWithPath: entry.executablePath)
        let files = FileManager.default
        let source = includingFolder ? executable.deletingLastPathComponent() : executable
        let base = includingFolder ? source.lastPathComponent : source.deletingPathExtension().lastPathComponent
        let name = Self.safeDownloadName(base, isDirectory: includingFolder)
        let filename = includingFolder ? name : "\(name).exe"
        if let existing = relativeComponents(executable, in: root),
           includingFolder || existing.count != 2 || existing.first != downloadsDirectory.lastPathComponent
                || filename == executable.lastPathComponent { return entry }

        let home = files.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let broadFolders = [home] + ["Desktop", "Documents", "Downloads"].map { home.appendingPathComponent($0) }
        if includingFolder && (relativeComponents(root, in: source) != nil || source.path == "/"
            || broadFolders.contains(where: { $0.resolvingSymlinksInPath().path == source.path })) {
            throw WinLiftError.invalidExecutable(AppLanguage.text("请选择具体的游戏文件夹。", "Choose the game's own folder."))
        }
        try files.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        var destination = downloadsDirectory.appendingPathComponent(filename, isDirectory: includingFolder)
        var number = 2
        while files.fileExists(atPath: destination.path) {
            if !includingFolder, files.contentsEqual(atPath: source.path, andPath: destination.path) {
                var imported = entry
                imported.executablePath = destination.path
                imported.importedFrom = entry.executablePath
                return imported
            }
            destination = downloadsDirectory.appendingPathComponent("\(name) \(number)", isDirectory: includingFolder)
            if !includingFolder { destination.appendPathExtension("exe") }
            number += 1
        }
        let staging = downloadsDirectory.appendingPathComponent(".import-\(entry.id.uuidString)")
        defer { try? files.removeItem(at: staging) }
        try files.copyItem(at: source, to: staging)
        try files.moveItem(at: staging, to: destination)
        var imported = entry
        imported.executablePath = (includingFolder ? destination.appendingPathComponent(executable.lastPathComponent) : destination).path
        imported.importedFrom = entry.executablePath
        return imported
    }

    static func safeDownloadName(_ name: String, isDirectory: Bool) -> String {
        String(WorkspacePaths.asciiName(name, fallback: isDirectory ? "Game" : "Setup").prefix(120))
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    public func bottleURL(for id: UUID, name: String? = nil) -> URL {
        bottleURL(for: id, name: name ?? "", in: bottlesDirectory)
    }

    func toolkitBottle(for entry: AppEntry) -> URL {
        let directory = bottlesDirectory.appendingPathComponent("GPTK", isDirectory: true)
        return bottleURL(for: entry.id, name: "GPTK-\(entry.name)", in: directory)
    }

    private func bottleURL(for id: UUID, name: String, in directory: URL) -> URL {
        let files = FileManager.default
        let directories = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        if let existing = directories.first(where: { WorkspacePaths.identifier(in: $0.lastPathComponent) == id }) {
            return existing
        }
        return directory.appendingPathComponent(WorkspacePaths.namedFolder(name, id: id), isDirectory: true)
    }

    public func initializedBottle(containing executable: URL) -> URL? {
        guard let relativePath = relativeComponents(executable, in: bottlesDirectory),
              relativePath.count >= 3, WorkspacePaths.identifier(in: relativePath[0]) != nil,
              relativePath[1] == "drive_c" else { return nil }
        let prefix = bottlesDirectory.resolvingSymlinksInPath().appendingPathComponent(relativePath[0], isDirectory: true)
        return isBottleReady(prefix) ? prefix : nil
    }

    public func initializedBottle(for entry: AppEntry) -> URL? {
        if let prefix = initializedBottle(containing: URL(fileURLWithPath: entry.executablePath)) { return prefix }
        guard let id = entry.wineBottleID else { return nil }
        let prefix = bottleURL(for: id)
        return isBottleReady(prefix) ? prefix.resolvingSymlinksInPath() : nil
    }

    func isBottleReady(_ prefix: URL) -> Bool {
        let files = FileManager.default
        return files.fileExists(atPath: prefix.appendingPathComponent(".winlift-ready").path)
            && files.fileExists(atPath: prefix.appendingPathComponent("system.reg").path)
    }

    public func logURL(for id: UUID) -> URL {
        mostRecentDiagnosticLog(for: id) ?? logsDirectory.appendingPathComponent("\(id.uuidString).log")
    }
}

extension AppEntry {
    func mappingPaths(_ transform: (String) -> String) -> Self {
        var entry = self
        entry.executablePath = transform(executablePath)
        entry.importedFrom = importedFrom.map(transform)
        if let game = steamGame {
            entry.steamGame = SteamGame(appID: game.appID, installationPath: transform(game.installationPath),
                                        gameExecutablePath: game.gameExecutablePath.map(transform))
        }
        return entry
    }
}
