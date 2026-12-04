import AppKit
import Combine
import Foundation
import WinLiftCore

enum LibrarySection: String, CaseIterable, Identifiable {
    case all = "应用库", running = "运行中", diagnostics = "诊断"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .running: return "play.circle"
        case .diagnostics: return "waveform.path.ecg"
        }
    }
}

enum GraphicsTarget: String, CaseIterable, Identifiable {
    case directX12 = "DirectX 12", directX11 = "DirectX 11", vulkan = "Vulkan", general = "普通应用"
    var id: String { rawValue }
    var recommendation: String {
        switch self {
        case .directX12: return "内置 Wine 使用 vkd3d-proton。具体游戏的兼容性取决于它使用的特性。"
        case .directX11: return "内置 Wine 使用 DXMT。"
        case .vulkan: return "内置 Wine 通过 KosmicKrisp 将 Vulkan 转为 Metal。"
        case .general: return "轻量 Windows 工具可先尝试 Wine；缺失的运行库需要在对应环境中安装。"
        }
    }
}

struct AppRunState {
    var label: String
    var active: Bool
    var failed: Bool = false
}

@MainActor
final class AppModel: ObservableObject {
    @Published var entries: [AppEntry] = []
    @Published var section: LibrarySection = .all
    @Published var search = ""
    @Published var runtimes: [WineRuntime] = []
    @Published var bottles: [String] = []
    @Published var states: [UUID: AppRunState] = [:]
    @Published private(set) var performance: [UUID: PerformanceSnapshot] = [:]
    @Published var logs: [String] = []
    @Published var showSettings = false
    @Published var errorMessage: String?
    @Published var engineVersion = "尚未检测"
    @Published var probing = false
    @Published var importing = false
    @Published var pendingLaunchIDs: Set<UUID> = []
    @Published var shownPerformanceID: UUID?
    @Published private(set) var benchmarkHistory: [UUID: [BenchmarkRun]] = [:]
    @Published private(set) var benchmarkID: UUID?
    @Published private(set) var benchmarkMessage = ""

    @Published var runtimeID: String {
        didSet { defaults.set(runtimeID, forKey: "runtimeID"); engineVersion = "尚未检测" }
    }
    @Published var customPath: String {
        didSet { defaults.set(customPath, forKey: "customPath") }
    }
    @Published var bottle: String {
        didSet { defaults.set(bottle, forKey: "bottle") }
    }
    @Published var autoLaunch: Bool {
        didSet { defaults.set(autoLaunch, forKey: "autoLaunch") }
    }
    @Published var graphicsTarget: GraphicsTarget {
        didSet { defaults.set(graphicsTarget.rawValue, forKey: "graphicsTarget") }
    }

