import Foundation
#if canImport(Metal)
import Metal
#endif

public enum WorkspacePaths {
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

    public static var caches: URL {
        let files = FileManager.default
        if let project, files.isWritableFile(atPath: project.path) {
            return project.appendingPathComponent("Cache", isDirectory: true)
        }
        let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? files.homeDirectoryForCurrentUser.appendingPathComponent(".cache", isDirectory: true)
        return caches.appendingPathComponent("WinLift", isDirectory: true)
    }

    public static func renderingCache(for entry: AppEntry, runtime: WineRuntime) -> URL {
        let name = String(entry.name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" && $0 != "\\"
        }.prefix(26)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return caches.appendingPathComponent("Rendering", isDirectory: true)
            .appendingPathComponent("\(name)-\(entry.id.uuidString)", isDirectory: true)
            .appendingPathComponent(engineKey(for: runtime), isDirectory: true)
    }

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
