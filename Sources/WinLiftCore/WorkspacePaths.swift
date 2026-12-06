import Foundation
#if canImport(Metal)
import Metal
#endif

public enum WorkspacePaths {
    public static let marker = ".winlift-workspace"

    public static let root: URL = {
        let folder = Bundle.main.bundleURL.resolvingSymlinksInPath().deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent(marker).path) { return folder }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/WinLift", isDirectory: true)
    }()

    static var legacyData: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        return support.appendingPathComponent("WinLift", isDirectory: true)
    }

    public static let project: URL? = {
        let files = FileManager.default
        var directory = Bundle.main.bundleURL.resolvingSymlinksInPath().deletingLastPathComponent()
        while directory.pathComponents.count > 1 {
            if files.fileExists(atPath: directory.appendingPathComponent("Package.swift").path),
               files.fileExists(atPath: directory.appendingPathComponent("scripts/build-macos.sh").path) {
                return directory
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }()

    public static var caches: URL { LibraryStore().cacheDirectory }

    public static func renderingCache(for entry: AppEntry, runtime: WineRuntime, root: URL = WorkspacePaths.root) -> URL {
        LibraryStore(root: root).cacheDirectory.appendingPathComponent("Rendering", isDirectory: true)
            .appendingPathComponent(namedFolder(entry.name, id: entry.id), isDirectory: true)
            .appendingPathComponent(engineKey(for: runtime), isDirectory: true)
    }

    static func namedFolder(_ name: String, id: UUID) -> String {
        let safeName = String(asciiName(name, fallback: "").prefix(42))
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return safeName.isEmpty ? id.uuidString : "\(safeName)-\(id.uuidString)"
    }

    static func asciiName(_ name: String, fallback: String) -> String {
        let latin = name.applyingTransform(.toLatin, reverse: false) ?? name
        let plain = latin.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        let cleaned = plain.replacingOccurrences(of: #"[^A-Za-z0-9._ ()-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". -"))
        guard !cleaned.isEmpty,
              cleaned.range(of: #"^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|$)"#, options: [.regularExpression, .caseInsensitive]) == nil
        else { return fallback }
        return cleaned
    }

    static func identifier(in name: String) -> UUID? { UUID(uuidString: String(name.suffix(36))) }

    public static func engineKey(for runtime: WineRuntime) -> String {
        let values = try? runtime.executableURL.resolvingSymlinksInPath()
            .resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let metadata = Bundle.main.infoDictionary?["WinLiftEngineRevision"] as? String
        let runtimeVersion = metadata ?? "\(values?.fileSize ?? 0)-\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        let input = "\(runtimeVersion)|\(hostFingerprint)"
        var value: UInt64 = 14695981039346656037
        for byte in input.utf8 { value = (value ^ UInt64(byte)) &* 1099511628211 }
        return String(value, radix: 16)
    }

    private static let hostFingerprint: String = {
        #if canImport(Metal)
        let gpu = MTLCreateSystemDefaultDevice()?.name ?? "unknown"
        #else
        let gpu = "unknown"
        #endif
        return "\(ProcessInfo.processInfo.operatingSystemVersionString)|\(gpu)"
    }()
}
