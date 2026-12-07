import Foundation

public enum LibraryDiscovery {
    public static func preparedEntries(_ entries: [AppEntry], existing: [AppEntry], automaticGraphics: Bool,
                                       store: LibraryStore) -> [AppEntry] {
        guard automaticGraphics, !Task.isCancelled else { return entries }
        let keys = Set(existing.map { store.discoveryKey(for: $0) })
        return entries.map { discovered in
            guard !Task.isCancelled, discovered.architecture != .arm64,
                  !keys.contains(store.discoveryKey(for: discovered)), !discovered.isSteamClient,
                  !discovered.isSteamInstaller else { return discovered }
            let backend = GraphicsPlan.resolve(discovered, enabled: true).backend
            guard backend == .direct3D12 || backend == .vulkan else { return discovered }
            var entry = discovered
            entry.adaptivePerformance = true
            return entry
        }
    }

    public static func folders(for mode: LibraryScanMode, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        switch mode {
        case .off: return []
        case .quick: return ["Downloads", "Games", "Windows Games"].map { home.appendingPathComponent($0, isDirectory: true) }
        case .full: return diskFolders(home: home)
        }
    }

    private static func diskFolders(home: URL) -> [URL] {
        let files = FileManager.default
        let system = Set(["System", "Library", "Users", "Volumes", "private", "var", "tmp", "etc", "dev", "bin", "sbin", "usr", "cores"])
        let topLevel = (try? files.contentsOfDirectory(at: URL(fileURLWithPath: "/"),
                                                       includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        let volumes = files.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey],
                                               options: .skipHiddenVolumes) ?? []
        return [home, URL(fileURLWithPath: "/Users/Shared", isDirectory: true)]
            + topLevel.filter { !system.contains($0.lastPathComponent) }
            + volumes.filter {
                $0.path.hasPrefix("/Volumes/") && (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
            }
    }

    public static func installed(in store: LibraryStore, clients known: [AppEntry] = []) -> [AppEntry] {
        guard !Task.isCancelled else { return [] }
        var paths = Set<String>()
        let clients = (SteamLibrary.installedClients(store: store) + known).filter { entry in
            guard !Task.isCancelled else { return false }
            let url = URL(fileURLWithPath: entry.executablePath)
            return FileManager.default.fileExists(atPath: url.path) && store.initializedBottle(containing: url) != nil
                && paths.insert(store.discoveryKey(for: entry)).inserted
        }
        return clients + clients.flatMap { SteamLibrary.installedGames(client: $0, store: store) } + epicGames(in: store)
    }

    public static func scanWorkspace(store: LibraryStore, mode: LibraryScanMode = .full,
                                     includingFiles: Bool = true, known: [AppEntry] = []) -> [AppEntry] {
        guard mode != .off, !Task.isCancelled else { return [] }
        let installed = installed(in: store, clients: known.filter(\.isSteamClient))
        guard includingFiles, !Task.isCancelled else { return installed }
        var results = installed
        var paths = executablePaths(in: installed + known)
        let excluded = installed.compactMap(\.steamGame?.installationPath)
        results += executables(in: [store.downloadsDirectory], skipping: excluded, seen: &paths, store: store)
        let bottles = (try? FileManager.default.contentsOfDirectory(at: store.bottlesDirectory,
                                                                    includingPropertiesForKeys: nil)) ?? []
        let drives = bottles.filter { WorkspacePaths.identifier(in: $0.lastPathComponent) != nil && store.isBottleReady($0) }
            .map { $0.appendingPathComponent("drive_c", isDirectory: true) }
            .filter { store.relativeComponents($0, in: store.bottlesDirectory) != nil }
        if mode == .quick {
            results += executables(in: drives, skipping: excluded, seen: &paths, store: store, insideBottle: true, topLevelOnly: true)
        }
        let folders = mode == .quick
            ? drives.flatMap { drive in quickInstallFolders(in: drive).filter { store.relativeComponents($0, in: drive) != nil } }
            : drives
        results += executables(in: folders, skipping: excluded, seen: &paths, store: store, insideBottle: true)
        return results
    }

    private static func quickInstallFolders(in drive: URL) -> [URL] {
        let names = ["Program Files", "Program Files (x86)", "Games", "GOG Games", "Epic Games", "Steam"]
        let userFolder = drive.appendingPathComponent("users", isDirectory: true)
        let profiles = (try? FileManager.default.contentsOfDirectory(at: userFolder, includingPropertiesForKeys: nil,
                                                                     options: .skipsHiddenFiles)) ?? []
        return names.map { drive.appendingPathComponent($0, isDirectory: true) }
            + profiles.map { $0.appendingPathComponent("AppData/Local/Programs", isDirectory: true) }
    }

    public static func scanDisk(_ roots: [URL], store: LibraryStore, known: [AppEntry]) -> [AppEntry] {
        guard !Task.isCancelled else { return [] }
        var paths = executablePaths(in: known)
        let excluded = known.compactMap(\.steamGame?.installationPath) + [store.root.resolvingSymlinksInPath().path]
        return executables(in: roots, skipping: excluded, seen: &paths, store: store)
    }

    private static func executablePaths(in entries: [AppEntry]) -> Set<String> {
        let paths = entries.filter { $0.steamGame == nil }.map(\.executablePath) + entries.compactMap(\.importedFrom)
        return Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path })
    }

    private static func executables(in roots: [URL], skipping paths: [String], seen: inout Set<String>,
                                    store: LibraryStore, insideBottle: Bool = false, topLevelOnly: Bool = false) -> [AppEntry] {
        let files = FileManager.default
        let excluded = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path })
        let excludedNames = Set(excluded.map { URL(fileURLWithPath: $0).lastPathComponent })
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey]
        let ignored = Set(["node_modules", "site-packages", "dist-packages", "__pycache__", "packagecache", "buildinputs"])
        let windows = Set(["windows", "programdata", "steamapps", "$recycle.bin"])
        let homeLibrary = files.homeDirectoryForCurrentUser.appendingPathComponent("Library").resolvingSymlinksInPath().path
        var scanned = Set<String>()
        var entries: [AppEntry] = []
        for root in roots {
            if Task.isCancelled { return entries }
            let folder = root.resolvingSymlinksInPath()
            guard !excluded.contains(folder.path), scanned.insert(folder.path).inserted,
                  let walk = files.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                              options: topLevelOnly ? [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
                                                  : [.skipsHiddenFiles, .skipsPackageDescendants],
                                              errorHandler: { _, _ in true }) else { continue }
            while let url = walk.nextObject() as? URL {
                if Task.isCancelled { return entries }
                let name = url.lastPathComponent
                let lower = name.lowercased()
                guard let values = try? url.resourceValues(forKeys: keys), values.isSymbolicLink != true else { continue }
                if values.isDirectory == true {
                    if values.isPackage == true || ignored.contains(lower)
                        || (insideBottle && windows.contains(lower) && walk.level == 1)
                        || (insideBottle && lower == "steamapps")
                        || (lower == "windows" && url.deletingLastPathComponent().lastPathComponent == "drive_c")
                        || (!insideBottle && lower.hasPrefix("winlift")
                            && files.fileExists(atPath: url.appendingPathComponent(WorkspacePaths.marker).path))
                        || url.path == homeLibrary || (excludedNames.contains(name)
                            && excluded.contains(url.standardizedFileURL.resolvingSymlinksInPath().path)) {
                        walk.skipDescendants()
                    }
                    continue
                }
                guard values.isRegularFile == true, url.pathExtension.lowercased() == "exe" else { continue }
                let canonical = url.standardizedFileURL.resolvingSymlinksInPath().path
                guard seen.insert(canonical).inserted, let entry = try? store.makeEntry(for: url) else { continue }
                entries.append(entry)
            }
        }
        return entries
    }

    private struct EpicManifest: Decodable {
        let DisplayName: String
        let InstallLocation: String
        let LaunchExecutable: String
        let bIsIncompleteInstall: Bool?
    }

    private static func epicGames(in store: LibraryStore) -> [AppEntry] {
        let files = FileManager.default
        let bottles = (try? files.contentsOfDirectory(at: store.bottlesDirectory, includingPropertiesForKeys: nil)) ?? []
        return bottles.flatMap { prefix -> [AppEntry] in
            guard !Task.isCancelled, let bottleID = WorkspacePaths.identifier(in: prefix.lastPathComponent),
                  store.isBottleReady(prefix) else { return [] }
            let folder = prefix.appendingPathComponent("drive_c/ProgramData/Epic/EpicGamesLauncher/Data/Manifests")
            let manifests = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return manifests.compactMap { file in
                guard !Task.isCancelled, file.pathExtension.lowercased() == "item",
                      let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1024 * 1024,
                      let data = try? Data(contentsOf: file), let manifest = try? JSONDecoder().decode(EpicManifest.self, from: data),
                      manifest.bIsIncompleteInstall != true, !manifest.DisplayName.isEmpty,
                      let folder = WinePaths.hostURL(manifest.InstallLocation, prefix: prefix) else { return nil }
                let relative = manifest.LaunchExecutable.replacingOccurrences(of: "\\", with: "/")
                guard !relative.hasPrefix("/"), !relative.contains(":"), !relative.utf8.contains(0),
                      !relative.split(separator: "/").contains("..") else { return nil }
                let executable = folder.appendingPathComponent(relative)
                guard executable.pathExtension.lowercased() == "exe", store.relativeComponents(executable, in: folder) != nil,
                      var entry = try? store.makeEntry(for: executable) else { return nil }
                entry.name = manifest.DisplayName
                entry.source = .epic
                entry.wineBottleID = bottleID
                return entry
            }
        }
    }
}
