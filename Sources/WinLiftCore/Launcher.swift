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
    case steamRestarting
    case stopped
    case failed(String)
}

/// This is intentionally a process supervisor, not an emulator. Wine owns
/// compatibility and graphics translation; CrossOver owns its bottle settings.
public final class WineLauncher: @unchecked Sendable {
    private let store: LibraryStore
    private let lock = NSLock()
    private let steamDisplayLock = NSLock()
    private var jobs: [UUID: LaunchJob] = [:]
    private var otherWindowsLaunches: Set<UUID> = []
    private var pendingSteamGame: [String: TimeInterval] = [:]
    private var runFolders: [UUID: URL] = [:]

    public init(root: URL = LibraryStore.defaultRoot) { store = LibraryStore(root: root) }

    public func isRunning(entryID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return jobs[entryID] != nil
    }

    public func launch(entry: AppEntry, runtime: WineRuntime, crossOverBottle: String? = nil,
                       steamCompatibilityMode: Bool = false,
                       diagnostics: DiagnosticRun? = nil,
                       onPerformance: (@Sendable (PerformanceSnapshot) -> Void)? = nil,
                       onProcessStarted: (@Sendable (Int32) -> Void)? = nil,
                       onEvent: @escaping @Sendable (LaunchEvent) -> Void) throws {
        lock.lock()
        guard jobs[entry.id] == nil else { lock.unlock(); throw WinLiftError.alreadyRunning }
        let job = LaunchJob()
        jobs[entry.id] = job
        if !entry.isSteamClient && !entry.isSteamInstaller { otherWindowsLaunches.insert(entry.id) }
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let archive = diagnostics ?? (try? store.startDiagnosticRun(for: entry, runtime: runtime))
            setRunFolder(archive?.directory, for: entry.id)
            let forward: @Sendable (String) -> Void = { onEvent(.output($0)) }
            let emit: @Sendable (String) -> Void = { chunk in
                archive?.record(chunk)
                forward(chunk)
            }
            if archive == nil {
                forward(AppLanguage.text("无法写入诊断归档。\n", "Could not open the diagnostic archive.\n"))
            }
            func releaseJob() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard jobs[entry.id] === job else { return false }
                jobs.removeValue(forKey: entry.id)
                otherWindowsLaunches.remove(entry.id)
                return true
            }
            func complete(_ event: LaunchEvent) {
                if releaseJob() { onEvent(event) }
            }
            do {
                try job.checkCancellation()
                let plan = try LaunchPlan.make(entry: entry, runtime: runtime,
                                               bottle: crossOverBottle, store: store, steamCompatibilityMode: steamCompatibilityMode)
                let bundled = RuntimeDiscovery.isBundledWine(runtime)
                let fontPack = WineFontPack.bundled
                let settings = try? store.loadSettings()
                let automatic = bundled && (settings?.automaticGraphics ?? true)
                let graphics = GraphicsPlan.resolve(entry, enabled: automatic)
                if entry.steamGame != nil,
                   (try? MetalBenchmark.gamePID(entry: entry, store: store, launchedPID: nil)) != nil {
                    throw WinLiftError.alreadyRunning
                }
                let raw = archive?.directory.appendingPathComponent("frames.log") ?? store.frameCaptureURL(for: entry.id)
                if graphics.mayPresentWithVulkan, entry.gameSettings?.vulkanTiming == true, RuntimeDiscovery.adaptiveLayer(for: runtime) != nil {
                    try? VulkanFrameCapture.start(at: raw)
                }
                if let preparation = plan.preparation {
                    onEvent(.preparing)
                    emit(AppLanguage.text("正在初始化独立 Wine 容器…\n", "Initializing a separate Wine bottle…\n"))
                    try FileManager.default.createDirectory(at: plan.prefix!, withIntermediateDirectories: true)
                    try store.prepareNewWineProfile(in: plan.prefix!)
                    if bundled || RuntimeDiscovery.isCompatibilityWine(runtime) { try? fontPack?.stageFonts(in: plan.prefix!) }
                    let code = try run(executable: preparation.executable, arguments: preparation.arguments,
                                       plan: plan, job: job, diagnostics: archive, output: forward)
                    guard code == 0 else { throw WinLiftError.processFailed(AppLanguage.text("容器初始化", "Wine bottle initialization"), code) }
                    let family = RuntimeDiscovery.packagedEngine(for: runtime).map { $0.legacy ? "wine-x64" : "mach9" } ?? ""
                    let marker = plan.prefix!.appendingPathComponent(".winlift-ready")
                    try Data(family.utf8).write(to: marker, options: .atomic)
                    if !family.isEmpty { WineRegistryWrite.shared.remember(marker) }
                }
                try job.checkCancellation()
                if let prefix = plan.prefix { try store.organizeWineProfile(in: prefix) }
                let adaptiveSteamDPI = bundled ? settings?.steamAdaptiveDPI : nil
                if let adaptiveSteamDPI, !entry.isSteamInstaller {
                    prepareSteamDisplay(entry: entry, runtime: runtime, plan: plan, adaptive: adaptiveSteamDPI, log: emit)
                    try job.checkCancellation()
                }
                if let prefix = plan.prefix, let fontPack {
                    do {
                        let installed = try fontPack.install(in: prefix) { arguments in
                            if arguments.first == "rundll32.exe" { emit(AppLanguage.text("正在为此容器安装中英文字体…\n", "Installing Chinese and English fonts in this bottle…\n")) }
                            return try run(executable: runtime.executableURL, arguments: arguments,
                                           plan: plan, job: job, timeout: 25, diagnostics: archive, output: forward)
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
                let config = PerformanceConfiguration(entry: entry)
                let layer = RuntimeDiscovery.adaptiveLayer(for: runtime)
                let fontClarity = layer.flatMap { _ in AdaptiveFontClarity(entry: entry, runtime: runtime, store: store, graphics: graphics) }
                if graphics.mayPresentWithVulkan, !isSteam, entry.steamGame == nil,
                   config.adaptive || config.settings.vulkanTiming || fontClarity != nil,
                   onPerformance != nil || fontClarity != nil, let layer {
                    do {
                        adaptive = try AdaptiveSession(entry: entry, runtime: runtime, layer: layer,
                                                       root: store.root,
                                                       monitoringOnly: !config.adaptive, fontClarity: fontClarity,
                                                       onFontClarity: { sharpen in emit(AdaptiveFontClarity.notice(sharpen: sharpen)) }) { sample in
                            archive?.record(sample)
                            onPerformance?(sample)
                        }
                    } catch {
                        emit(AppLanguage.text("无法初始化自动调度：\(error.localizedDescription)\n", "Could not initialize adaptive pacing (\(error.localizedDescription)).\n"))
                    }
                }
                let session = adaptive
                defer { session?.finish() }
                var environment = plan.environment
                if bundled, let prefix = plan.prefix {
                    environment = try gameEnvironment(environment, entry: entry, runtime: runtime, prefix: prefix,
                                                       graphics: graphics, runFolder: archive?.directory)
                    emit(AppLanguage.text("图形方案 · \(graphics.summary)\n", "Graphics profile · \(graphics.summary)\n"))
                } else if runtime.kind == .gamePortingToolkit {
                    emit("Game Porting Toolkit · D3DMetal\n")
                }
                if fontClarity?.sharpen == true {
                    emit(AppLanguage.text("字体清晰度 · 已增强小字号笔画对比度。\n", "Text clarity · Small-text contrast is enhanced.\n"))
                }
                if steamCompatibilityMode {
                    emit(AppLanguage.text("Steam · 使用软件渲染客户端界面。\n", "Steam · Using software rendering for the client interface.\n"))
                }
                emit(AppLanguage.text("启动 \(entry.name)\n", "Launching \(entry.name)\n"))
                let steamBootstrap = entry.isSteamClient ? SteamBootstrapLog(in: plan.workingDirectory) : nil
                let arguments = entry.steamGame != nil && adaptiveSteamDPI == true
                    ? Array(plan.arguments.prefix(1)) + ["-silent"] + plan.arguments.dropFirst() : plan.arguments
                let code = try run(executable: runtime.executableURL, arguments: arguments,
                                   plan: plan, job: job, environment: session?.launchEnvironment(environment) ?? environment,
                                   diagnostics: archive, output: { chunk in session?.consume(chunk); forward(chunk) },
                                   started: { pid in
                    session?.attach(to: pid)
                    onProcessStarted?(pid)
                    // The client can outlive every game it starts. Its stdout
                    // is still drained, but it cannot occupy the game's slot.
                    if entry.steamGame != nil { _ = releaseJob() }
                    onEvent(.running)
                })
                emit(AppLanguage.text("启动进程已退出（\(code)）。\n", "Launch process exited (\(code)).\n"))
                if steamBootstrap?.isUpdateRestart(exitCode: code) == true {
                    emit(AppLanguage.text("Steam 更新完成，客户端正在重启。\n", "Steam finished updating and is relaunching.\n"))
                    complete(.steamRestarting)
                } else {
                    complete(.finished(code))
                }
            } catch {
                if (error as? WinLiftError) == .cancelled {
                    archive?.record(AppLanguage.text("启动已停止。\n", "Launch stopped.\n"))
                    complete(.stopped)
                } else {
                    archive?.record(error.localizedDescription + "\n")
                    complete(.failed(error.localizedDescription))
                }
            }
        }
    }

    public func refreshSteamRules(for entry: AppEntry, runtime: WineRuntime) async throws {
        try await Task.detached(priority: .utility) { [self] in
            guard RuntimeDiscovery.isBundledWine(runtime), entry.steamGame != nil,
                  let prefix = store.initializedBottle(containing: URL(fileURLWithPath: entry.executablePath)) else { return }
            _ = try GameRules.writeSteamRules(prefix: prefix, store: store, runtime: runtime, runFolders: currentRunFolders())
        }.value
    }

    public func showSteamWindow(entry: AppEntry, runtime: WineRuntime) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                continuation.resume(with: Result { try requestSteamWindow(entry: entry, runtime: runtime) })
            }
        }
    }

    private func requestSteamWindow(entry: AppEntry, runtime: WineRuntime) throws {
        let plan = try LaunchPlan.make(entry: entry, runtime: runtime, bottle: nil, store: store,
                                       showSteamWindow: true)
        let archive = try? store.startDiagnosticRun(for: entry, runtime: runtime)
        var environment = plan.environment
        if RuntimeDiscovery.isBundledWine(runtime), let prefix = plan.prefix {
            if let adaptive = try? store.loadSettings().steamAdaptiveDPI {
                prepareSteamDisplay(entry: entry, runtime: runtime, plan: plan, adaptive: adaptive) { archive?.record($0) }
            }
            let graphics = GraphicsPlan.resolve(entry, enabled: false)
            environment = try gameEnvironment(environment, entry: entry, runtime: runtime, prefix: prefix, graphics: graphics)
        }

        // Steam forwards this request to its existing instance. If it
        // has just quit, the same command opens a fresh client.
        let request = Process()
        request.executableURL = runtime.executableURL
        request.arguments = plan.arguments
        request.currentDirectoryURL = plan.workingDirectory
        request.environment = environment
        archive?.record(AppLanguage.text("请求显示 Steam 窗口。\n", "Requested the Steam window.\n"))
        let pump = try OutputPump { archive?.record($0) }
        request.standardOutput = pump.pipe.fileHandleForWriting
        request.standardError = pump.pipe.fileHandleForWriting
        let exited = DispatchGroup()
        let bootstrap = SteamBootstrapLog(in: plan.workingDirectory)
        exited.enter()
        request.terminationHandler = { process in
            archive?.record(AppLanguage.text("Steam 窗口请求已退出（\(process.terminationStatus)）。\n",
                                             "Steam window request exited (\(process.terminationStatus)).\n"))
            exited.leave()
        }
        do { try request.run() }
        catch { pump.cancel(); throw error }
        try? pump.pipe.fileHandleForWriting.close()
        if exited.wait(timeout: .now() + .seconds(2)) == .success {
            pump.drainPending()
            if request.terminationStatus != 0 && !bootstrap.isUpdateRestart(exitCode: request.terminationStatus) {
                throw WinLiftError.processFailed(AppLanguage.text("显示 Steam 窗口", "Opening the Steam window"), request.terminationStatus)
            }
        }
    }

    private func prepareSteamDisplay(entry: AppEntry, runtime: WineRuntime, plan: LaunchPlan, adaptive: Bool,
                                     log: @escaping @Sendable (String) -> Void) {
        guard let prefix = plan.prefix, store.isBottleReady(prefix) else { return }
        if entry.isSteamClient || entry.steamGame != nil {
            updateSteamDisplay(steam: URL(fileURLWithPath: entry.executablePath), runtime: runtime, plan: plan,
                               foreground: adaptive && entry.isSteamClient, launchingGame: entry.steamGame != nil,
                               resumeInBackground: nil, log: log)
            return
        }
        guard adaptive, let entries = try? store.load() else { return }
        for client in entries where client.isSteamClient {
            guard let steamPlan = try? LaunchPlan.make(entry: client, runtime: runtime, bottle: nil, store: store, showSteamWindow: true),
                  let steamPrefix = steamPlan.prefix else { continue }
            let steam = URL(fileURLWithPath: client.executablePath)
            let resumeSteam = { [self] in
                let graphics = GraphicsPlan.resolve(client, enabled: false)
                return (try? gameEnvironment(steamPlan.environment, entry: client, runtime: runtime,
                                             prefix: steamPrefix, graphics: graphics)) ?? steamPlan.environment
            }
            if steamPrefix.resolvingSymlinksInPath() == prefix.resolvingSymlinksInPath() {
                updateSteamDisplay(steam: steam, runtime: runtime, plan: steamPlan, foreground: false,
                                   launchingGame: true, resumeInBackground: resumeSteam, log: log)
            } else {
                DispatchQueue.global(qos: .utility).async { [self] in
                    updateSteamDisplay(steam: steam, runtime: runtime, plan: steamPlan, foreground: false,
                                       launchingGame: false, resumeInBackground: resumeSteam, log: log)
                }
            }
        }
    }

    private func updateSteamDisplay(steam: URL, runtime: WineRuntime, plan: LaunchPlan, foreground: Bool,
                                    launchingGame: Bool, resumeInBackground: (() -> [String: String])?, log: (String) -> Void) {
        guard let prefix = plan.prefix else { return }
        steamDisplayLock.lock()
        defer { steamDisplayLock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        let key = prefix.resolvingSymlinksInPath().path
        pendingSteamGame = pendingSteamGame.filter { $0.value > now }
        if launchingGame { pendingSteamGame[key] = now + 45 }
        lock.lock()
        let launchingOtherApp = !otherWindowsLaunches.isEmpty
        lock.unlock()
        let display: SteamDisplay = foreground && !launchingOtherApp && pendingSteamGame[key] == nil ? .retina : .standard
        do {
            try display.apply(steam: steam, runtime: runtime, plan: plan, resumeInBackground: resumeInBackground, log: log)
        } catch {
            log(AppLanguage.text("Steam 显示切换暂缓。\(error.localizedDescription)\n",
                                 "Steam display change deferred. \(error.localizedDescription)\n"))
        }
    }

    private func gameEnvironment(_ original: [String: String], entry: AppEntry, runtime: WineRuntime,
                                 prefix: URL, graphics: GraphicsPlan, runFolder: URL? = nil) throws -> [String: String] {
        var environment = original
        let executable = URL(fileURLWithPath: entry.executablePath)
        var rules: [String] = []
        if entry.isSteamClient || entry.steamGame != nil || entry.isSteamInstaller {
            let file = try GameRules.writeSteamRules(prefix: prefix, store: store, runtime: runtime,
                                                     replacing: entry, runFolders: currentRunFolders())
            if environment["WINE_COMPATDB_FILE"] == nil {
                environment["WINE_COMPATDB_FILE"] = file.path
            } else {
                rules.append(try String(contentsOf: file, encoding: .utf8))
            }
        }
        if entry.steamGame == nil {
            let config = PerformanceConfiguration(entry: entry)
            let cache = GameRules.cacheSettings(entry: entry, runtime: runtime, prefix: prefix, store: store,
                                                fex: config.settings.fexDiskCache)
            rules += GameRules.ruleLines(entry: entry, runtime: runtime, prefix: prefix, store: store,
                                         graphics: graphics, runFolder: runFolder, cache: cache)
            // Native libraries loaded by this process can also read the host environment.
            if executable.lastPathComponent.lowercased() != "steam.exe" {
                for (key, value) in cache where environment[key] == nil {
                    environment[key] = value
                }
            }
            if let queueLimit = config.queueLimit(for: graphics), !entry.isSteamClient {
                environment["VKD3D_SWAPCHAIN_LATENCY_FRAMES"] = String(queueLimit)
            }
            if graphics.mayPresentWithVulkan, executable.lastPathComponent.lowercased() != "steam.exe",
               config.adaptive || config.settings.vulkanTiming {
                environment["WINLIFT_FRAME_RAW_PATH"] = (runFolder?.appendingPathComponent("frames.log")
                    ?? store.frameCaptureURL(for: entry.id)).path
            }
        }
        if !rules.isEmpty {
            environment["WINE_COMPATDB"] = ([environment["WINE_COMPATDB"]].compactMap { $0 } + rules)
                .joined(separator: "\n")
        }
        return environment
    }

    private func setRunFolder(_ url: URL?, for id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        runFolders[id] = url
    }

    private func currentRunFolders() -> [UUID: URL] {
        lock.lock()
        defer { lock.unlock() }
        return runFolders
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
                     environment: [String: String]? = nil, timeout: Int? = nil,
                     diagnostics: DiagnosticRun?,
                     output: @escaping @Sendable (String) -> Void, started: ((Int32) -> Void)? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = plan.workingDirectory
        process.environment = environment ?? plan.environment
        let pump = try OutputPump { bytes in
            diagnostics?.record(bytes)
            output(String(decoding: bytes, as: UTF8.self))
        }
        process.standardOutput = pump.pipe.fileHandleForWriting
        process.standardError = pump.pipe.fileHandleForWriting
        do { try job.start(process) }
        catch { pump.cancel(); throw error }
        // The child owns its duplicated writer now. Keeping the parent's writer
        // open would prevent EOF and retain the output pump indefinitely.
        try? pump.pipe.fileHandleForWriting.close()
        started?(process.processIdentifier)
        let deadline = timeout.map { seconds in
            let work = DispatchWorkItem {
                guard process.isRunning else { return }
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(1)) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds), execute: work)
            return work
        }
        process.waitUntilExit()
        deadline?.cancel()
        pump.drainPending()
        // A detached Windows child can keep stdout alive after the Wine wrapper
        // exits. The pump drains it to EOF independently; never block on it or
        // close its pipe early, which could send SIGPIPE to the running app.
        try job.checkCancellation()
        return process.terminationStatus
    }
}

