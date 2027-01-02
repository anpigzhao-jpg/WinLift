import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct WineFontPack {
    let directory: URL
    private static let installationLock = NSLock()
    private static let verified = VerificationCache()
    private static let pending = WineRegistryWrite()

    // Wine rewrites its registry by renaming files. Check both file identity and
    // nanosecond timestamps. Never reuse a result across a write or a replaced
    // prefix, and only cache successful checks of stable files.
    private struct Stamp: Equatable {
        let device, inode, size, change, changeNS, modified, modifiedNS: UInt64

        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(info.st_ino)
            size = UInt64(clamping: info.st_size)
            #if canImport(Darwin)
            let times = (info.st_ctimespec, info.st_mtimespec)
            #else
            let times = (info.st_ctim, info.st_mtim)
            #endif
            change = UInt64(truncatingIfNeeded: times.0.tv_sec)
            changeNS = UInt64(times.0.tv_nsec)
            modified = UInt64(truncatingIfNeeded: times.1.tv_sec)
            modifiedNS = UInt64(times.1.tv_nsec)
        }
    }

    private struct Check: Equatable {
        let user, system: Stamp
        let revision, rules: String
        let files: [String]
        init?(prefix: URL, revision: String, rules: String, sources: [URL]) {
            guard let user = Stamp(prefix.appendingPathComponent("user.reg")),
                  let system = Stamp(prefix.appendingPathComponent("system.reg")) else { return nil }
            self.user = user
            self.system = system
            self.revision = revision
            self.rules = rules
            self.files = sources.map(\.lastPathComponent).sorted()
        }
    }

    private final class VerificationCache: @unchecked Sendable {
        private let lock = NSLock()
        private var checks: [String: Check] = [:]

        func contains(_ check: Check, at path: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return checks[path] == check
        }

        func store(_ check: Check, at path: String) {
            lock.lock()
            defer { lock.unlock() }
            if checks.count >= 32 { checks.removeAll(keepingCapacity: true) }
            checks[path] = check
        }
    }

    static var bundled: Self? {
        guard let directory = Bundle.main.resourceURL?.appendingPathComponent("WindowsFonts"),
              FileManager.default.fileExists(atPath: directory.path) else { return nil }
        return Self(directory: directory)
    }

    func install(in prefix: URL, run: ([String]) throws -> Int32) throws -> Bool {
        let version = try String(contentsOf: directory.appendingPathComponent("revision"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = prefix.appendingPathComponent(".winlift-fonts")
        let sources = try fontFiles()
        let fonts = prefix.appendingPathComponent("drive_c/windows/Fonts", isDirectory: true)
        let rules = try String(contentsOf: directory.appendingPathComponent("compatibility.inf"), encoding: .utf8)
        func isUpToDate() -> Bool {
            guard (try? String(contentsOf: marker, encoding: .utf8)) == version,
                  sources.allSatisfy({ !fontState(at: fonts.appendingPathComponent($0.lastPathComponent)).needsCopy })
            else { return false }
            if Self.pending.awaitingFlush(marker) { return true }
            let snapshot = Check(prefix: prefix, revision: version, rules: rules, sources: sources)
            if let snapshot, Self.verified.contains(snapshot, at: prefix.path) { return true }
            let registration = WineFontRegistration(rules: rules, fontFiles: sources)
            guard registration.isIntact(in: prefix, revision: version) else { return false }
            if let snapshot, snapshot == Check(prefix: prefix, revision: version, rules: rules, sources: sources) {
                Self.verified.store(snapshot, at: prefix.path)
            }
            return true
        }
        if isUpToDate() { return false }
        Self.installationLock.lock()
        defer { Self.installationLock.unlock() }
        if isUpToDate() { return false }
        let files = FileManager.default
        if files.fileExists(atPath: marker.path) { try files.removeItem(at: marker) }
        try copyFonts(sources, to: fonts)

        let windows = prefix.appendingPathComponent("drive_c/windows", isDirectory: true)
        let temporary = windows.appendingPathComponent("WinLiftFontSetup", isDirectory: true)
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)

        let installer = temporary.appendingPathComponent("winlift-fonts-\(UUID().uuidString).inf")
        defer { try? files.removeItem(at: installer) }
        let registration = WineFontRegistration(rules: rules, fontFiles: sources)
        try (rules + registration.fontFileRules).write(to: installer, atomically: true, encoding: .utf16)
        guard let windowsPath = WinePaths.windowsPath(installer, prefix: prefix) else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("无法定位 Wine 容器中的字体安装文件。", "Could not locate the font installer in the Wine bottle."))
        }
        let install = try run(["rundll32.exe", "setupapi.dll,InstallHinfSection", "DefaultInstall", "128", windowsPath])
        guard install == 0 else { throw WinLiftError.processFailed(AppLanguage.text("安装字体", "Font installation"), install) }
        let verified = try run(["reg.exe", "query", #"HKCU\Software\WinLift\Fonts"#, "/v", "Compatibility-\(version)"])
        guard verified == 0 else { throw WinLiftError.processFailed(AppLanguage.text("注册字体回退", "Font fallback registration"), verified) }

        try version.write(to: marker, atomically: true, encoding: .utf8)
        Self.pending.remember(marker)
        return true
    }

    func stageFonts(in prefix: URL) throws {
        Self.installationLock.lock()
        defer { Self.installationLock.unlock() }
        try copyFonts(fontFiles(), to: prefix.appendingPathComponent("drive_c/windows/Fonts", isDirectory: true))
    }

    private func fontFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory.resolvingSymlinksInPath(), includingPropertiesForKeys: nil)
            .filter { ["ttf", "otf", "ttc"].contains($0.pathExtension.lowercased()) }
    }

    private func fontState(at destination: URL) -> (needsCopy: Bool, replaceEmpty: Bool) {
        var info = stat()
        guard lstat(destination.path, &info) == 0 else { return (errno == ENOENT, false) }
        let empty = info.st_mode & S_IFMT == S_IFREG && info.st_size == 0
        return (empty, empty)
    }

    private func copyFonts(_ sources: [URL], to fonts: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: fonts, withIntermediateDirectories: true)
        for source in sources {
            let destination = fonts.appendingPathComponent(source.lastPathComponent)
            let state = fontState(at: destination)
            guard state.needsCopy else { continue }
            let partial = fonts.appendingPathComponent(".Copy-\(UUID().uuidString)")
            defer { try? files.removeItem(at: partial) }
            #if canImport(Darwin)
            let cloned = clonefile(source.path, partial.path, 0) == 0
            #else
            let cloned = false
            #endif
            if !cloned { try files.copyItem(at: source, to: partial) }
            if state.replaceEmpty {
                _ = try files.replaceItemAt(destination, withItemAt: partial)
            } else {
                try files.moveItem(at: partial, to: destination)
            }
        }
    }
}
