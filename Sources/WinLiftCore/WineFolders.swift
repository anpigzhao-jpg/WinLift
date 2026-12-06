import Foundation

extension LibraryStore {
    private static let wineProfileLock = NSLock()

    func prepareNewWineProfile(in prefix: URL) throws {
        let profile = prefix.appendingPathComponent("drive_c/users").appendingPathComponent(NSUserName())
        for name in ["Desktop", "Documents", "Pictures", "Music", "Videos"] {
            try FileManager.default.createDirectory(at: profile.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try linkDownloads(in: profile)
    }

    func organizeWineProfile(in prefix: URL) throws {
        Self.wineProfileLock.lock()
        defer { Self.wineProfileLock.unlock() }

        let files = FileManager.default
        let users = prefix.appendingPathComponent("drive_c/users", isDirectory: true)
        guard files.fileExists(atPath: users.path) else { return }
        for profile in try files.contentsOfDirectory(at: users, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            let values = try profile.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true,
                  profile.lastPathComponent != "Public" else { continue }
            try linkDownloads(in: profile)
            let temp = profile.appendingPathComponent("AppData/Local/Temp")
            let suffix = "\(prefix.lastPathComponent)/\(profile.lastPathComponent)"
            let cache = cacheDirectory.appendingPathComponent("WindowsTemp/\(suffix)")
            let link = relativeLink(from: temp.deletingLastPathComponent(), to: cache)
            if let existing = try? files.destinationOfSymbolicLink(atPath: temp.path) {
                if existing == link {
                    try files.createDirectory(at: cache, withIntermediateDirectories: true)
                    continue
                }
                let parts = existing.split(separator: "/")
                guard parts.count >= 2,
                      let id = WorkspacePaths.identifier(in: prefix.lastPathComponent),
                      WorkspacePaths.identifier(in: String(parts[parts.count - 2])) == id else { continue }
                let previousSuffix = parts.suffix(2).joined(separator: "/")
                let priorTargets = ["缓存/Windows临时文件", "Cache/WindowsTemp"].map {
                    root.appendingPathComponent("\($0)/\(previousSuffix)")
                }
                guard priorTargets.contains(where: { existing == relativeLink(from: temp.deletingLastPathComponent(), to: $0) }) else { continue }
                try files.removeItem(at: temp)
            }
            try files.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            if files.fileExists(atPath: temp.path) {
                guard !files.fileExists(atPath: cache.path) else { continue }
                try files.moveItem(at: temp, to: cache)
            }
            try files.createDirectory(at: cache, withIntermediateDirectories: true)
            try files.createDirectory(at: temp.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.createSymbolicLink(atPath: temp.path, withDestinationPath: link)
        }
    }

    private func linkDownloads(in profile: URL) throws {
        let files = FileManager.default
        let downloads = profile.appendingPathComponent("Downloads")
        if let destination = try? files.destinationOfSymbolicLink(atPath: downloads.path) {
            let hostDownloads = files.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
            let legacyLink = relativeLink(from: profile, to: root.appendingPathComponent("下载"))
            guard destination == hostDownloads || destination == legacyLink else { return }
            try files.removeItem(at: downloads)
        } else if files.fileExists(atPath: downloads.path) { return }
        try files.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: downloads.path, withDestinationPath: relativeLink(from: profile, to: downloadsDirectory))
    }

    private func relativeLink(from directory: URL, to target: URL) -> String {
        // Both paths are built from the workspace root. Keep their spelling even
        // when one exists and Foundation would normalize it through a host symlink.
        let from = directory.path.split(separator: "/")
        let to = target.path.split(separator: "/")
        let common = zip(from, to).prefix(while: { $0.0 == $0.1 }).count
        return String(repeating: "../", count: from.count - common) + to.dropFirst(common).joined(separator: "/")
    }
}