struct SteamBootstrapLog {
    private let path: URL
    private let initialSize: UInt64
    private let initialFileNumber: NSNumber?

    init(in steamDirectory: URL) {
        path = steamDirectory.appendingPathComponent("logs/bootstrap_log.txt")
        let attributes = try? FileManager.default.attributesOfItem(atPath: path.path)
        initialSize = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        initialFileNumber = attributes?[.systemFileNumber] as? NSNumber
    }

    func isUpdateRestart(exitCode: Int32) -> Bool {
        guard exitCode == 42, let handle = try? FileHandle(forReadingFrom: path) else { return false }
        defer { try? handle.close() }
        guard let length = try? handle.seekToEnd() else { return false }
        let fileNumber = (try? FileManager.default.attributesOfItem(atPath: path.path))?[.systemFileNumber] as? NSNumber
        let offset = fileNumber == initialFileNumber && length >= initialSize ? initialSize : 0
        // The updater writes its relaunch message near the end of its output.
        let tail = length - min(length, 64 * 1024)
        guard (try? handle.seek(toOffset: max(offset, tail))) != nil,
              let data = try? handle.read(upToCount: 64 * 1024) else { return false }
        let log = String(decoding: data, as: UTF8.self)
        return log.contains("] Update complete, launching Steam...") || log.contains("] 更新完成，正在启动 Steam...")
    }
}