    private let defaults: UserDefaults
    private let store: LibraryStore
    private let launcher: WineLauncher
    private var outputBuffer: OutputBuffer!
    private var processIDs: [UUID: Int32] = [:]
    private var launchProfiles: [UUID: (PerformanceConfiguration, String)] = [:]
    private var benchmarkTask: Task<Void, Never>?
    private var steamMonitors: [UUID: SteamAdaptiveMonitor] = [:]
    private var runningSteamRuntime: [UUID: WineRuntime] = [:]
    private let logClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        return formatter
    }()

    init() {
        let defaults = UserDefaults.standard
        self.defaults = defaults
        store = LibraryStore()
        launcher = WineLauncher()
        runtimeID = defaults.string(forKey: "runtimeID") ?? ""
        customPath = defaults.string(forKey: "customPath") ?? ""
        bottle = defaults.string(forKey: "bottle") ?? ""
        autoLaunch = defaults.object(forKey: "autoLaunch") as? Bool ?? true
        graphicsTarget = GraphicsTarget(rawValue: defaults.string(forKey: "graphicsTarget") ?? "") ?? .directX12
        do { entries = try store.load() }
        catch { errorMessage = "读取应用库失败：\(error.localizedDescription)" }
        refreshRuntimes()
        outputBuffer = OutputBuffer { [weak self] output in self?.appendLog(output) }
    }

    var runtime: WineRuntime? { runtimes.first { $0.id == runtimeID } }
    var runningCount: Int { states.values.filter(\.active).count }
    var configurationReady: Bool { runtime != nil && (runtime?.kind != .crossOver || !bottle.isEmpty) }
    var adaptiveAvailable: Bool { runtime.flatMap { RuntimeDiscovery.adaptiveLayer(for: $0) } != nil }
    var lowLatencyAvailable: Bool { runtime.map(RuntimeDiscovery.isBundledWine) == true }
    var activeEngineKey: String? { runtime.map(WorkspacePaths.engineKey) }
    var hasSteamClient: Bool { entries.contains { $0.steamGame == nil && $0.executablePath.lowercased().hasSuffix("/steam.exe") } }
    var filteredEntries: [AppEntry] {
        entries.filter { entry in
            (section != .running || states[entry.id]?.active == true) &&
            (search.isEmpty || entry.name.localizedCaseInsensitiveContains(search))
        }
    }

    func refreshRuntimes() {
        runtimes = RuntimeDiscovery.discover(customPath: customPath.isEmpty ? nil : customPath)
        bottles = RuntimeDiscovery.crossOverBottles()
        if !runtimes.contains(where: { $0.id == runtimeID }) {
            runtimeID = runtimes.first(where: { $0.kind == .wine })?.id ?? runtimes.first?.id ?? ""
        }
        if !bottle.isEmpty && !bottles.contains(bottle) { bottle = "" }
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "添加 Windows 应用"
        panel.message = "选择 EXE 文件；请保留同目录中的 DLL 和其他资源。"
        panel.allowedFileTypes = ["exe"]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { importFiles(panel.urls) }
    }

    func chooseRuntime() {
        let panel = NSOpenPanel()
        panel.title = "选择 Wine 可执行文件"
        panel.message = "选择可信运行引擎中的 wine 或 wine64 文件。"
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            customPath = url.path
            refreshRuntimes()
            if let match = runtimes.first(where: { $0.executableURL.standardizedFileURL == url.standardizedFileURL }) {
                runtimeID = match.id
            }
        }
    }

    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        importing = true
        Task {
            var failures: [String] = []
            for url in urls {
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try LibraryStore().makeEntry(for: url) }
                }.value
                switch result {
                case .success(let entry):
                    let existing = entries.first { $0.steamGame == nil && $0.executablePath == entry.executablePath }
                    if existing == nil { entries.append(entry); save() }
                    if autoLaunch { launch(existing ?? entry) }
                case .failure(let error):
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            importing = false
            if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
        }
    }

    func importSteamGames() {
        guard !importing else { return }
        let clients = entries.filter { $0.steamGame == nil && $0.executablePath.lowercased().hasSuffix("/steam.exe") }
        importing = true
        Task {
            let store = self.store
            let discovered = await Task.detached(priority: .utility) {
                clients.flatMap { SteamLibrary.installedGames(client: $0, store: store) }
            }.value
            importing = false
            var added = 0
            for game in discovered where !entries.contains(where: {
                $0.steamGame?.appID == game.steamGame?.appID && $0.executablePath == game.executablePath
            }) {
                entries.append(game)
                added += 1
            }
            if added > 0 { save() }
            appendLog("Steam · 找到 \(discovered.count) 款已安装游戏，新增 \(added) 款")
            if discovered.isEmpty { errorMessage = "未找到 WinLift 的 Steam 容器中已安装的游戏。请先在 Steam 中完成安装。" }
        }
    }

    func launch(_ entry: AppEntry) {
        guard states[entry.id]?.active != true else { return }
        guard let runtime, configurationReady else {
            pendingLaunchIDs.insert(entry.id)
            showSettings = true
            return
        }
        if entry.steamGame != nil && !RuntimeDiscovery.isBundledWine(runtime) {
            errorMessage = "请在运行设置选择内置 Wine，然后启动 Steam 游戏。"
            return
        }
        pendingLaunchIDs.remove(entry.id)
        performance.removeValue(forKey: entry.id)
        processIDs.removeValue(forKey: entry.id)
        states[entry.id] = AppRunState(label: "准备中", active: true)
        appendLog("\(entry.name) · 使用 \(runtime.name)\(runtime.kind == .crossOver ? " / " + bottle : "")")
        do {
            let buffer = outputBuffer!
            if entry.steamGame != nil, steamMonitors[entry.id] == nil, adaptiveAvailable,
               entry.adaptivePerformance == true || entry.gameSettings?.vulkanTiming == true {
                steamMonitors[entry.id] = try SteamAdaptiveMonitor(entry: entry, runtime: runtime, store: store) { [weak self] in
                    Task { @MainActor in self?.steamMonitors.removeValue(forKey: entry.id) }
                } report: { [weak self] snapshot in
                    Task { @MainActor in self?.performance[entry.id] = snapshot }
                }
            }
            let profile = PerformanceConfiguration(entry: entry)
            let engine = WorkspacePaths.engineKey(for: runtime)
            try launcher.launch(entry: entry, runtime: runtime, crossOverBottle: runtime.kind == .crossOver ? bottle : nil,
                                onPerformance: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.performance[entry.id] = snapshot
                }
            }, onProcessStarted: { [weak self] pid in
                Task { @MainActor in
                    self?.processIDs[entry.id] = pid
                    self?.launchProfiles[entry.id] = (profile, engine)
                }
            }) { [weak self, buffer] event in
                if case .output(let output) = event {
                    buffer.submit("\(entry.name) · \(output)")
                } else {
                    Task { @MainActor [weak self] in self?.handle(event, entry: entry) }
                }
            }
            if entry.isSteamClient { runningSteamRuntime[entry.id] = runtime }
        } catch {
            states[entry.id] = AppRunState(label: "启动失败", active: false, failed: true)
            errorMessage = error.localizedDescription
            appendLog("\(entry.name) · \(error.localizedDescription)")
        }
    }

    func resumePendingLaunches() {
        guard configurationReady else { return }
        let pending = pendingLaunchIDs
        pendingLaunchIDs.removeAll()
        for entry in entries where pending.contains(entry.id) { launch(entry) }
    }

    private func handle(_ event: LaunchEvent, entry: AppEntry) {
        switch event {
        case .preparing:
            states[entry.id] = AppRunState(label: "初始化环境", active: true)
        case .running:
            states[entry.id] = entry.steamGame == nil ? AppRunState(label: "运行中", active: true)
                : AppRunState(label: "已交给 Steam", active: false)
            if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[index].lastLaunchedAt = Date()
                save()
            }
            appendLog("\(entry.name) · 已启动进程")
        case .output(let output): appendLog("\(entry.name) · \(output)")
        case .finished(let code):
            runningSteamRuntime.removeValue(forKey: entry.id)
            let success = entry.steamGame == nil ? "已结束" : "已交给 Steam"
            states[entry.id] = AppRunState(label: code == 0 ? success : "退出码 \(code)", active: false, failed: code != 0)
            if code != 0 { steamMonitors[entry.id]?.stop() }
            appendLog("\(entry.name) · 进程结束（\(code)）")
        case .stopped:
            runningSteamRuntime.removeValue(forKey: entry.id)
            states[entry.id] = AppRunState(label: "已停止启动进程", active: false)
            appendLog("\(entry.name) · 已停止启动进程；请确认程序窗口已退出")
        case .failed(let message):
            runningSteamRuntime.removeValue(forKey: entry.id)
            steamMonitors[entry.id]?.stop()
            states[entry.id] = AppRunState(label: "启动失败", active: false, failed: true)
            appendLog("\(entry.name) · \(message)")
            errorMessage = message
        }
    }

    func stop(_ entry: AppEntry) {
        states[entry.id] = AppRunState(label: "正在停止", active: true)
        launcher.stop(entryID: entry.id)
        steamMonitors[entry.id]?.stop()
    }

    func canShowSteamWindow(_ entry: AppEntry) -> Bool {
        runningSteamRuntime[entry.id]?.kind == .wine
            && store.initializedBottle(containing: URL(fileURLWithPath: entry.executablePath)) != nil
    }

    func showSteamWindow(_ entry: AppEntry) {
        guard let runtime = runningSteamRuntime[entry.id], canShowSteamWindow(entry) else { return }
        Task {
            do {
                try await launcher.showSteamWindow(entry: entry, runtime: runtime)
                appendLog("\(entry.name) · 已发送显示窗口的请求")
            } catch {
                appendLog("\(entry.name) · 显示窗口失败：\(error.localizedDescription)")
                errorMessage = "显示 Steam 窗口失败：\(error.localizedDescription)"
            }
        }
    }

    func setAdaptivePerformance(_ enabled: Bool, for entry: AppEntry) {
        guard states[entry.id]?.active != true,
              let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].adaptivePerformance = enabled
        if !enabled { performance.removeValue(forKey: entry.id) }
        saveSettings(for: entries[index])
    }

    func setLowInputLatency(_ enabled: Bool, for entry: AppEntry) {
        guard states[entry.id]?.active != true,
              let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].lowInputLatency = enabled
        performance.removeValue(forKey: entry.id)
        saveSettings(for: entries[index])
    }

    func showPerformance(_ entry: AppEntry) {
        do {
            benchmarkHistory[entry.id] = try store.benchmarkRuns(for: entry.id)
            shownPerformanceID = entry.id
        } catch { errorMessage = "读取基准记录失败：\(error.localizedDescription)" }
    }

    func updatePerformance(_ entry: AppEntry, settings: GameSettings, lowLatency: Bool, adaptive: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].gameSettings = settings
        entries[index].lowInputLatency = lowLatency
        entries[index].adaptivePerformance = adaptive
        saveSettings(for: entries[index])
    }

    func benchmark(_ entry: AppEntry, scene: String, condition: CacheCondition, seconds: Int, input: Double?) {
        guard benchmarkTask == nil else { return }
        guard let (configuration, engine) = launchProfiles[entry.id] else {
            errorMessage = "请先用 WinLift 启动这个游戏，再开始记录基准。"
            return
        }
        let pid = entry.steamGame == nil ? processIDs[entry.id] : nil
        let store = self.store
        let raw = store.frameCaptureURL(for: entry.id)
        benchmarkID = entry.id
        benchmarkMessage = "3 秒后开始，请切回游戏"
        benchmarkTask = Task {
            defer { benchmarkTask = nil; benchmarkID = nil }
            do {
                let target = try await Task.detached(priority: .utility) {
                    try MetalBenchmark.gamePID(entry: entry, store: store, launchedPID: pid)
                }.value
                try await Task.sleep(for: .seconds(3))
                try VulkanFrameCapture.start(at: raw)
                defer { try? FileManager.default.removeItem(at: raw) }
                let start = Date()
                benchmarkMessage = "正在录制 \(seconds) 秒"
                try await Task.sleep(for: .seconds(seconds))
                let end = Date()
                benchmarkMessage = "正在计算结果"
                // The system publishes completed timing intervals asynchronously.
                try await Task.sleep(for: .seconds(2))
                let metrics = try await Task.detached(priority: .utility) {
                    var metrics = try MetalBenchmark.capture(pid: target, from: start, to: end)
                    metrics.addFrameIntervals(VulkanFrameCapture.frames(at: raw, pid: target, from: start, to: end))
                    return metrics
                }.value
                try Task.checkCancellation()
                let run = BenchmarkRun(scene: scene, condition: condition, engine: engine, configuration: configuration,
                                       duration: seconds, inputMilliseconds: input, metrics: metrics)
                benchmarkHistory[entry.id] = try store.appendBenchmark(run, for: entry.id)
                benchmarkMessage = "本轮基准已保存"
            } catch is CancellationError {
                benchmarkMessage = "录制已取消"
            } catch {
                benchmarkMessage = error.localizedDescription
                appendLog("\(entry.name) · 基准采集失败：\(error.localizedDescription)")
            }
        }
    }

    func stopBenchmark() { benchmarkTask?.cancel() }

    func remove(_ entry: AppEntry) {
        guard states[entry.id]?.active != true else { return }
        entries.removeAll { $0.id == entry.id }
        pendingLaunchIDs.remove(entry.id)
        states.removeValue(forKey: entry.id)
        performance.removeValue(forKey: entry.id)
        steamMonitors[entry.id]?.stop()
        processIDs.removeValue(forKey: entry.id)
        launchProfiles.removeValue(forKey: entry.id)
        saveSettings(for: entry)
    }

    func probeRuntime() {
        guard let runtime, !probing else { return }
        probing = true
        Task {
            do {
                let version = try await RuntimeProbe.check(runtime)
                if runtimeID == runtime.id { engineVersion = version }
            } catch {
                if runtimeID == runtime.id { engineVersion = error.localizedDescription }
            }
            probing = false
        }
    }

    func openCrossOver() {
        guard let runtime = runtimes.first(where: { $0.kind == .crossOver }) else {
            NSWorkspace.shared.open(URL(string: "https://www.codeweavers.com/crossover")!)
            return
        }
        var appURL = runtime.executableURL
        while appURL.pathExtension != "app", appURL.path != "/" { appURL.deleteLastPathComponent() }
        if appURL.pathExtension == "app" { NSWorkspace.shared.open(appURL) }
    }

    func copyLogs() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(logs.joined(separator: "\n"), forType: .string)
    }

    func openFolder(_ url: URL) {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            if !NSWorkspace.shared.open(url) { errorMessage = "Finder 无法打开该文件夹。" }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func requestTermination() -> Bool {
        guard runningCount > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = "退出轻启？"
        alert.informativeText = "仍有 \(runningCount) 个启动进程。直接退出后，Windows 程序可能继续运行；停止启动进程也不保证关闭所有窗口，请先保存文件。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "直接退出")
        alert.addButton(withTitle: "停止启动进程并退出")
        switch alert.runModal() {
        case .alertSecondButtonReturn: return true
        case .alertThirdButtonReturn: launcher.stopAll(); return true
        default: return false
        }
    }

    private func save() {
        do { try store.save(entries) }
        catch { errorMessage = "保存应用库失败：\(error.localizedDescription)" }
    }

    private func saveSettings(for entry: AppEntry) {
        do {
            try store.save(entries)
            if let runtime { try launcher.refreshSteamRules(for: entry, runtime: runtime) }
        } catch { errorMessage = "保存游戏设置失败：\(error.localizedDescription)" }
    }

    private func appendLog(_ message: String) {
        let stamp = logClock.string(from: Date())
        let lines = message.split(separator: "\n", omittingEmptySubsequences: true)
        logs.append(contentsOf: lines.suffix(400).map { "[\(stamp)] \($0.prefix(2048))" })
        if logs.count > 400 { logs.removeFirst(logs.count - 400) }
    }
}

/// Batch diagnostics independently of frame rendering. A noisy EXE cannot queue
/// an unbounded number of UI updates or retain unbounded output in memory.
private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ""
    private var scheduled = false
    private let deliver: @MainActor @Sendable (String) -> Void

    init(deliver: @escaping @MainActor @Sendable (String) -> Void) { self.deliver = deliver }

    func submit(_ output: String) {
        lock.lock()
        pending = String((pending + String(output.prefix(8192))).suffix(16384))
        let shouldSchedule = !scheduled
        scheduled = true
        lock.unlock()
        if shouldSchedule {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) { [self] in
                lock.lock()
                let text = pending
                pending = ""
                scheduled = false
                lock.unlock()
                Task { @MainActor [deliver] in deliver(text) }
            }
        }
    }
}
