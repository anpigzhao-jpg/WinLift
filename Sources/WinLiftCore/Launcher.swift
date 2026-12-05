import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum LaunchEvent: Equatable, Sendable {
    case preparing
    case running
    case output(String)
    case finished(Int32)
    case stopped
    case failed(String)
}

/// This is intentionally a process supervisor, not an emulator. Wine owns
/// compatibility and graphics translation; CrossOver owns its bottle settings.
public final class WineLauncher: @unchecked Sendable {
    private let store: LibraryStore
    private let lock = NSLock()
    private var jobs: [UUID: LaunchJob] = [:]

    public init(root: URL = LibraryStore.defaultRoot) { store = LibraryStore(root: root) }

    public func isRunning(entryID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return jobs[entryID] != nil
    }

    public func launch(entry: AppEntry, runtime: WineRuntime, crossOverBottle: String? = nil,
                       onPerformance: (@Sendable (PerformanceSnapshot) -> Void)? = nil,
                       onProcessStarted: (@Sendable (Int32) -> Void)? = nil,
                       onEvent: @escaping @Sendable (LaunchEvent) -> Void) throws {
        lock.lock()
        guard jobs[entry.id] == nil else { lock.unlock(); throw WinLiftError.alreadyRunning }
        let job = LaunchJob()
        jobs[entry.id] = job
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            func releaseJob() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard jobs[entry.id] === job else { return false }
                jobs.removeValue(forKey: entry.id)
                return true
            }
            func complete(_ event: LaunchEvent) {
                if releaseJob() { onEvent(event) }
            }
            do {
                try job.checkCancellation()
                let plan = try LaunchPlan.make(entry: entry, runtime: runtime,
                                               bottle: crossOverBottle, store: store)
                if entry.steamGame != nil,
                   (try? MetalBenchmark.gamePID(entry: entry, store: store, launchedPID: nil)) != nil {
                    throw WinLiftError.alreadyRunning
                }
                let log = try LaunchLog(url: store.logURL(for: entry.id))
                let emit: @Sendable (String) -> Void = { chunk in
                    log.write(chunk)
                    onEvent(.output(chunk))
                }
                if let preparation = plan.preparation {
                    onEvent(.preparing)
                    emit(AppLanguage.text("正在初始化独立 Wine 容器…\n", "Initializing a separate Wine bottle…\n"))
                    try FileManager.default.createDirectory(at: plan.prefix!, withIntermediateDirectories: true)
                    try store.prepareNewWineProfile(in: plan.prefix!)
                    let code = try run(executable: preparation.executable, arguments: preparation.arguments,
                                       plan: plan, job: job, output: emit)
                    guard code == 0 else { throw WinLiftError.processFailed(AppLanguage.text("容器初始化", "Wine bottle initialization"), code) }
                    try Data().write(to: plan.prefix!.appendingPathComponent(".winlift-ready"), options: .atomic)
                }
                try job.checkCancellation()
                if let prefix = plan.prefix { try store.organizeWineProfile(in: prefix) }
                if let prefix = plan.prefix, let fontPack = WineFontPack.bundled {
                    do {
                        let installed = try fontPack.install(in: prefix) { arguments in
                            if arguments.first == "rundll32.exe" { emit(AppLanguage.text("正在为此容器安装中英文字体…\n", "Installing Chinese and English fonts in this bottle…\n")) }
                            return try run(executable: runtime.executableURL, arguments: arguments,
                                           plan: plan, job: job, output: emit)
                        }
                        if installed { emit(AppLanguage.text("已安装中英文字体和回退规则。\n", "Installed Chinese and English fonts and fallback rules.\n")) }
                    } catch WinLiftError.cancelled {
                        throw WinLiftError.cancelled
                    } catch {
                        emit(AppLanguage.text("字体安装将在下次启动时重试：\(error.localizedDescription)\n", "Font setup will retry on the next launch (\(error.localizedDescription)).\n"))
                    }
                }
                var adaptive: AdaptiveSession?
                let isSteam = URL(fileURLWithPath: entry.executablePath).lastPathComponent.lowercased() == "steam.exe"
                if !isSteam, entry.steamGame == nil,
                   (entry.adaptivePerformance == true || entry.gameSettings?.vulkanTiming == true), let onPerformance,
                   let layer = RuntimeDiscovery.adaptiveLayer(for: runtime) {
                    do {
                        adaptive = try AdaptiveSession(entry: entry, runtime: runtime, layer: layer,
                                                       root: store.root,
                                                       monitoringOnly: entry.adaptivePerformance != true, report: onPerformance)
                    } catch {
                        emit(AppLanguage.text("无法初始化自动调度：\(error.localizedDescription)\n", "Could not initialize adaptive pacing (\(error.localizedDescription)).\n"))
                    }
                }
                let session = adaptive
                defer { session?.finish() }
                var environment = plan.environment
                if RuntimeDiscovery.isBundledWine(runtime), let prefix = plan.prefix {
                    environment = try gameEnvironment(environment, entry: entry, runtime: runtime, prefix: prefix)
                    emit(AppLanguage.text("性能配置 · \(PerformanceConfiguration(entry: entry).settings.backend.title)\n", "Performance settings · \(PerformanceConfiguration(entry: entry).settings.backend.title)\n"))
                }
                emit(AppLanguage.text("启动 \(entry.name)\n", "Launching \(entry.name)\n"))
                let code = try run(executable: runtime.executableURL, arguments: plan.arguments,
                                   plan: plan, job: job, environment: session?.launchEnvironment(environment) ?? environment,
                                   output: { chunk in session?.consume(chunk); emit(chunk) },
                                   started: { pid in
                    session?.attach(to: pid)
                    onProcessStarted?(pid)
                    // The client can outlive every game it starts. Its stdout
                    // is still drained, but it cannot occupy the game's slot.
                    if entry.steamGame != nil { _ = releaseJob() }
                    onEvent(.running)
                })
                emit(AppLanguage.text("启动进程已退出（\(code)）。\n", "Launch process exited (\(code)).\n"))
                complete(.finished(code))
            } catch {
                if (error as? WinLiftError) == .cancelled { complete(.stopped) }
                else { complete(.failed(error.localizedDescription)) }
            }
        }
    }

    public func refreshSteamRules(for entry: AppEntry, runtime: WineRuntime) throws {
        guard RuntimeDiscovery.isBundledWine(runtime), entry.steamGame != nil,
              let prefix = store.initializedBottle(containing: URL(fileURLWithPath: entry.executablePath)) else { return }
        _ = try GameRules.writeSteamRules(prefix: prefix, store: store, runtime: runtime)
    }

    public func showSteamWindow(entry: AppEntry, runtime: WineRuntime) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            let plan = try LaunchPlan.make(entry: entry, runtime: runtime, bottle: nil, store: store,
                                           showSteamWindow: true)
            var environment = plan.environment
            if RuntimeDiscovery.isBundledWine(runtime), let prefix = plan.prefix {
                environment = try gameEnvironment(environment, entry: entry, runtime: runtime, prefix: prefix)
            }

            // Steam forwards this request to its existing instance. If it
            // has just quit, the same command opens a fresh client.
            let request = Process()
            request.executableURL = runtime.executableURL
            request.arguments = plan.arguments
            request.currentDirectoryURL = plan.workingDirectory
            request.environment = environment
            request.standardOutput = FileHandle.nullDevice
            request.standardError = FileHandle.nullDevice
            try request.run()
        }.value
    }

    private func gameEnvironment(_ original: [String: String], entry: AppEntry, runtime: WineRuntime,
                                 prefix: URL) throws -> [String: String] {
        var environment = original
        let executable = URL(fileURLWithPath: entry.executablePath)
        var rules: [String] = []
        if executable.lastPathComponent.lowercased() == "steam.exe" {
            let file = try GameRules.writeSteamRules(prefix: prefix, store: store, runtime: runtime, replacing: entry)
            if environment["WINE_COMPATDB_FILE"] == nil {
                environment["WINE_COMPATDB_FILE"] = file.path
            } else {
                rules.append(try String(contentsOf: file, encoding: .utf8))
            }
        }
        if entry.steamGame == nil {
            let config = PerformanceConfiguration(entry: entry)
            rules += GameRules.ruleLines(entry: entry, runtime: runtime, prefix: prefix, store: store)
            // Native libraries loaded by this process can also read the host environment.
            if executable.lastPathComponent.lowercased() != "steam.exe" {
                for (key, value) in GameRules.cacheSettings(entry: entry, runtime: runtime, prefix: prefix,
                                                           store: store, fex: config.settings.fexDiskCache) where environment[key] == nil {
                    environment[key] = value
                }
            }
            if config.usesTwoFrames && executable.lastPathComponent.lowercased() != "steam.exe" {
                environment["VKD3D_SWAPCHAIN_LATENCY_FRAMES"] = "2"
            }
            if executable.lastPathComponent.lowercased() != "steam.exe" && (config.adaptive || config.settings.vulkanTiming) {
                environment["WINLIFT_FRAME_RAW_PATH"] = store.frameCaptureURL(for: entry.id).path
            }
        }
        if !rules.isEmpty {
            environment["WINE_COMPATDB"] = ([environment["WINE_COMPATDB"]].compactMap { $0 } + rules)
                .joined(separator: "\n")
        }
        return environment
    }

    public func stop(entryID: UUID) {
        lock.lock(); let job = jobs[entryID]; lock.unlock()
        job?.cancel()
    }

    public func stopAll() {
        lock.lock(); let current = Array(jobs.values); lock.unlock()
        current.forEach { $0.cancel() }
    }

    private func run(executable: URL, arguments: [String], plan: LaunchPlan, job: LaunchJob,
                     environment: [String: String]? = nil,
                     output: @escaping @Sendable (String) -> Void, started: ((Int32) -> Void)? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = plan.workingDirectory
        process.environment = environment ?? plan.environment
        let pump = try OutputPump(output: output)
        process.standardOutput = pump.pipe.fileHandleForWriting
        process.standardError = pump.pipe.fileHandleForWriting
        do { try job.start(process) }
        catch { pump.cancel(); throw error }
        // The child owns its duplicated writer now. Keeping the parent's writer
        // open would prevent EOF and retain the output pump indefinitely.
        try? pump.pipe.fileHandleForWriting.close()
        started?(process.processIdentifier)
        process.waitUntilExit()
        pump.drainPending()
        // A detached Windows child can keep stdout alive after the Wine wrapper
        // exits. The pump drains it to EOF independently; never block on it or
        // close its pipe early, which could send SIGPIPE to the running app.
        try job.checkCancellation()
        return process.terminationStatus
    }
}

