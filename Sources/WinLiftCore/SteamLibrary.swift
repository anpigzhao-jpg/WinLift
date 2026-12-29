import Foundation

public struct SteamGame: Codable, Equatable, Sendable {
    public let appID: UInt32
    public let installationPath: String
    public let gameExecutablePath: String?

    public init(appID: UInt32, installationPath: String, gameExecutablePath: String? = nil) {
        self.appID = appID
        self.installationPath = installationPath
        self.gameExecutablePath = gameExecutablePath
    }
}

public enum SteamLibrary {
    public static func installedClients(store: LibraryStore) -> [AppEntry] {
        let bottles = (try? FileManager.default.contentsOfDirectory(at: store.bottlesDirectory,
                                                                      includingPropertiesForKeys: nil)) ?? []
        return bottles.compactMap { installedClient(in: $0, store: store) }
    }

    public static func installedClient(in prefix: URL, store: LibraryStore) -> AppEntry? {
        guard !Task.isCancelled, WorkspacePaths.identifier(in: prefix.lastPathComponent) != nil,
              store.isBottleReady(prefix) else { return nil }
        let defaults = ["Program Files (x86)/Steam/steam.exe", "Program Files/Steam/steam.exe", "Steam/steam.exe"].map {
            prefix.appendingPathComponent("drive_c/\($0)")
        }
        func client(at executable: URL) -> AppEntry? {
            guard executable.lastPathComponent.lowercased() == "steam.exe",
                  FileManager.default.isReadableFile(atPath: executable.path),
                  let bottle = store.initializedBottle(containing: executable),
                  bottle.resolvingSymlinksInPath().path == prefix.resolvingSymlinksInPath().path,
                  let info = try? PEInspector.inspect(executable), !info.isDLL, info.architecture != .arm64 else { return nil }
            return AppEntry(name: "Steam", executablePath: executable.resolvingSymlinksInPath().path, architecture: info.architecture)
        }
        return defaults.lazy.compactMap(client).first ?? registryClients(in: prefix).lazy.compactMap(client).first
    }

