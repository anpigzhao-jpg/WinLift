import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum RuntimeKind: String, Codable, Sendable {
    case wine, crossOver
}

public struct WineRuntime: Identifiable, Equatable, Sendable {
    public var id: String { executableURL.path }
    public let name: String
    public let executableURL: URL
    public let kind: RuntimeKind

    public init(name: String, executableURL: URL, kind: RuntimeKind) {
        self.name = name
        self.executableURL = executableURL
        self.kind = kind
    }
}

public enum RuntimeDiscovery {
    public static func isBundledWine(_ runtime: WineRuntime) -> Bool {
        runtime.kind == .wine && runtime.executableURL.standardizedFileURL.path == bundledWineURL?.path
    }

    public static func adaptiveLayer(for runtime: WineRuntime) -> URL? {
        guard isBundledWine(runtime),
              let resources = Bundle.main.resourceURL else { return nil }
        let directory = resources.appendingPathComponent("AdaptiveVulkanLayer", isDirectory: true)
        let files = FileManager.default
        guard files.fileExists(atPath: directory.appendingPathComponent("WinLiftFramePacing.json").path),
              files.fileExists(atPath: directory.appendingPathComponent("libWinLiftFramePacing.dylib").path) else { return nil }
        return directory
    }

    public static var bundledWineURL: URL? {
        #if os(macOS) && arch(arm64)
        if #available(macOS 26.4, *),
           let url = Bundle.main.resourceURL?.appendingPathComponent("wine/bin/wine"),
           FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        #endif
        return nil
    }

    /// Only probes known locations. No subprocess or network request is used on
    /// application launch. An explicit path comes first and remains user-owned.
    public static func discover(customPath: String? = nil) -> [WineRuntime] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates: [(String, String)] = [
            (customPath ?? "", AppLanguage.text("自定义引擎", "Custom Engine")),
            (bundledWineURL?.path ?? "", AppLanguage.text("内置 Wine（Mach9）", "Bundled Wine (Mach9)")),
            ("/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine", "CrossOver"),
            ("\(home)/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine", "CrossOver"),
            ("/opt/homebrew/bin/wine", "Wine · Homebrew"),
            ("/usr/local/bin/wine", "Wine · Homebrew"),
            ("/Applications/Wine Stable.app/Contents/Resources/wine/bin/wine", "Wine Stable"),
            ("/Applications/Wine Staging.app/Contents/Resources/wine/bin/wine", "Wine Staging"),
            ("/Applications/Wine Devel.app/Contents/Resources/wine/bin/wine", "Wine Devel"),
            ("\(home)/Applications/Wine Stable.app/Contents/Resources/wine/bin/wine", "Wine Stable")
        ]
        var resolved = Set<String>()
        return candidates.compactMap { path, name in
            guard !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
            guard FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
            let identity = url.resolvingSymlinksInPath().path
            guard resolved.insert(identity).inserted else { return nil }
            let kind: RuntimeKind = identity.contains("/CrossOver.app/") || identity.contains("/CrossOver/")
                ? .crossOver : .wine
            return WineRuntime(name: kind == .crossOver ? "CrossOver" : name, executableURL: url, kind: kind)
        }
    }

    public static func crossOverBottles() -> [String] {
        // CrossOver supports a relocated BottleDir preference. Respect it on macOS.
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CrossOver/Bottles")
        let configured = UserDefaults(suiteName: "com.codeweavers.CrossOver")?.string(forKey: "BottleDir")
        let env = ProcessInfo.processInfo.environment["CX_BOTTLE_PATH"]
        let paths = env?.split(separator: ":").map(String.init) ?? [configured ?? defaultRoot.path]
        let roots = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let names = roots.flatMap { root in
            (try? FileManager.default.contentsOfDirectory(at: root,
                    includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("cxbottle.conf").path) }
            .map(\.lastPathComponent)
        return Array(Set(names)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

public enum RuntimeProbe {
    /// Explicit asynchronous health check with a deadline. Merely detecting an
    /// executable does not mean macOS Gatekeeper/Rosetta will allow it to run.
    public static func check(_ runtime: WineRuntime, timeout: TimeInterval = 8) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = runtime.executableURL
                process.arguments = ["--version"]
                let state = ProbeState()
                do {
                    let pump = try OutputPump { state.append(Data($0.utf8)) }
                    process.standardOutput = pump.pipe.fileHandleForWriting
                    process.standardError = pump.pipe.fileHandleForWriting
                    defer { pump.cancel() }
                    try process.run()
                    try? pump.pipe.fileHandleForWriting.close()
                    let watchdog = DispatchWorkItem {
                        if process.isRunning {
                            state.timedOut = true
                            process.terminate()
                            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                            }
                        }
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + max(0.1, timeout), execute: watchdog)
                    process.waitUntilExit()
                    watchdog.cancel()
                    pump.drainPending()
                    if state.timedOut {
                        throw WinLiftError.runtimeUnavailable(AppLanguage.text("检查超时，请检查引擎和 Rosetta 安装。", "The engine check timed out. Check your engine and Rosetta installation."))
                    }
                    guard process.terminationStatus == 0 else {
                        throw WinLiftError.runtimeUnavailable(state.output.isEmpty ? AppLanguage.text("引擎检查失败。", "The engine check failed.") : state.output)
                    }
                    continuation.resume(returning: state.output.trimmingCharacters(in: .whitespacesAndNewlines))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

private final class ProbeState: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var timeout = false
    var timedOut: Bool {
        get { lock.lock(); defer { lock.unlock() }; return timeout }
        set { lock.lock(); defer { lock.unlock() }; timeout = newValue }
    }
    var output: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        if data.count < 16_384 { data.append(chunk.prefix(16_384 - data.count)) }
    }
}
