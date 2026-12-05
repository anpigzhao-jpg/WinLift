import Foundation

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
    public var isSteamClient: Bool {
        steamGame == nil && URL(fileURLWithPath: executablePath).lastPathComponent.lowercased() == "steam.exe"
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
    public var configurationDirectory: URL { root.appendingPathComponent("配置", isDirectory: true) }
    public var downloadsDirectory: URL { root.appendingPathComponent("下载", isDirectory: true) }
    public var bottlesDirectory: URL { root.appendingPathComponent("游戏数据", isDirectory: true) }
    public var cacheDirectory: URL { root.appendingPathComponent("缓存", isDirectory: true) }
    public var logsDirectory: URL { root.appendingPathComponent("日志", isDirectory: true) }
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

    func portablePath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        let base = root.standardizedFileURL.pathComponents
        let source = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        if source.count > base.count, source.starts(with: base) { return source.dropFirst(base.count).joined(separator: "/") }
        guard let components = relativeComponents(URL(fileURLWithPath: path), in: root) else { return path }
        return components.joined(separator: "/")
    }

    func absolutePath(_ path: String) -> String {
        guard !path.isEmpty, !path.hasPrefix("/") else { return path }
        let parts = path.split(separator: "/")
        guard !parts.contains("..") else { return path }
        return root.appendingPathComponent(path).standardizedFileURL.path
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
        if relativeComponents(executable, in: root) != nil { return entry }

        let files = FileManager.default
        let source = includingFolder ? executable.deletingLastPathComponent() : executable
        let home = files.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let broadFolders = [home] + ["Desktop", "Documents", "Downloads"].map { home.appendingPathComponent($0) }
        if includingFolder && (relativeComponents(root, in: source) != nil || source.path == "/"
            || broadFolders.contains(where: { $0.resolvingSymlinksInPath().path == source.path })) {
            throw WinLiftError.invalidExecutable(AppLanguage.text("请选择具体的游戏文件夹。", "Choose the game's own folder."))
        }
        try files.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        var destination = downloadsDirectory.appendingPathComponent(source.lastPathComponent, isDirectory: includingFolder)
        var number = 2
        while files.fileExists(atPath: destination.path) {
            if !includingFolder, files.contentsEqual(atPath: source.path, andPath: destination.path) {
                return try makeEntry(for: destination)
            }
            let name = includingFolder ? source.lastPathComponent : source.deletingPathExtension().lastPathComponent
            destination = downloadsDirectory.appendingPathComponent("\(name) \(number)", isDirectory: includingFolder)
            if !includingFolder { destination.appendPathExtension(source.pathExtension) }
            number += 1
        }
        let staging = downloadsDirectory.appendingPathComponent(".导入-\(entry.id.uuidString)")
        defer { try? files.removeItem(at: staging) }
        try files.copyItem(at: source, to: staging)
        try files.moveItem(at: staging, to: destination)
        var imported = entry
        imported.executablePath = (includingFolder ? destination.appendingPathComponent(executable.lastPathComponent) : destination).path
        return imported
    }

    public func bottleURL(for id: UUID, name: String? = nil) -> URL {
        let files = FileManager.default
        let directories = (try? files.contentsOfDirectory(at: bottlesDirectory, includingPropertiesForKeys: nil)) ?? []
        if let existing = directories.first(where: { UUID(uuidString: String($0.lastPathComponent.suffix(36))) == id }) {
            return existing
        }
        return bottlesDirectory.appendingPathComponent(WorkspacePaths.namedFolder(name ?? "", id: id), isDirectory: true)
    }

    public func initializedBottle(containing executable: URL) -> URL? {
        guard let relativePath = relativeComponents(executable, in: bottlesDirectory),
              relativePath.count >= 3, UUID(uuidString: String(relativePath[0].suffix(36))) != nil,
              relativePath[1] == "drive_c" else { return nil }
        let prefix = bottlesDirectory.resolvingSymlinksInPath().appendingPathComponent(relativePath[0], isDirectory: true)
        return isBottleReady(prefix) ? prefix : nil
    }

    func isBottleReady(_ prefix: URL) -> Bool {
        let files = FileManager.default
        return files.fileExists(atPath: prefix.appendingPathComponent(".winlift-ready").path)
            && files.fileExists(atPath: prefix.appendingPathComponent("system.reg").path)
    }

    public func logURL(for id: UUID) -> URL {
        logsDirectory.appendingPathComponent("\(id.uuidString).log")
    }
}

extension AppEntry {
    func mappingPaths(_ transform: (String) -> String) -> Self {
        var entry = self
        entry.executablePath = transform(executablePath)
        if let game = steamGame {
            entry.steamGame = SteamGame(appID: game.appID, installationPath: transform(game.installationPath))
        }
        return entry
    }
}