    private static func registryClients(in prefix: URL) -> [URL] {
        let keys = [#"software\valve\steam"#, #"software\wow6432node\valve\steam"#]
        var clients: [URL] = []
        for filename in ["user.reg", "system.reg"] {
            if Task.isCancelled { return [] }
            let file = prefix.appendingPathComponent(filename)
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            let limit = 16 * 1024 * 1024
            guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { continue }
            var inSteamKey = false
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                if Task.isCancelled { return [] }
                if line.hasPrefix("[") {
                    let key = line.dropFirst().prefix(while: { $0 != "]" })
                        .replacingOccurrences(of: #"\\"#, with: "\\")
                    inSteamKey = keys.contains(key.lowercased())
                    continue
                }
                guard inSteamKey, let separator = line.firstIndex(of: "=") else { continue }
                let name = line[..<separator].lowercased()
                guard [#""steamexe""#, #""steampath""#, #""installpath""#].contains(name) else { continue }
                let value = line[line.index(after: separator)...]
                guard value.count > 2, value.first == "\"", value.last == "\"" else { continue }
                let path = value.dropFirst().dropLast().replacingOccurrences(of: #"\\"#, with: "\\")
                guard let url = WinePaths.hostURL(path, prefix: prefix) else { continue }
                clients.append(name == #""steamexe""# ? url : url.appendingPathComponent("steam.exe"))
            }
        }
        return clients
    }

    public static func installedGames(client: AppEntry, store: LibraryStore) -> [AppEntry] {
        let executable = URL(fileURLWithPath: client.executablePath)
        guard !Task.isCancelled, client.steamGame == nil, executable.lastPathComponent.lowercased() == "steam.exe",
              let prefix = store.initializedBottle(containing: executable) else { return [] }
        let files = FileManager.default
        let steamapps = executable.deletingLastPathComponent().appendingPathComponent("steamapps")
        let catalog = ValveKeyValues.read(steamapps.appendingPathComponent("libraryfolders.vdf"))?.object("libraryfolders")
        let libraries = steamLibraries(steamapps, catalog: catalog, prefix: prefix)

        var apps = Set<UInt32>()
        var result: [AppEntry] = []
        for library in libraries {
            if Task.isCancelled { return [] }
            let manifests = (try? files.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? []
            for manifest in manifests where manifest.pathExtension == "acf" && manifest.lastPathComponent.hasPrefix("appmanifest_") {
                guard !Task.isCancelled, let installed = ValveKeyValues.read(manifest)?.object("AppState"),
                      let id = installed.string("appid").flatMap(UInt32.init), id > 0, id != 228980,
                      manifest.deletingPathExtension().lastPathComponent == "appmanifest_\(id)",
                      let flags = installed.string("StateFlags").flatMap(UInt32.init), flags & 4 != 0,
                      let name = installed.string("name"), !name.isEmpty,
                      let folder = installed.string("installdir"), !folder.isEmpty,
                      folder != ".", folder != "..", !folder.contains("/"), !folder.contains("\\"),
                      !folder.utf8.contains(0) else { continue }
                let path = library.appendingPathComponent("common", isDirectory: true)
                    .appendingPathComponent(folder, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
                var directory: ObjCBool = false
                guard files.fileExists(atPath: path.path, isDirectory: &directory), directory.boolValue,
                      apps.insert(id).inserted else { continue }
                var entry = AppEntry(name: name, executablePath: client.executablePath, architecture: client.architecture)
                let executable = primaryExecutable(in: path, gameName: name, appID: id)
                entry.steamGame = SteamGame(appID: id, installationPath: path.path,
                                            gameExecutablePath: executable?.standardizedFileURL.resolvingSymlinksInPath().path)
                result.append(entry)
            }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func confirmedUninstalledGames(known: [AppEntry], installed: [AppEntry], store: LibraryStore) -> [AppEntry] {
        let installedKeys = Set(installed.filter { $0.steamGame != nil }.map { store.discoveryKey(for: $0) })
        return known.filter { entry in
            !Task.isCancelled && entry.steamGame != nil && !installedKeys.contains(store.discoveryKey(for: entry))
                && uninstalledLibrary(for: entry, store: store) != nil
        }
    }

    static func uninstalledLibrary(for entry: AppEntry, store: LibraryStore) -> URL? {
        let executable = URL(fileURLWithPath: entry.executablePath)
        guard let game = entry.steamGame, game.appID > 0,
              executable.lastPathComponent.lowercased() == "steam.exe",
              let prefix = store.initializedBottle(containing: executable) else { return nil }
        let folder = URL(fileURLWithPath: game.installationPath)
        let common = folder.deletingLastPathComponent()
        let library = common.deletingLastPathComponent()
        let files = FileManager.default
        let manifest = "appmanifest_\(game.appID).acf"
        // An unavailable library can look empty. Require successful reads of both parent directories.
        guard common.lastPathComponent.lowercased() == "common", library.lastPathComponent.lowercased() == "steamapps",
              let manifests = try? files.contentsOfDirectory(atPath: library.path),
              !manifests.contains(where: { $0.caseInsensitiveCompare(manifest) == .orderedSame }),
              let folders = try? files.contentsOfDirectory(atPath: common.path),
              !folders.contains(where: { $0.caseInsensitiveCompare(folder.lastPathComponent) == .orderedSame }) else { return nil }

        let steamapps = executable.deletingLastPathComponent().appendingPathComponent("steamapps")
        let catalogFile = steamapps.appendingPathComponent("libraryfolders.vdf")
        let catalog = ValveKeyValues.read(catalogFile)?.object("libraryfolders")
        guard catalog != nil || !files.fileExists(atPath: catalogFile.path),
              !steamLibraries(steamapps, catalog: catalog, prefix: prefix).contains(where: {
                  files.fileExists(atPath: $0.appendingPathComponent(manifest).path)
              }) else { return nil }
        // Steam can leave a stale app ID in the original library after a successful uninstall.
        // A registration in a different or offline library still protects the game from cleanup.
        for registered in catalog?.values.filter({ $0.object?.object("apps")?[String(game.appID)] != nil }) ?? [] {
            let path = registered.object?.string("path").flatMap { WinePaths.hostURL($0, prefix: prefix) }
            let registeredLibrary = path?.appendingPathComponent("steamapps").resolvingSymlinksInPath()
            guard registeredLibrary?.path == library.resolvingSymlinksInPath().path else { return nil }
        }
        return library
    }

    private static func steamLibraries(_ steamapps: URL, catalog: [String: ValveKeyValues]?, prefix: URL) -> [URL] {
        var libraries = [steamapps]
        if let catalog {
            for (key, value) in catalog where UInt32(key) != nil {
                let path = value.object?.string("path") ?? value.string
                if let path, let library = WinePaths.hostURL(path, prefix: prefix) {
                    libraries.append(library.appendingPathComponent("steamapps"))
                }
            }
        }
        return libraries
    }

    private static func primaryExecutable(in folder: URL, gameName: String, appID: UInt32) -> URL? {
        let candidates = GraphicsPlan.gameExecutables(at: folder)
        let names = [gameName, folder.lastPathComponent] + (appID == 367500 ? ["DDDA"] : [])
        func normalized(_ value: String) -> String { String(value.lowercased().filter(\.isLetter)) }
        if let match = candidates.first(where: { file in
            let name = normalized(file.deletingPathExtension().lastPathComponent)
            return !name.isEmpty && names.contains(where: { normalized($0) == name })
        }) { return match }
        return candidates.count == 1 ? candidates.first : nil
    }
}

enum WinePaths {
    static func hostURL(_ path: String, prefix: URL) -> URL? {
        guard !path.utf8.contains(0) else { return nil }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
        let absolute = path.replacingOccurrences(of: "\\", with: "/")
        guard absolute.dropFirst(2).first == "/" else { return nil }
        let parts = absolute.split(separator: "/")
        guard let drive = parts.first, drive.utf8.count == 2,
              drive.last == ":", let letter = drive.utf8.first, (65...90).contains(letter) || (97...122).contains(letter),
              !parts.dropFirst().contains("..") else { return nil }
        let root = prefix.appendingPathComponent("dosdevices/\(drive.lowercased())")
        guard FileManager.default.fileExists(atPath: root.path) else { return nil }
        return parts.dropFirst().reduce(root.resolvingSymlinksInPath()) {
            $0.appendingPathComponent(String($1))
        }.standardizedFileURL
    }

    static func windowsPath(_ url: URL, prefix: URL) -> String? {
        DriveMappings(prefix: prefix).windowsPath(url)
    }

    struct DriveMappings {
        private let drives: [(name: String, components: [String])]

        init(prefix: URL) {
            let dosDevices = prefix.appendingPathComponent("dosdevices")
            let children = (try? FileManager.default.contentsOfDirectory(at: dosDevices, includingPropertiesForKeys: nil)) ?? []
            drives = children.compactMap { drive in
                let name = drive.lastPathComponent
                guard name.utf8.count == 2, name.last == ":",
                      let letter = name.lowercased().utf8.first, (97...122).contains(letter) else { return nil }
                let base = drive.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                guard base != drive.standardizedFileURL.pathComponents else { return nil }
                return (name.uppercased(), base)
            }
        }

        func windowsPath(_ url: URL) -> String? {
            let path = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            let matches = drives.filter { path.starts(with: $0.components) }
            guard let drive = matches.max(by: { $0.components.count < $1.components.count }) else { return nil }
            let rest = path.dropFirst(drive.components.count)
            guard rest.allSatisfy({ !$0.contains("\\") && !$0.contains(":") }) else { return nil }
            return drive.name + "\\" + rest.joined(separator: "\\")
        }
    }
}

private indirect enum ValveKeyValues {
    case value(String)
    case table([String: ValveKeyValues])

    var string: String? { if case .value(let value) = self { return value }; return nil }
    var object: [String: ValveKeyValues]? { if case .table(let value) = self { return value }; return nil }

    static func read(_ url: URL) -> [String: ValveKeyValues]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 2 * 1024 * 1024 + 1), data.count <= 2 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8),
              let expression = try? NSRegularExpression(pattern: #""(?:\\.|[^"\\])*"|//[^\r\n]*|[{}]"#)
        else { return nil }
        let tokens = expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text).map { text[$0] } }
            .filter { !$0.hasPrefix("//") }
        var index = 0
        return parse(tokens, index: &index, depth: 0)
    }

    private static func parse(_ tokens: [Substring], index: inout Int, depth: Int) -> [String: ValveKeyValues]? {
        guard depth < 32 else { return nil }
        var values: [String: ValveKeyValues] = [:]
        while index < tokens.count {
            let key = tokens[index]
            index += 1
            if key == "}" { return depth > 0 ? values : nil }
            guard key.first == "\"", index < tokens.count else { return nil }
            let value = tokens[index]
            index += 1
            if value == "{" {
                guard let contents = parse(tokens, index: &index, depth: depth + 1) else { return nil }
                values[unquote(key)] = .table(contents)
            } else {
                guard value.first == "\"" else { return nil }
                values[unquote(key)] = .value(unquote(value))
            }
        }
        return depth == 0 ? values : nil
    }

    private static func unquote(_ token: Substring) -> String {
        var output = ""
        var iterator = token.dropFirst().dropLast().makeIterator()
        while let char = iterator.next() {
            if char == "\\", let escaped = iterator.next() {
                if escaped != "\\" && escaped != "\"" { output.append("\\") }
                output.append(escaped)
            } else {
                output.append(char)
            }
        }
        return output
    }
}

private extension Dictionary where Key == String, Value == ValveKeyValues {
    func field(_ name: String) -> Value? {
        self[name] ?? first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
    func object(_ name: String) -> [String: ValveKeyValues]? { field(name)?.object }
    func string(_ name: String) -> String? { field(name)?.string }
}
