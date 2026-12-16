import Foundation
#if canImport(Darwin)
import Darwin
#endif

struct WineFontPack {
    let directory: URL
    private static let installationLock = NSLock()

    static var bundled: Self? {
        guard let directory = Bundle.main.resourceURL?.appendingPathComponent("WindowsFonts"),
              FileManager.default.fileExists(atPath: directory.path) else { return nil }
        return Self(directory: directory)
    }

    func install(in prefix: URL, run: ([String]) throws -> Int32) throws -> Bool {
        let version = try String(contentsOf: directory.appendingPathComponent("revision"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = prefix.appendingPathComponent(".winlift-fonts")
        if (try? String(contentsOf: marker, encoding: .utf8)) == version { return false }
        Self.installationLock.lock()
        defer { Self.installationLock.unlock() }
        if (try? String(contentsOf: marker, encoding: .utf8)) == version { return false }

        try copyFonts(in: prefix)
        let files = FileManager.default
        let rules = try String(contentsOf: directory.appendingPathComponent("compatibility.inf"), encoding: .utf8)
        let windows = prefix.appendingPathComponent("drive_c/windows", isDirectory: true)
        let temporary = windows.appendingPathComponent("Temp", isDirectory: true)
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)

        let installer = temporary.appendingPathComponent("winlift-fonts-\(UUID().uuidString).inf")
        defer { try? files.removeItem(at: installer) }
        try rules.write(to: installer, atomically: true, encoding: .utf16)
        guard let windowsPath = WinePaths.windowsPath(installer, prefix: prefix) else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("无法定位 Wine 容器中的字体安装文件。", "Could not locate the font installer in the Wine bottle."))
        }
        let install = try run(["rundll32.exe", "setupapi.dll,InstallHinfSection", "DefaultInstall", "128", windowsPath])
        guard install == 0 else { throw WinLiftError.processFailed(AppLanguage.text("安装字体", "Font installation"), install) }
        let verified = try run(["reg.exe", "query", #"HKCU\Software\WinLift\Fonts"#, "/v", "Compatibility-\(version)"])
        guard verified == 0 else { throw WinLiftError.processFailed(AppLanguage.text("注册字体回退", "Font fallback registration"), verified) }

        try version.write(to: marker, atomically: true, encoding: .utf8)
        return true
    }

    func stageFonts(in prefix: URL) throws {
        Self.installationLock.lock()
        defer { Self.installationLock.unlock() }
        try copyFonts(in: prefix)
    }

    private func copyFonts(in prefix: URL) throws {
        let files = FileManager.default
        let fonts = prefix.appendingPathComponent("drive_c/windows/Fonts", isDirectory: true)
        try files.createDirectory(at: fonts, withIntermediateDirectories: true)
        for source in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where ["ttf", "otf", "ttc"].contains(source.pathExtension.lowercased()) {
            let destination = fonts.appendingPathComponent(source.lastPathComponent)
            guard !files.fileExists(atPath: destination.path) else { continue }
            let partial = fonts.appendingPathComponent(".Copy-\(UUID().uuidString)")
            defer { try? files.removeItem(at: partial) }
            #if canImport(Darwin)
            let cloned = clonefile(source.path, partial.path, 0) == 0
            #else
            let cloned = false
            #endif
            if !cloned { try files.copyItem(at: source, to: partial) }
            try files.moveItem(at: partial, to: destination)
        }
    }
}