/// A testable argument array is also the injection boundary: never construct a
/// shell string from a dropped file path or a CrossOver bottle name.
struct LaunchPlan {
    static let steamLibraryURL = "steam://open/library"

    struct Preparation { let executable: URL; let arguments: [String] }
    let arguments: [String]
    let workingDirectory: URL
    let environment: [String: String]
    let prefix: URL?
    let preparation: Preparation?

    static func make(entry: AppEntry, runtime: WineRuntime, bottle: String?, store: LibraryStore,
                     availableBottles: [String]? = nil, showSteamWindow: Bool = false) throws -> LaunchPlan {
        guard FileManager.default.isExecutableFile(atPath: runtime.executableURL.path) else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("找不到可执行的 Wine 程序，请检查设置。", "Check Run Settings for a valid Wine executable."))
        }
        let exe = URL(fileURLWithPath: entry.executablePath)
        let info = try PEInspector.inspect(exe)
        guard !info.isDLL else { throw WinLiftError.invalidExecutable(AppLanguage.text("DLL 不能直接启动。", "A DLL cannot be launched directly.")) }
        guard info.architecture != .arm64 else { throw WinLiftError.unsupportedARMExecutable }
        var environment = ProcessInfo.processInfo.environment
        // A caller's development-shell prefix must never redirect another app.
        environment.removeValue(forKey: "WINEPREFIX")
        environment.removeValue(forKey: "WINEARCH")
        environment.removeValue(forKey: "CX_BOTTLE")
        let bin = runtime.executableURL.deletingLastPathComponent().path
        environment["PATH"] = bin + ":" + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        let workingDirectory = exe.deletingLastPathComponent()
        if showSteamWindow && (!entry.isSteamClient || runtime.kind != .wine) {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("显示 Steam 窗口需要 WinLift 的 Wine 容器。", "Opening the Steam window requires a WinLift Wine bottle."))
        }
        if runtime.kind == .crossOver {
            guard entry.steamGame == nil else { throw WinLiftError.runtimeUnavailable(AppLanguage.text("此 Steam 游戏需要 WinLift 的内置 Wine。", "This Steam game requires WinLift's bundled Wine.")) }
            guard let bottle = bottle?.trimmingCharacters(in: .whitespacesAndNewlines), !bottle.isEmpty,
                  !bottle.contains("/"), !bottle.contains("\0"),
                  (availableBottles ?? RuntimeDiscovery.crossOverBottles()).contains(bottle)
            else { throw WinLiftError.bottleRequired }
            // CrossOver's --start accepts native paths, including EXEs outside the bottle.
            return LaunchPlan(arguments: ["--bottle", bottle, "--wait-children", "--workdir", workingDirectory.path,
                                          "--start", exe.path],
                              workingDirectory: workingDirectory, environment: environment,
                              prefix: nil, preparation: nil)
        }
        environment.removeValue(forKey: "CX_BOTTLE")
        environment.removeValue(forKey: "CX_BOTTLE_PATH")
        let installedPrefix = store.initializedBottle(containing: exe)
        if showSteamWindow && installedPrefix == nil {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("找不到 Steam 使用的 WinLift Wine 容器。", "The WinLift Wine bottle for Steam could not be found."))
        }
        if entry.steamGame != nil {
            guard installedPrefix != nil, info.architecture == entry.architecture,
                  exe.lastPathComponent.lowercased() == "steam.exe", entry.steamGame?.appID != 0 else {
                throw WinLiftError.runtimeUnavailable(AppLanguage.text("找不到该 Steam 游戏使用的 WinLift Steam 容器。", "The WinLift Steam bottle for this game could not be found."))
            }
        }
        let prefix = installedPrefix ?? store.bottleURL(for: entry.id, name: entry.name)
        environment["WINEPREFIX"] = prefix.path
        // Disable Wine diagnostic tracing, not application rendering or safety checks.
        environment["WINEDEBUG"] = "-all"
        let ready = store.isBottleReady(prefix)
        let wineboot = runtime.executableURL.deletingLastPathComponent().appendingPathComponent("wineboot")
        let preparation: Preparation? = ready ? nil : (
            FileManager.default.isExecutableFile(atPath: wineboot.path)
                ? Preparation(executable: wineboot, arguments: ["--init"])
                : Preparation(executable: runtime.executableURL, arguments: ["wineboot", "--init"]))
        let userArguments = entry.gameSettings?.arguments ?? []
        let arguments: [String]
        if let game = entry.steamGame {
            arguments = [exe.path, "-applaunch", String(game.appID)] + userArguments
        } else if showSteamWindow || (entry.isSteamClient && installedPrefix != nil && userArguments.isEmpty) {
            arguments = [exe.path, Self.steamLibraryURL]
        } else {
            arguments = [exe.path] + userArguments
        }
        return LaunchPlan(arguments: arguments, workingDirectory: workingDirectory,
                          environment: environment, prefix: prefix, preparation: preparation)
    }
}

