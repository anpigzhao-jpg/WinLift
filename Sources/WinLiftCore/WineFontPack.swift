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
        let sources = try fontFiles()
        let fonts = prefix.appendingPathComponent("drive_c/windows/Fonts", isDirectory: true)
        if (try? String(contentsOf: marker, encoding: .utf8)) == version &&
            sources.allSatisfy({ !fontState(at: fonts.appendingPathComponent($0.lastPathComponent)).needsCopy }) { return false }
        Self.installationLock.lock()
        defer { Self.installationLock.unlock() }
        let files = FileManager.default
        let revisionMatches = (try? String(contentsOf: marker, encoding: .utf8)) == version
        let repairedFiles = try copyFonts(sources, to: fonts) {
            if revisionMatches { try files.removeItem(at: marker) }
        }
        if revisionMatches && !repairedFiles { return false }

        let rules = try String(contentsOf: directory.appendingPathComponent("compatibility.inf"), encoding: .utf8)
        let windows = prefix.appendingPathComponent("drive_c/windows", isDirectory: true)
        let temporary = windows.appendingPathComponent("WinLiftFontSetup", isDirectory: true)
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
        _ = try copyFonts(fontFiles(), to: prefix.appendingPathComponent("drive_c/windows/Fonts", isDirectory: true))
    }

    private func fontFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { ["ttf", "otf", "ttc"].contains($0.pathExtension.lowercased()) }
    }

    private func fontState(at destination: URL) -> (needsCopy: Bool, replaceEmpty: Bool) {
        let existing = try? destination.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        let empty = existing?.isRegularFile == true && existing?.isSymbolicLink == false && existing?.fileSize == 0
        let missing = existing?.isSymbolicLink != true && !FileManager.default.fileExists(atPath: destination.path)
        return (empty || missing, empty)
    }

    private func copyFonts(_ sources: [URL], to fonts: URL, beforeRepair: () throws -> Void = {}) throws -> Bool {
        let files = FileManager.default
        try files.createDirectory(at: fonts, withIntermediateDirectories: true)
        var copied = false
        for source in sources {
            let destination = fonts.appendingPathComponent(source.lastPathComponent)
            let state = fontState(at: destination)
            guard state.needsCopy else { continue }
            if !copied { try beforeRepair() }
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
            copied = true
        }
        return copied
    }
}
