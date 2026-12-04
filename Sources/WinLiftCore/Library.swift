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
    public static var defaultRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        return support.appendingPathComponent("WinLift", isDirectory: true)
    }

    public init(root: URL = LibraryStore.defaultRoot) { self.root = root }

    public func load() throws -> [AppEntry] {
        let url = root.appendingPathComponent("library.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([AppEntry].self, from: Data(contentsOf: url))
    }

    public func save(_ entries: [AppEntry]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(entries).write(to: root.appendingPathComponent("library.json"), options: .atomic)
    }

    public func makeEntry(for url: URL) throws -> AppEntry {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let info = try PEInspector.inspect(canonical)
        guard !info.isDLL else { throw WinLiftError.invalidExecutable("此文件是 DLL，不能作为应用启动。") }
        return AppEntry(name: url.deletingPathExtension().lastPathComponent,
                        executablePath: canonical.path, architecture: info.architecture)
    }

    public func bottleURL(for id: UUID) -> URL {
        bottlesDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public func initializedBottle(containing executable: URL) -> URL? {
        let bottles = bottlesDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let path = executable.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let rootPath = bottles.pathComponents
        guard path.starts(with: rootPath) else { return nil }

        let relativePath = Array(path.dropFirst(rootPath.count))
        guard relativePath.count >= 3, UUID(uuidString: relativePath[0]) != nil,
              relativePath[1] == "drive_c" else { return nil }
        let prefix = bottles.appendingPathComponent(relativePath[0], isDirectory: true)
        return isBottleReady(prefix) ? prefix : nil
    }

    func isBottleReady(_ prefix: URL) -> Bool {
        let files = FileManager.default
        return files.fileExists(atPath: prefix.appendingPathComponent(".winlift-ready").path)
            && files.fileExists(atPath: prefix.appendingPathComponent("system.reg").path)
    }

    private var bottlesDirectory: URL {
        root.appendingPathComponent("Bottles", isDirectory: true)
    }

    public func logURL(for id: UUID) -> URL {
        root.appendingPathComponent("Logs", isDirectory: true).appendingPathComponent("\(id.uuidString).log")
    }
}