/// A testable argument array is also the injection boundary: never construct a
/// shell string from a dropped file path or a CrossOver bottle name.
struct LaunchPlan: Sendable {
    static let steamLibraryURL = "steam://open/library"

    struct Preparation: Sendable { let executable: URL; let arguments: [String] }
    let arguments: [String]
    let workingDirectory: URL
    let environment: [String: String]
    let prefix: URL?
    let preparation: Preparation?

    // A different Wine architecture may overwrite an existing prefix before
    // the game even starts. Check its family before any Wine process runs.
    static func checkBottle(_ prefix: URL, legacy: Bool) throws {
        let marker = try? String(contentsOf: prefix.appendingPathComponent(".winlift-ready"), encoding: .utf8)
        let existingLegacy: Bool
        switch marker {
        case "wine-x64": existingLegacy = true
        case "mach9": existingLegacy = false
        default:
            let library = prefix.appendingPathComponent("drive_c/windows/system32/ntdll.dll")
            guard let image = try? PEInspector.inspectImage(library, allowLibrary: true), image.isDLL else { return }
            existingLegacy = image.architecture != .arm64
        }
        guard existingLegacy == legacy else {
            throw WinLiftError.runtimeUnavailable(existingLegacy
                ? AppLanguage.text("此程序使用 Intel 版 Wine 环境。请选择兼容版 Wine，保留原来的存档和设置。",
                                   "This app uses an Intel Wine bottle. Select compatibility Wine to keep its saves and settings.")
                : AppLanguage.text("此程序使用 Mach9 环境。请在支持 Mach9 的系统中使用原引擎，避免改写存档和设置。",
                                   "This app uses a Mach9 bottle. Use Mach9 on a supported system to protect its saves and settings."))
        }
    }