private final class LaunchJob: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func start(_ process: Process) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw WinLiftError.cancelled }
        self.process = process
        try process.run()
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        // CrossOver bottles may contain unrelated apps. Never issue a global
        // wineserver kill, which could destroy their unsaved work.
        if let process, process.isRunning {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    func checkCancellation() throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw WinLiftError.cancelled }
    }
}

private final class LaunchLog: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var count = 0
    private let limit = 2 * 1024 * 1024

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url, options: .atomic)
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        let data = Data(text.utf8).prefix(max(0, limit - count))
        guard !data.isEmpty else { return }
        try? handle.write(contentsOf: data)
        count += data.count
    }

    deinit { try? handle.close() }
}

/// Nonblocking pipe reader. It outlives a detached wrapper until its remaining
/// children close stdout; memory and on-disk log size stay bounded.
final class OutputPump: @unchecked Sendable {
    let pipe = Pipe()
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "app.winlift.output", qos: .utility)
    private let source: DispatchSourceRead
    private var active = true
    private let output: @Sendable (String) -> Void

    init(output: @escaping @Sendable (String) -> Void) throws {
        self.output = output
        descriptor = dup(pipe.fileHandleForReading.fileDescriptor)
        guard descriptor >= 0 else { throw WinLiftError.runtimeUnavailable(AppLanguage.text("无法建立运行日志管道。", "Could not prepare the process log pipe.")) }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        try? pipe.fileHandleForReading.close()
        let fd = descriptor
        source.setCancelHandler { _ = close(fd) }
        source.setEventHandler { [self] in drain() }
        source.resume()
    }

    func drainPending() { queue.sync { drain() } }
    func cancel() { queue.sync { finish() }; try? pipe.fileHandleForWriting.close() }

    private func drain() {
        guard active else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        for _ in 0..<32 {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 { output(String(decoding: buffer.prefix(count), as: UTF8.self)) }
            else if count == 0 { finish(); return }
            else if errno == EAGAIN || errno == EWOULDBLOCK { return }
            else if errno != EINTR { finish(); return }
        }
    }

    private func finish() {
        guard active else { return }
        active = false
        source.setEventHandler {}
        source.cancel()
    }
}
