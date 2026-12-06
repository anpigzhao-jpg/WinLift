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
    static let legacyDirectoryNames = [
        "配置": "Config", "下载": "Downloads", "游戏数据": "GameData", "缓存": "Cache", "日志": "Logs"
    ]

    func prepareWorkspace(migratingFrom legacy: URL, renderingCaches: [URL] = []) throws {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        guard files.isWritableFile(atPath: root.path) else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("请将整个 WinLift 文件夹复制到可写位置再打开。",
                                                                    "Copy the entire WinLift folder to a writable location before opening it."))
        }
        try moveLocalizedDirectories()
        for directory in [configurationDirectory, downloadsDirectory, bottlesDirectory, cacheDirectory, logsDirectory] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let staging = configurationDirectory.appendingPathComponent("LegacyData", isDirectory: true)
        if !files.fileExists(atPath: staging.path), !files.fileExists(atPath: libraryURL.path),
           legacy.standardizedFileURL != root.standardizedFileURL, files.fileExists(atPath: legacy.path) {
            try files.moveItem(at: legacy, to: staging)
        }
        if files.fileExists(atPath: staging.path) {
            try migrate(staging: staging, legacy: legacy, renderingCaches: renderingCaches)
        }

        let marker = root.appendingPathComponent(".ascii-layout")
        if !files.fileExists(atPath: marker.path) {
            try normalizeNamedDirectories()
            try normalizeExistingDownloads()
            for prefix in try files.contentsOfDirectory(at: bottlesDirectory, includingPropertiesForKeys: nil)
                where isBottleReady(prefix) {
                try organizeWineProfile(in: prefix)
            }
            if files.fileExists(atPath: libraryURL.path) { try save(load()) }
            try Data().write(to: marker, options: .atomic)
        }
    }
}

private extension LibraryStore {
    func normalizeNamedDirectories() throws {
        let files = FileManager.default
        for parent in [bottlesDirectory, cacheDirectory.appendingPathComponent("WindowsTemp"),
                       cacheDirectory.appendingPathComponent("Rendering")] where files.fileExists(atPath: parent.path) {
            for item in try files.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
                let previous = item.lastPathComponent
                let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true,
                      !previous.utf8.allSatisfy({ $0 < 128 }),
                      let id = WorkspacePaths.identifier(in: previous) else { continue }
                let title = String(previous.dropLast(36)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                let renamed = parent.appendingPathComponent(WorkspacePaths.namedFolder(title, id: id), isDirectory: true)
                if parent == bottlesDirectory {
                    try files.moveItem(at: item, to: renamed)
                } else {
                    try mergeFolder(item, into: renamed)
                }
            }
        }
    }

    func normalizeExistingDownloads() throws {
        let files = FileManager.default
        let journal = configurationDirectory.appendingPathComponent(".download-renames.json")
        let renames: [String: String]
        if files.fileExists(atPath: journal.path) {
            renames = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: journal))
        } else {
            let items = try files.contentsOfDirectory(at: downloadsDirectory, includingPropertiesForKeys: [.isDirectoryKey])
            var taken = Set(items.map { $0.lastPathComponent.lowercased() })
            var plan: [String: String] = [:]
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let old = item.lastPathComponent
                guard !old.utf8.allSatisfy({ $0 < 128 }) else { continue }
                let directory = try item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                let base = directory ? old : item.deletingPathExtension().lastPathComponent
                let name = Self.safeDownloadName(base, isDirectory: directory)
                let ext = !directory && !item.pathExtension.isEmpty
                    ? "." + WorkspacePaths.asciiName(item.pathExtension, fallback: "bin") : ""
                var candidate = name + ext
                var suffix = 2
                while !taken.insert(candidate.lowercased()).inserted {
                    candidate = "\(name) \(suffix)\(ext)"
                    suffix += 1
                }
                plan[old] = candidate
            }
            guard !plan.isEmpty else { return }
            try JSONEncoder().encode(plan).write(to: journal, options: .atomic)
            renames = plan
        }

        for (old, new) in renames {
            guard [old, new].allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let source = downloadsDirectory.appendingPathComponent(old)
            if files.fileExists(atPath: source.path) || (try? files.destinationOfSymbolicLink(atPath: source.path)) != nil {
                try files.moveItem(at: source, to: downloadsDirectory.appendingPathComponent(new))
            }
        }
        if files.fileExists(atPath: libraryURL.path) {
            let entries = try load().map { entry in entry.mappingPaths { path in
                let relative = portablePath(path)
                let parts = relative.split(separator: "/")
                guard !relative.hasPrefix("/"), parts.count >= 2, parts[0] == downloadsDirectory.lastPathComponent,
                      let new = renames[String(parts[1])] else { return path }
                return downloadsDirectory.appendingPathComponent(([new] + parts.dropFirst(2).map(String.init)).joined(separator: "/")).path
            } }
            try save(entries)
        }
        try files.removeItem(at: journal)
    }

    func moveLocalizedDirectories() throws {
        let files = FileManager.default
        func move(_ mappings: [String: String], in parent: URL) throws {
            for (oldName, newName) in mappings.sorted(by: { $0.key < $1.key }) {
                let old = parent.appendingPathComponent(oldName, isDirectory: true)
                let new = parent.appendingPathComponent(newName, isDirectory: true)
                guard files.fileExists(atPath: old.path) else { continue }
                if files.fileExists(atPath: new.path) {
                    if try files.contentsOfDirectory(atPath: old.path).isEmpty {
                        try files.removeItem(at: old)
                        continue
                    }
                    guard try files.contentsOfDirectory(atPath: new.path).isEmpty else {
                        throw WinLiftError.runtimeUnavailable(AppLanguage.text(
                            "旧目录 \(oldName) 和新目录 \(newName) 同时有数据。请先把其中一个移到一旁再打开 WinLift。",
                            "Both \(oldName) and \(newName) contain data. Move one aside before opening WinLift."
                        ))
                    }
                    try files.removeItem(at: new)
                }
                try files.moveItem(at: old, to: new)
            }
        }
        try move(Self.legacyDirectoryNames, in: root)
        try move(["基准测试": "Benchmarks", "引擎规则": "EngineRules", "性能": "Performance",
                  "旧版数据": "LegacyData", "旧版其他文件": "LegacyFiles"], in: configurationDirectory)
        try move(["渲染缓存": "Rendering", "Windows临时文件": "WindowsTemp",
                  "运行时记录": "RunRecords"], in: cacheDirectory)
    }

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
            ("Benchmarks", configurationDirectory.appendingPathComponent("Benchmarks")),
            ("EngineRules", configurationDirectory.appendingPathComponent("EngineRules")),
            ("Performance", configurationDirectory.appendingPathComponent("Performance")),
            ("Logs", logsDirectory)
        ]
        for (name, destination) in folders { try mergeFolder(staging.appendingPathComponent(name), into: destination) }
        try mergeFolder(configurationDirectory.appendingPathComponent("Performance/Live"),
                        into: cacheDirectory.appendingPathComponent("RunRecords"))

        let rendering = cacheDirectory.appendingPathComponent("Rendering", isDirectory: true)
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
            let preserved = configurationDirectory.appendingPathComponent("LegacyFiles", isDirectory: true)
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
                let alternate = destination.appendingPathComponent("Legacy-\(UUID().uuidString)-\(child.lastPathComponent)")
                try files.moveItem(at: child, to: alternate)
            } else {
                try files.moveItem(at: child, to: target)
            }
        }
        try files.removeItem(at: source)
    }
}
