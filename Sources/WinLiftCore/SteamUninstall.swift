import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public extension SteamLibrary {
    static func recycleUninstalledData(for entry: AppEntry, store: LibraryStore) throws -> Bool {
        #if os(macOS)
        try recycleUninstalledData(for: entry, store: store) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        #else
        false
        #endif
    }
}

extension SteamLibrary {
    static func recycleUninstalledData(for entry: AppEntry, store: LibraryStore, recycle: (URL) throws -> Void) throws -> Bool {
        guard let appID = entry.steamGame?.appID,
              let library = uninstalledLibrary(for: entry, store: store) else { return false }
        let root = store.root.resolvingSymlinksInPath().standardizedFileURL
        let workspace = LibraryStore(root: root)
        let id = entry.id.uuidString
        let steam = URL(fileURLWithPath: entry.executablePath).resolvingSymlinksInPath().deletingLastPathComponent()
        let app = String(appID)

        let logs = try ownedChildren(of: workspace.diagnosticRunsDirectory, under: root)
            .filter { WorkspacePaths.identifier(in: $0.lastPathComponent) == entry.id }
        let renders = try ownedChildren(of: workspace.cacheDirectory.appendingPathComponent("Rendering"), under: root)
            .filter { WorkspacePaths.identifier(in: $0.lastPathComponent) == entry.id }
        let users = try ownedChildren(of: steam.appendingPathComponent("userdata"), under: root)
            .filter { UInt32($0.lastPathComponent) != nil }
        let targets = logs + renders + users.map { $0.appendingPathComponent(app) } + [
            workspace.frameCaptureURL(for: entry.id), workspace.liveFrameURL(for: entry.id), workspace.liveControlURL(for: entry.id),
            workspace.configurationDirectory.appendingPathComponent("Performance/\(id).json"),
            workspace.configurationDirectory.appendingPathComponent("Benchmarks/\(id).json"),
            workspace.benchmarkDirectory.appendingPathComponent("\(id).json"),
            workspace.logsDirectory.appendingPathComponent("\(id).log"),
            steam.appendingPathComponent("appcache/librarycache/\(app)"),
            library.appendingPathComponent("shadercache/\(app)")
        ]

        // A launcher or the performance monitor may still be writing to this game's archive.
        var leases: [Int32] = []
        defer { for descriptor in leases { _ = close(descriptor) } }
        for group in logs {
            for run in try ownedChildren(of: group, under: root) {
                let lock = run.appendingPathComponent(".lock")
                guard let values = try ownedResources(at: lock, under: root), values.isRegularFile == true else { continue }
                let descriptor = open(lock.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard descriptor >= 0 else { return false }
                leases.append(descriptor)
                guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return false }
            }
        }

        guard uninstalledLibrary(for: entry, store: store) != nil else { return false }
        for target in targets {
            guard let values = try ownedResources(at: target, under: root),
                  values.isDirectory == true || values.isRegularFile == true else { continue }
            do { try recycle(target) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                // Steam or diagnostic retention may already have removed this item.
                continue
            }
        }
        return true
    }

    private static func ownedChildren(of directory: URL, under root: URL) throws -> [URL] {
        guard let values = try ownedResources(at: directory, under: root), values.isDirectory == true else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    }

    private static func ownedResources(at url: URL, under root: URL) throws -> URLResourceValues? {
        let path = url.standardizedFileURL.pathComponents
        guard path.count > root.pathComponents.count, path.starts(with: root.pathComponents),
              url.resolvingSymlinksInPath().standardizedFileURL.pathComponents == path else { return nil }
        do {
            let resources = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            return resources.isSymbolicLink == true ? nil : resources
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }
}
