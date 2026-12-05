import Foundation

public extension LibraryStore {
    func prepareWorkspace() throws {
        var renderingCaches = [WorkspacePaths.project?.appendingPathComponent("Cache/Rendering")].compactMap { $0 }
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            renderingCaches.append(caches.appendingPathComponent("WinLift/Rendering"))
        }
        try prepareWorkspace(migratingFrom: WorkspacePaths.legacyData, renderingCaches: renderingCaches)
    }
}

extension LibraryStore {
    func prepareWorkspace(migratingFrom legacy: URL, renderingCaches: [URL] = []) throws {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        guard files.isWritableFile(atPath: root.path) else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("请将整个 WinLift 文件夹复制到可写位置再打开。",
                                                                    "Copy the entire WinLift folder to a writable location before opening it."))
        }
        for directory in [configurationDirectory, downloadsDirectory, bottlesDirectory, cacheDirectory, logsDirectory] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let staging = configurationDirectory.appendingPathComponent("旧版数据", isDirectory: true)
        if !files.fileExists(atPath: staging.path), !files.fileExists(atPath: libraryURL.path),
           legacy.standardizedFileURL != root.standardizedFileURL, files.fileExists(atPath: legacy.path) {
            try files.moveItem(at: legacy, to: staging)
        }
        if files.fileExists(atPath: staging.path) {
            try migrate(staging: staging, legacy: legacy, renderingCaches: renderingCaches)
        }
    }
}

private extension LibraryStore {
    func migrate(staging: URL, legacy: URL, renderingCaches: [URL]) throws {
        let files = FileManager.default
        let legacyLibrary = staging.appendingPathComponent("library.json")
        let entries = files.fileExists(atPath: legacyLibrary.path)
            ? try JSONDecoder().decode([AppEntry].self, from: Data(contentsOf: legacyLibrary)) : []
        let oldBottles = staging.appendingPathComponent("Bottles", isDirectory: true)
        if files.fileExists(atPath: oldBottles.path) {
            for bottle in try files.contentsOfDirectory(at: oldBottles, includingPropertiesForKeys: nil) {
                guard let id = UUID(uuidString: bottle.lastPathComponent) else { continue }
                let name = legacyName(for: id, entries: entries, staging: staging, legacy: legacy)
                try files.moveItem(at: bottle, to: bottleURL(for: id, name: name))
            }
            if try files.contentsOfDirectory(atPath: oldBottles.path).isEmpty { try files.removeItem(at: oldBottles) }
        }

        let folders = [
            ("Benchmarks", configurationDirectory.appendingPathComponent("基准测试")),
            ("EngineRules", configurationDirectory.appendingPathComponent("引擎规则")),
            ("Performance", configurationDirectory.appendingPathComponent("性能")),
            ("Logs", logsDirectory)
        ]
        for (name, destination) in folders { try mergeFolder(staging.appendingPathComponent(name), into: destination) }
        try mergeFolder(configurationDirectory.appendingPathComponent("性能/Live"),
                        into: cacheDirectory.appendingPathComponent("运行时记录"))

        for prefix in try files.contentsOfDirectory(at: bottlesDirectory, includingPropertiesForKeys: nil)
            where isBottleReady(prefix) {
            try organizeWineProfile(in: prefix)
        }

        let rendering = cacheDirectory.appendingPathComponent("渲染缓存", isDirectory: true)
        for original in renderingCaches { try mergeFolder(original, into: rendering) }

        if !files.fileExists(atPath: libraryURL.path) {
            let relocated = entries.map { entry in entry.mappingPaths { path in
                guard let parts = relativeComponents(URL(fileURLWithPath: path), in: legacy),
                      parts.count >= 3, parts[0] == "Bottles", let id = UUID(uuidString: parts[1]) else { return path }
                return bottleURL(for: id).appendingPathComponent(parts.dropFirst(2).joined(separator: "/")).path
            } }
            try save(relocated)
        }
        if files.fileExists(atPath: legacyLibrary.path) { try files.removeItem(at: legacyLibrary) }
        let leftover = try files.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        if leftover.allSatisfy({ $0.lastPathComponent == ".DS_Store" }) {
            try files.removeItem(at: staging)
        } else {
            let preserved = configurationDirectory.appendingPathComponent("旧版其他文件", isDirectory: true)
            try mergeFolder(staging, into: preserved)
        }
    }

    func legacyName(for id: UUID, entries: [AppEntry], staging: URL, legacy: URL) -> String {
        let original = legacy.appendingPathComponent("Bottles/\(id.uuidString)")
        if let entry = entries.first(where: { $0.steamGame == nil && ($0.id == id ||
            relativeComponents(URL(fileURLWithPath: $0.executablePath), in: original) != nil) }) {
            return entry.isSteamClient ? "Steam" : entry.name
        }
        if entries.contains(where: { $0.steamGame != nil &&
            relativeComponents(URL(fileURLWithPath: $0.executablePath), in: original) != nil }) { return "Steam" }
        let log = staging.appendingPathComponent("Logs/\(id.uuidString).log")
        if let contents = try? String(contentsOf: log, encoding: .utf8) {
            for line in contents.split(whereSeparator: \.isNewline).reversed() {
                if line.hasPrefix("启动 ") { return String(line.dropFirst("启动 ".count)) }
                if line.hasPrefix("Launching ") { return String(line.dropFirst("Launching ".count)) }
            }
        }
        return "Wine"
    }

    func mergeFolder(_ source: URL, into destination: URL) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: source.path) else { return }
        if !files.fileExists(atPath: destination.path) {
            try files.moveItem(at: source, to: destination)
            return
        }
        for child in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            let target = destination.appendingPathComponent(child.lastPathComponent)
            if files.fileExists(atPath: target.path) {
                let alternate = destination.appendingPathComponent("旧版-\(UUID().uuidString)-\(child.lastPathComponent)")
                try files.moveItem(at: child, to: alternate)
            } else {
                try files.moveItem(at: child, to: target)
            }
        }
        try files.removeItem(at: source)
    }
}