    static func make(entry: AppEntry, runtime: WineRuntime, bottle: String?, store: LibraryStore,
                     availableBottles: [String]? = nil, showSteamWindow: Bool = false,
                     steamCompatibilityMode: Bool = false) throws -> LaunchPlan {
        guard FileManager.default.isExecutableFile(atPath: runtime.executableURL.path) else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("找不到可执行的 Wine 程序，请检查设置。", "Check Run Settings for a valid Wine executable."))
        }
        let exe = URL(fileURLWithPath: entry.executablePath)
        let info = try PEInspector.inspect(exe)
        guard !info.isDLL else { throw WinLiftError.invalidExecutable(AppLanguage.text("DLL 不能直接启动。", "A DLL cannot be launched directly.")) }
        if runtime.kind == .gamePortingToolkit {
            guard RuntimeDiscovery.toolkitLibrary(for: runtime.executableURL) != nil else {
                throw WinLiftError.runtimeUnavailable(AppLanguage.text("找不到 D3DMetal。请选择已配置好的 GPTK 运行环境。", "D3DMetal is missing. Select a configured Game Porting Toolkit runtime."))
            }
            guard info.architecture == .x64, entry.steamGame == nil, !entry.isSteamClient, !entry.isSteamInstaller else {
                throw WinLiftError.runtimeUnavailable(AppLanguage.text("GPTK 对照测试需要独立的 64 位 Windows EXE。", "GPTK comparison requires a standalone 64-bit Windows EXE."))
            }
        }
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
        if steamCompatibilityMode && (!entry.isSteamClient || runtime.kind != .wine || showSteamWindow) {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("Steam 界面兼容启动仅适用于 Wine 中的 Steam 客户端。",
                                                                   "Steam interface compatibility mode requires the Steam client in Wine."))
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
        let toolkit = runtime.kind == .gamePortingToolkit
        let installedPrefix = toolkit ? nil : store.initializedBottle(for: entry)
        if showSteamWindow && installedPrefix == nil {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("找不到 Steam 使用的 WinLift Wine 容器。", "The WinLift Wine bottle for Steam could not be found."))
        }
        if entry.steamGame != nil {
            guard installedPrefix != nil, info.architecture == entry.architecture,
                  exe.lastPathComponent.lowercased() == "steam.exe", entry.steamGame?.appID != 0 else {
                throw WinLiftError.runtimeUnavailable(AppLanguage.text("找不到该 Steam 游戏使用的 WinLift Steam 容器。", "The WinLift Steam bottle for this game could not be found."))
            }
        }
        let prefix = toolkit ? store.toolkitBottle(for: entry) : installedPrefix ?? store.bottleURL(for: entry.id, name: entry.name)
        environment["WINEPREFIX"] = prefix.path
        let packaged = RuntimeDiscovery.packagedEngine(for: runtime)
        if let packaged {
            try checkBottle(prefix, legacy: packaged.legacy)
            // A different system Wine may have exported these in the login shell.
            for key in ["WINELOADER", "WINEDLLPATH", "WINE_COMPATDB_FILE", "WINE_COMPATDB"] {
                environment.removeValue(forKey: key)
            }
            environment["WINESERVER"] = packaged.executable.deletingLastPathComponent().appendingPathComponent("wineserver").path
        }
        if toolkit {
            environment.removeValue(forKey: "WINE_COMPATDB")
            environment.removeValue(forKey: "WINE_COMPATDB_FILE")
            environment["WINEESYNC"] = "1"
        }
        // Disable Wine diagnostic tracing, not application rendering or safety checks.
        environment["WINEDEBUG"] = "-all"
        let ready = store.isBottleReady(prefix) || (packaged != nil &&
            WineRegistryWrite.shared.awaitingFlush(prefix.appendingPathComponent(".winlift-ready")))
        let wineboot = runtime.executableURL.deletingLastPathComponent().appendingPathComponent("wineboot")
        let preparation: Preparation? = ready ? nil : packaged != nil
            ? Preparation(executable: runtime.executableURL, arguments: ["wineboot.exe", "--init"])
            : (
            FileManager.default.isExecutableFile(atPath: wineboot.path)
                ? Preparation(executable: wineboot, arguments: ["--init"])
                : Preparation(executable: runtime.executableURL, arguments: ["wineboot", "--init"]))
        let userArguments = entry.gameSettings?.arguments ?? []
        let arguments: [String]
        if let game = entry.steamGame {
            arguments = [exe.path, "-applaunch", String(game.appID)] + userArguments
        } else if steamCompatibilityMode {
            arguments = [exe.path, "-cef-disable-gpu"] + userArguments.filter { $0.lowercased() != "-cef-disable-gpu" }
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

/// Nonblocking pipe reader. It outlives a detached wrapper until its remaining
/// children close stdout. Output is archived in bounded chunks.
final class OutputPump: @unchecked Sendable {
    let pipe = Pipe()
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "app.winlift.output", qos: .utility)
    private let source: DispatchSourceRead
    private var active = true
    // Only the serial drain queue touches this storage. A busy child should
    // spend as little time as possible blocked on a full stdout pipe.
    private var scratch = [UInt8](repeating: 0, count: 64 * 1024)
    private let output: @Sendable (Data) -> Void

    init(output: @escaping @Sendable (Data) -> Void) throws {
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
        var consumed = 0
        // Bound a dispatch to 256 KiB as before. Coalesce tiny writes and
        // archive every byte before cancelling a pipe that reached EOF.
        while consumed < 256 * 1024 {
            var used = 0
            var end = false
            scratch.withUnsafeMutableBytes { buffer in
                while used < buffer.count {
                    let count = read(descriptor, buffer.baseAddress!.advanced(by: used), buffer.count - used)
                    if count > 0 { used += count; continue }
                    if count < 0 && errno == EINTR { continue }
                    end = count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)
                    break
                }
                if used > 0 { output(Data(bytes: buffer.baseAddress!, count: used)) }
            }
            if end { finish(); return }
            if used < scratch.count { return }
            consumed += used
        }
    }

    private func finish() {
        guard active else { return }
        active = false
        source.setEventHandler {}
        source.cancel()
    }
}
