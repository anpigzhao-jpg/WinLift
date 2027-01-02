import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers
import WinLiftCore

enum LibrarySection: String, CaseIterable, Identifiable {
    case all, running, diagnostics
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: AppLanguage.text("应用库", "App Library")
        case .running: AppLanguage.text("运行中", "Running")
        case .diagnostics: AppLanguage.text("诊断", "Diagnostics")
        }
    }
    var symbol: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .running: return "play.circle"
        case .diagnostics: return "waveform.path.ecg"
        }
    }
}

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, steam, epic, standalone, hidden

    var id: Self { self }
    var title: String {
        switch self {
        case .all: AppLanguage.text("全部", "All Apps")
        case .steam: "Steam"
        case .epic: "Epic"
        case .standalone: AppLanguage.text("单机 / 其他", "Standalone")
        case .hidden: AppLanguage.text("已隐藏", "Hidden")
        }
    }

    func includes(_ entry: AppEntry) -> Bool {
        if entry.isHidden == true { return self == .hidden }
        return self == .all || rawValue == entry.librarySource.rawValue
    }
}

enum AppRunState {
    case preparing, initializing, running, handedToSteam, finished, stopping, stopped, launchFailed
    case exited(Int32)

    var active: Bool {
        switch self {
        case .preparing, .initializing, .running, .stopping: true
        default: false
        }
    }

    var failed: Bool {
        switch self {
        case .launchFailed, .exited: true
        default: false
        }
    }

    var label: String {
        switch self {
        case .preparing: AppLanguage.text("准备中", "Preparing")
        case .initializing: AppLanguage.text("初始化环境", "Initializing")
        case .running: AppLanguage.text("运行中", "Running")
        case .handedToSteam: AppLanguage.text("已交给 Steam", "Handed off to Steam")
        case .finished: AppLanguage.text("已结束", "Finished")
        case .stopping: AppLanguage.text("正在停止", "Stopping")
        case .stopped: AppLanguage.text("已停止启动进程", "Launch stopped")
        case .launchFailed: AppLanguage.text("启动失败", "Launch failed")
        case .exited(let code): AppLanguage.text("退出码 \(code)", "Exit code \(code)")
        }
    }
}

private enum BenchmarkStatus {
    case idle, countdown, recording(Int), calculating, saved, canceled, failed(String)

    var message: String {
        switch self {
        case .idle: ""
        case .countdown: AppLanguage.text("3 秒后开始，请切回游戏", "Return to the game. Recording starts in 3 seconds.")
        case .recording(let seconds): AppLanguage.text("正在录制 \(seconds) 秒", "Recording for \(seconds) seconds")
        case .calculating: AppLanguage.text("正在计算结果", "Calculating Results")
        case .saved: AppLanguage.text("本轮基准已保存", "Benchmark Saved")
        case .canceled: AppLanguage.text("录制已取消", "Recording Canceled")
        case .failed(let message): message
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var entries: [AppEntry] = []
    @Published var section: LibrarySection = .all
    @Published var search = ""
    @Published var runtimes: [WineRuntime] = []
    @Published var bottles: [String] = []
    @Published var states: [UUID: AppRunState] = [:]
    private var previewActive = true
    private(set) var performance: [UUID: PerformanceSnapshot] = [:] {
        willSet { if previewActive { objectWillChange.send() } }
    }
    // Output is archived continuously. Only the visible preview needs a
    // SwiftUI refresh; refreshing the whole library costs work during games.
    var logs: [String] = [] {
        willSet { if previewActive && section == .diagnostics { objectWillChange.send() } }
    }
    @Published var showSettings = false
    @Published var errorMessage: String?
    @Published private var detectedEngineVersion: String?
    @Published var probing = false
    @Published var importing = false
    @Published var pendingLaunchIDs: Set<UUID> = []
    @Published var shownPerformanceID: UUID?
    @Published private(set) var workspaceOpening = true
    @Published private(set) var benchmarkHistory: [UUID: [BenchmarkRun]] = [:]
    @Published private(set) var benchmarkID: UUID?
    @Published private var benchmarkStatus = BenchmarkStatus.idle
    var benchmarkMessage: String { benchmarkStatus.message }

    @Published var language: AppLanguage {
        didSet {
            AppLanguage.select(language)
            persistSettings()
            runtimes = RuntimeDiscovery.discover(customPath: customPath.isEmpty ? nil : customPath)
            logClock.locale = language.locale
        }
    }

    @Published var runtimeID: String {
        didSet { persistSettings(); detectedEngineVersion = nil }
    }
    @Published var customPath: String {
        didSet { persistSettings() }
    }
    @Published var bottle: String {
        didSet { persistSettings() }
    }
    @Published var autoLaunch: Bool {
        didSet { persistSettings() }
    }
    @Published var automaticGraphics: Bool {
        didSet { persistSettings() }
    }
    @Published var steamAdaptiveDPI: Bool? {
        didSet { persistSettings() }
    }
    @Published var libraryScanMode: LibraryScanMode {
        didSet {
            guard oldValue != libraryScanMode else { return }
            persistSettings()
            pauseLibraryScanning()
            lastFolderScan = nil
            refreshVisibleLibrary()
        }
    }

    let store: LibraryStore
    private let launcher: WineLauncher
    private var applicationDiagnostics: DiagnosticRun?
    private var diagnosticMaintenance: DispatchSourceTimer?
    private var runFolders: [UUID: URL] = [:]
    @Published var scanningLibrary = false
    @Published var libraryFilter: LibraryFilter = .all
    private var scanFolders: [String] = []
    private var removedDiscoveries: Set<String> = []
    private var libraryRefreshTimer: Timer?
    private var lastFolderScan: TimeInterval?
    private var pendingFolderScan = false
    private var workspaceRefreshNeeded = false
    private var libraryScanTask: Task<Void, Never>?
    private var workspaceReady = false
    private var pendingOpenFiles: [URL] = []
    private var outputBuffer: OutputBuffer!
    private var processIDs: [UUID: Int32] = [:]
    private var launchProfiles: [UUID: (PerformanceConfiguration, String, WineRuntime)] = [:]
    private var benchmarkTask: Task<Void, Never>?
    private var steamMonitors: [UUID: SteamAdaptiveMonitor] = [:]
    private var cleaningSteamGames: Set<UUID> = []
    private var runningSteamRuntime: [UUID: WineRuntime] = [:]
    private let logClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = AppLanguage.current.locale
        formatter.timeStyle = .medium
        return formatter
    }()

    init() {
        let library = LibraryStore()
        store = library
        launcher = WineLauncher(root: library.root)
        language = AppLanguage.current
        runtimeID = ""
        customPath = ""
        bottle = ""
        autoLaunch = true
        automaticGraphics = true
        libraryScanMode = .quick
        outputBuffer = OutputBuffer { [weak self] output in self?.appendLog(output, archive: false) }
        Task { [weak self] in
            let startup = await Task.detached(priority: .userInitiated) {
                Result {
                    try library.prepareWorkspace()
                    let settings = try library.loadSettings()
                    let entries = try library.load()
                    return (settings, entries, try? library.startDiagnosticRun())
                }
            }.value
            switch startup {
            case .success(let snapshot):
                self?.finishOpening(settings: snapshot.0, entries: snapshot.1, diagnostics: snapshot.2)
            case .failure(let error):
                self?.workspaceOpening = false
                self?.pendingOpenFiles.removeAll()
                self?.errorMessage = AppLanguage.text("无法打开 WinLift 主文件夹：\(error.localizedDescription)",
                                                       "Could not open the WinLift folder: \(error.localizedDescription)")
            }
        }
    }

    private func finishOpening(settings: WorkspaceSettings, entries: [AppEntry], diagnostics: DiagnosticRun?) {
        if let savedLanguage = settings.language, language != savedLanguage { language = savedLanguage }
        runtimeID = settings.runtimeID
        customPath = settings.customPath
        bottle = settings.bottle
        autoLaunch = settings.autoLaunch
        automaticGraphics = settings.automaticGraphics ?? true
        steamAdaptiveDPI = settings.steamAdaptiveDPI
        libraryScanMode = settings.libraryScanMode ?? .quick
        scanFolders = settings.scanFolders ?? []
        removedDiscoveries = settings.removedDiscoveries ?? []
        self.entries = entries
        refreshRuntimes()
        workspaceReady = true
        workspaceOpening = false
        applicationDiagnostics = diagnostics
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + .seconds(30), repeating: .seconds(3600), leeway: .seconds(60))
        timer.setEventHandler { [store] in store.cleanExpiredDiagnostics() }
        diagnosticMaintenance = timer
        timer.resume()
        let files = pendingOpenFiles
        pendingOpenFiles.removeAll()
        if !files.isEmpty { importFiles(files) }
        refreshVisibleLibrary()
    }

    var runtime: WineRuntime? { runtimes.first { $0.id == runtimeID } }
    var engineVersion: String { detectedEngineVersion ?? AppLanguage.text("尚未检测", "Version unchecked") }
    var runningCount: Int { states.values.filter(\.active).count }
    var configurationReady: Bool { runtime != nil && (runtime?.kind != .crossOver || !bottle.isEmpty) }
    var adaptiveAvailable: Bool { runtime.flatMap { RuntimeDiscovery.adaptiveLayer(for: $0) } != nil }
    var lowLatencyAvailable: Bool { runtime.map(RuntimeDiscovery.isBundledWine) == true }
    var activeEngineKey: String? { runtime.map(WorkspacePaths.engineKey) }
    var bundledEngineKey: String? { runtimes.first(where: RuntimeDiscovery.isBundledWine).map(WorkspacePaths.engineKey) }
    var filteredEntries: [AppEntry] {
        entries.filter { entry in
            (section == .running ? states[entry.id]?.active == true : libraryFilter.includes(entry)) &&
            (search.isEmpty || entry.name.localizedCaseInsensitiveContains(search) || entry.libraryPath.localizedCaseInsensitiveContains(search))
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

    func chooseFiles() { chooseFiles(includingFolder: false) }

    func chooseGameFolder() { chooseFiles(includingFolder: true) }

    private func chooseFiles(includingFolder: Bool) {
        let panel = NSOpenPanel()
        panel.title = AppLanguage.text("添加 Windows 应用", "Add a Windows App")
        panel.message = includingFolder
            ? AppLanguage.text("选择游戏的主 EXE。它所在的整个文件夹会复制到 WinLift 的下载目录。",
                               "Choose the main EXE. WinLift copies its entire folder into Downloads.")
            : AppLanguage.text("选择安装器或独立的 EXE。带 DLL 和资源的游戏请使用「添加游戏文件夹」。",
                               "Choose an installer or standalone EXE. Use Add Game Folder for games with DLLs and assets.")
        panel.prompt = AppLanguage.text("添加", "Add")
        panel.allowedContentTypes = [.exe]
        panel.allowsMultipleSelection = !includingFolder
        if panel.runModal() == .OK { importFiles(panel.urls, includingFolder: includingFolder) }
    }

    func chooseRuntime() {
        let panel = NSOpenPanel()
        panel.title = AppLanguage.text("选择 Wine 可执行文件", "Select a Wine Executable")
        panel.message = AppLanguage.text("选择可信运行引擎中的 wine 或 wine64 文件。", "Choose wine or wine64 from a trusted runtime installation.")
        panel.prompt = AppLanguage.text("选择", "Select")
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            customPath = url.path
            refreshRuntimes()
            if let match = runtimes.first(where: { $0.executableURL.standardizedFileURL == url.standardizedFileURL }) {
                runtimeID = match.id
            }
        }
    }

    func chooseToolkit() {
        let panel = NSOpenPanel()
        panel.title = AppLanguage.text("选择 GPTK 运行环境", "Select a GPTK Runtime")
        panel.message = AppLanguage.text("选择已配置 D3DMetal 的 Wine 目录、Game Porting Toolkit.app 或 wine64。",
                                         "Choose a Wine folder, Game Porting Toolkit.app, or wine64 with D3DMetal installed.")
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let location = panel.url else { return }
        guard let executable = RuntimeDiscovery.toolkitExecutable(in: location) else {
            errorMessage = AppLanguage.text("该位置缺少 GPTK 的 Wine 或 D3DMetal。", "This location is missing GPTK's Wine or D3DMetal.")
            return
        }
        customPath = executable.path
        refreshRuntimes()
        runtimeID = executable.standardizedFileURL.path
    }

    func importFiles(_ urls: [URL], includingFolder: Bool = false) {
        if workspaceOpening, !includingFolder {
            pendingOpenFiles.append(contentsOf: urls)
            return
        }
        guard workspaceReady, !importing, !urls.isEmpty else { return }
        importing = true
        let library = store
        Task {
            var failures: [String] = []
            for url in urls {
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try library.importExecutable(url, includingFolder: includingFolder) }
                }.value
                switch result {
                case .success(var entry):
                    let key = library.discoveryKey(for: entry)
                    if removedDiscoveries.remove(key) != nil { persistSettings() }
                    if let index = entries.firstIndex(where: { $0.steamGame == nil && $0.executablePath == entry.executablePath }) {
                        entries[index].isHidden = nil
                        entry = entries[index]
                    } else if let source = entry.importedFrom,
                              let index = entries.firstIndex(where: {
                                  $0.steamGame == nil && $0.executablePath == source && states[$0.id]?.active != true
                              }) {
                        entries[index].executablePath = entry.executablePath
                        entries[index].importedFrom = source
                        entries[index].isHidden = nil
                        entry = entries[index]
                    } else {
                        entries.append(entry)
                    }
                    save()
                    if autoLaunch { launch(entry) }
                case .failure(let error):
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            importing = false
            if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
        }
    }

    func importSteamGames() {
        guard workspaceReady, !importing else { return }
        let known = entries.filter(\.isSteamClient)
        let existing = entries
        let automatic = automaticGraphics
        importing = true
        Task {
            let store = self.store
            let (found, uninstalled) = await Task.detached(priority: .utility) {
                let steam = LibraryDiscovery.installed(in: store, clients: known).filter { $0.librarySource == .steam }
                let uninstalled = SteamLibrary.confirmedUninstalledGames(known: existing, installed: steam, store: store)
                let entries = LibraryDiscovery.preparedEntries(steam, existing: existing, automaticGraphics: automatic, store: store)
                return (entries, uninstalled)
            }.value
            let added = await mergeDiscoveries(found, uninstalledSteamGames: uninstalled)
            importing = false
            if found.isEmpty {
                errorMessage = entries.contains(where: \.isSteamInstaller)
                    ? AppLanguage.text("请启动库中的 SteamSetup 并完成安装，然后再点「导入 Steam 游戏」。",
                                       "Launch SteamSetup from the library and finish installing, then choose Import Steam Games again.")
                    : AppLanguage.text("请先将 Windows 版 SteamSetup.exe 添加到 WinLift 并完成安装。",
                                       "Add the Windows SteamSetup.exe to WinLift and finish installing it first.")
                return
            }
            let games = found.filter { $0.steamGame != nil }
            appendLog(AppLanguage.text("Steam · 找到 \(games.count) 款已安装游戏，新增 \(added) 款", "Steam · Installed games found \(games.count) · Added \(added)"))
            let remainingIDs = Set(entries.map(\.id))
            if games.isEmpty, uninstalled.allSatisfy({ remainingIDs.contains($0.id) }) {
                errorMessage = AppLanguage.text("已经找到 Steam。请在 Steam 中安装一款游戏，再点「导入 Steam 游戏」。",
                                               "Steam was found. Install a game in Steam, then choose Import Steam Games.")
            }
        }
    }

    private var hasForegroundLibrary: Bool {
        NSApp.isActive && NSApp.windows.contains { $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized }
    }

    private var canScanAutomatically: Bool {
        guard workspaceReady, libraryScanMode != .off, hasForegroundLibrary else { return false }
        return !entries.contains { entry in
            switch states[entry.id] {
            case .preparing?, .initializing?: true
            case .running?, .stopping?: !entry.isSteamClient
            default: false
            }
        }
    }

    func setPreviewActive(_ active: Bool) {
        guard active != previewActive else { return }
        previewActive = active
        outputBuffer.setActive(active)
        if active { objectWillChange.send() }
    }

    func pauseLibraryScanning() {
        libraryRefreshTimer?.invalidate()
        libraryRefreshTimer = nil
        pendingFolderScan = false
        libraryScanTask?.cancel()
        scanningLibrary = false
    }

    func refreshVisibleLibrary(checkSteamUninstalls: Bool = false) {
        guard canScanAutomatically, let interval = libraryScanMode.automaticRefreshInterval,
              libraryScanTask == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let remaining = lastFolderScan.map { interval - (now - $0) } ?? 0
        if remaining <= 0 {
            refreshLibrary(includeFolders: true)
        } else if workspaceRefreshNeeded {
            refreshLibrary(includeFolders: false)
        } else if checkSteamUninstalls, entries.contains(where: { $0.steamGame != nil }) {
            let known = entries.filter { $0.steamGame != nil }
            let mode = libraryScanMode
            libraryScanTask = Task.detached(priority: .utility) { [weak self, store] in
                let uninstalled = SteamLibrary.confirmedUninstalledGames(known: known, installed: [], store: store)
                _ = await self?.applyLibraryScan([], mode: mode, uninstalledSteamGames: uninstalled)
                await self?.finishLibraryScan(retryWorkspace: false)
            }
        } else if libraryRefreshTimer == nil {
            let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] fired in
                MainActor.assumeIsolated {
                    guard let self, self.libraryRefreshTimer === fired else { return }
                    self.libraryRefreshTimer = nil
                    self.refreshVisibleLibrary()
                }
            }
            timer.tolerance = min(30, remaining * 0.1)
            libraryRefreshTimer = timer
            RunLoop.main.add(timer, forMode: .default)
        }
    }

    func chooseScanFolder() {
        guard libraryScanMode != .off else { return }
        let panel = NSOpenPanel()
        panel.title = AppLanguage.text("选择要自动扫描的文件夹", "Choose a Folder to Scan")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        scanFolders = Array(Set(scanFolders + panel.urls.map(\.path))).sorted()
        persistSettings()
        rescanLibrary()
    }

    func rescanLibrary() { refreshLibrary(includeFolders: true) }

    private func refreshLibrary(includeFolders: Bool) {
        let mode = libraryScanMode
        guard workspaceReady, mode != .off, hasForegroundLibrary else { return }
        if libraryScanTask != nil {
            pendingFolderScan = pendingFolderScan || includeFolders
            return
        }
        libraryRefreshTimer?.invalidate()
        libraryRefreshTimer = nil
        if includeFolders { lastFolderScan = ProcessInfo.processInfo.systemUptime }
        let refreshWorkspace = workspaceRefreshNeeded
        workspaceRefreshNeeded = false
        scanningLibrary = true
        let known = entries
        let extra = scanFolders
        let automatic = automaticGraphics
        libraryScanTask = Task.detached(priority: .background) { [weak self, store] in
            let uninstalled = SteamLibrary.confirmedUninstalledGames(known: known, installed: [], store: store)
            guard let current = await self?.applyLibraryScan([], mode: mode, uninstalledSteamGames: uninstalled),
                  !Task.isCancelled else {
                await self?.finishLibraryScan(retryWorkspace: refreshWorkspace)
                return
            }
            let workspace = LibraryDiscovery.scanWorkspace(store: store, mode: includeFolders ? mode : .quick, known: current)
            let matches = LibraryDiscovery.preparedEntries(workspace, existing: current, automaticGraphics: automatic, store: store)
            let existing = await self?.applyLibraryScan(matches, mode: mode)
            if includeFolders, !Task.isCancelled, let existing {
                let roots = extra.map { URL(fileURLWithPath: $0, isDirectory: true) } + LibraryDiscovery.folders(for: mode)
                let files = LibraryDiscovery.scanDisk(roots, store: store, known: existing)
                let external = LibraryDiscovery.preparedEntries(files, existing: existing, automaticGraphics: automatic, store: store)
                _ = await self?.applyLibraryScan(external, mode: mode)
            }
            await self?.finishLibraryScan(retryWorkspace: refreshWorkspace && existing == nil)
        }
    }

    private func applyLibraryScan(_ entries: [AppEntry], mode: LibraryScanMode,
                                  uninstalledSteamGames: [AppEntry] = []) async -> [AppEntry]? {
        guard !Task.isCancelled, libraryScanMode == mode, hasForegroundLibrary else { return nil }
        await mergeDiscoveries(entries, uninstalledSteamGames: uninstalledSteamGames)
        return self.entries
    }

    private func finishLibraryScan(retryWorkspace: Bool) {
        libraryScanTask = nil
        scanningLibrary = false
        workspaceRefreshNeeded = workspaceRefreshNeeded || retryWorkspace
        if pendingFolderScan {
            pendingFolderScan = false
            rescanLibrary()
        }
        refreshVisibleLibrary()
    }

    @discardableResult
    private func mergeDiscoveries(_ found: [AppEntry], uninstalledSteamGames: [AppEntry] = []) async -> Int {
        guard !found.isEmpty || !uninstalledSteamGames.isEmpty else { return 0 }
        let removed = await recycleSteamUninstalls(uninstalledSteamGames)
        let removedIDs = Set(removed.map(\.id))
        var result = entries.filter { !removedIDs.contains($0.id) }
        var indices: [String: Int] = [:]
        for (index, entry) in result.enumerated() {
            indices[store.discoveryKey(for: entry)] = index
            if let source = entry.importedFrom { indices[source] = index }
        }
        var added = 0
        var changedSteamGames: [String: AppEntry] = [:]
        for entry in removed { changedSteamGames[entry.executablePath] = entry }
        for entry in found {
            let key = store.discoveryKey(for: entry)
            guard !removedDiscoveries.contains(key) else { continue }
            let index = indices[key] ?? (entry.steamGame == nil ? indices[entry.executablePath] : nil)
            if let index {
                if let game = entry.steamGame { result[index].steamGame = game }
                if entry.steamGame != nil || entry.isSteamClient { result[index].architecture = entry.architecture }
                if let source = entry.source { result[index].source = source }
                if let bottleID = entry.wineBottleID { result[index].wineBottleID = bottleID }
            } else {
                indices[key] = result.count
                result.append(entry)
                added += 1
                if entry.steamGame != nil { changedSteamGames[entry.executablePath] = entry }
            }
        }
        if result != entries {
            do { try store.save(result) }
            catch {
                errorMessage = AppLanguage.text("保存应用库失败：\(error.localizedDescription)", "Could not save the app library (\(error.localizedDescription)).")
                return 0
            }
            entries = result
            for entry in removed { forgetEntryState(entry) }
            if !removed.isEmpty {
                appendLog(AppLanguage.text("Steam · 已清理 \(removed.count) 款卸载游戏的本机残留",
                                           "Steam · Cleaned up local data for \(removed.count) uninstalled games"))
            }
        }
        if let runtime, !changedSteamGames.isEmpty {
            Task {
                for game in changedSteamGames.values {
                    do { try await launcher.refreshSteamRules(for: game, runtime: runtime) }
                    catch { appendLog(error.localizedDescription) }
                }
            }
        }
        return added
    }

    private func recycleSteamUninstalls(_ candidates: [AppEntry]) async -> [AppEntry] {
        let uninstalled = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = entries.filter { entry in
            guard let previous = uninstalled[entry.id], states[entry.id]?.active != true,
                  benchmarkID != entry.id, steamMonitors[entry.id] == nil,
                  !cleaningSteamGames.contains(entry.id) else { return false }
            return previous.steamGame == entry.steamGame && previous.executablePath == entry.executablePath
        }
        guard !pending.isEmpty else { return [] }
        let ids = pending.map(\.id)
        cleaningSteamGames.formUnion(ids)
        defer { cleaningSteamGames.subtract(ids) }
        let (recycled, failures) = await Task.detached(priority: .utility) { [store] in
            var recycled: [AppEntry] = []
            var failures: [String] = []
            for entry in pending {
                do {
                    if try SteamLibrary.recycleUninstalledData(for: entry, store: store) { recycled.append(entry) }
                } catch { failures.append("\(entry.name) · \(error.localizedDescription)") }
            }
            return (recycled, failures)
        }.value
        for failure in failures {
            appendLog(AppLanguage.text("Steam 清理失败，下次扫描会重试 · \(failure)",
                                       "Steam cleanup failed and will retry on the next scan · \(failure)"))
        }
        return recycled.filter { previous in
            entries.contains { $0.id == previous.id && $0.steamGame == previous.steamGame && $0.executablePath == previous.executablePath }
        }
    }

    func launch(_ entry: AppEntry, steamCompatibilityMode: Bool = false) {
        guard workspaceReady, states[entry.id]?.active != true, !cleaningSteamGames.contains(entry.id) else { return }
        guard let runtime, configurationReady else {
            pendingLaunchIDs.insert(entry.id)
            showSettings = true
            return
        }
        if entry.steamGame != nil && !RuntimeDiscovery.isBundledWine(runtime) {
            errorMessage = AppLanguage.text("请在运行设置选择内置 Wine，然后启动 Steam 游戏。", "Select bundled Wine in Run Settings to launch Steam games.")
            return
        }
        pauseLibraryScanning()
        pendingLaunchIDs.remove(entry.id)
        performance.removeValue(forKey: entry.id)
        processIDs.removeValue(forKey: entry.id)
        states[entry.id] = .preparing
        appendLog(AppLanguage.text("\(entry.name) · 使用 \(runtime.name)\(runtime.kind == .crossOver ? " / " + bottle : "")", "\(entry.name) · Using \(runtime.name)\(runtime.kind == .crossOver ? " / " + bottle : "")"))
        let diagnostics = try? store.startDiagnosticRun(for: entry, runtime: runtime)
        runFolders[entry.id] = diagnostics?.directory
        do {
            let buffer = outputBuffer!
            if entry.steamGame != nil, steamMonitors[entry.id] == nil, adaptiveAvailable,
               SteamAdaptiveMonitor.shouldStart(for: entry, store: store) {
                steamMonitors[entry.id] = try SteamAdaptiveMonitor(entry: entry, runtime: runtime, store: store) { [weak self] in
                    Task { @MainActor in self?.steamMonitors.removeValue(forKey: entry.id) }
                } onFontClarity: { message in
                    diagnostics?.record(message)
                    buffer.submit("\(entry.name) · \(message)")
                } report: { [weak self] snapshot in
                    diagnostics?.record(snapshot)
                    Task { @MainActor in self?.performance[entry.id] = snapshot }
                }
            }
            var benchmarkEntry = entry
            if runtime.kind == .gamePortingToolkit {
                var settings = GameSettings()
                settings.queue = .engineDefault
                settings.launchArguments = entry.gameSettings?.launchArguments ?? ""
                benchmarkEntry.gameSettings = settings
                benchmarkEntry.lowInputLatency = false
                benchmarkEntry.adaptivePerformance = false
            }
            let profile = PerformanceConfiguration(entry: benchmarkEntry)
            let engine = WorkspacePaths.engineKey(for: runtime)
            try launcher.launch(entry: entry, runtime: runtime, crossOverBottle: runtime.kind == .crossOver ? bottle : nil,
                                steamCompatibilityMode: steamCompatibilityMode,
                                diagnostics: diagnostics,
                                onPerformance: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.performance[entry.id] = snapshot
                }
            }, onProcessStarted: { [weak self] pid in
                Task { @MainActor in
                    self?.processIDs[entry.id] = pid
                    self?.launchProfiles[entry.id] = (profile, engine, runtime)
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
            diagnostics?.record(error.localizedDescription + "\n")
            states[entry.id] = .launchFailed
            errorMessage = error.localizedDescription
            appendLog("\(entry.name) · \(error.localizedDescription)")
            refreshVisibleLibrary()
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
            states[entry.id] = .initializing
        case .running:
            states[entry.id] = entry.steamGame == nil ? .running : .handedToSteam
            if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[index].lastLaunchedAt = Date()
                save()
            }
            appendLog(AppLanguage.text("\(entry.name) · 已启动进程", "\(entry.name) · Process started"))
            if entry.isSteamClient { refreshVisibleLibrary() }
        case .output(let output): appendLog("\(entry.name) · \(output)")
        case .finished(let code):
            runningSteamRuntime.removeValue(forKey: entry.id)
            let success: AppRunState = entry.steamGame == nil ? .finished : .handedToSteam
            states[entry.id] = code == 0 ? success : .exited(code)
            if code != 0 { steamMonitors[entry.id]?.stop() }
            if entry.isSteamClient && code != 0 {
                errorMessage = AppLanguage.text("Steam 启动进程退出（\(code)）。可查看诊断，或退出 Steam 后右键卡片选择「兼容启动 Steam」。",
                                                "The Steam launcher exited (\(code)). Check Diagnostics, or quit Steam and choose Launch Steam in Compatibility Mode from its card.")
            }
            if entry.steamGame == nil && code == 0 { workspaceRefreshNeeded = true }
            appendLog(AppLanguage.text("\(entry.name) · 进程结束（\(code)）", "\(entry.name) · Process exited (\(code))"))
            refreshVisibleLibrary()
        case .steamRestarting:
            runningSteamRuntime.removeValue(forKey: entry.id)
            states[entry.id] = .handedToSteam
            workspaceRefreshNeeded = true
            appendLog(AppLanguage.text("Steam 更新完成，正在重启", "Steam finished updating and is relaunching"))
            refreshVisibleLibrary()
        case .stopped:
            runningSteamRuntime.removeValue(forKey: entry.id)
            states[entry.id] = .stopped
            appendLog(AppLanguage.text("\(entry.name) · 已停止启动进程；请确认程序窗口已退出", "\(entry.name) · Launch process stopped. Check whether the app window is still open."))
            refreshVisibleLibrary()
        case .failed(let message):
            runningSteamRuntime.removeValue(forKey: entry.id)
            steamMonitors[entry.id]?.stop()
            states[entry.id] = .launchFailed
            appendLog("\(entry.name) · \(message)")
            errorMessage = message
            refreshVisibleLibrary()
        }
    }

    func stop(_ entry: AppEntry) {
        states[entry.id] = .stopping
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
                appendLog(AppLanguage.text("\(entry.name) · 已发送显示窗口的请求", "\(entry.name) · Requested that the Steam window open"))
            } catch {
                appendLog(AppLanguage.text("\(entry.name) · 显示窗口失败：\(error.localizedDescription)", "\(entry.name) · Could not open the window (\(error.localizedDescription))"))
                errorMessage = AppLanguage.text("显示 Steam 窗口失败：\(error.localizedDescription)", "Could not open the Steam window (\(error.localizedDescription)).")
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
        } catch { errorMessage = AppLanguage.text("读取基准记录失败：\(error.localizedDescription)", "Could not load benchmark history (\(error.localizedDescription)).") }
    }

    func updatePerformance(_ entry: AppEntry, settings: GameSettings, lowLatency: Bool, adaptive: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].gameSettings = settings
        entries[index].lowInputLatency = lowLatency
        entries[index].adaptivePerformance = adaptive
        saveSettings(for: entries[index])
    }

    func benchmark(_ entry: AppEntry, scene: String, condition: CacheCondition, seconds: Int, input: Double?) {
        guard benchmarkTask == nil, !cleaningSteamGames.contains(entry.id) else { return }
        guard let (configuration, engine, runtime) = launchProfiles[entry.id] else {
            errorMessage = AppLanguage.text("请先用 WinLift 启动这个游戏，再开始记录基准。", "Launch this game through WinLift before recording a benchmark.")
            return
        }
        let pid = entry.steamGame == nil ? processIDs[entry.id] : nil
        let store = self.store
        let runFolder = runFolders[entry.id]
        let raw = runFolder?.appendingPathComponent("frames.log") ?? store.frameCaptureURL(for: entry.id)
        benchmarkID = entry.id
        benchmarkStatus = .countdown
        benchmarkTask = Task {
            defer { benchmarkTask = nil; benchmarkID = nil }
            do {
                let target = try await Task.detached(priority: .utility) {
                    try MetalBenchmark.gamePID(entry: entry, store: store, launchedPID: pid, runtime: runtime)
                }.value
                try await Task.sleep(nanoseconds: UInt64(3) * 1_000_000_000)
                if runFolder == nil || !FileManager.default.fileExists(atPath: raw.path) {
                    try VulkanFrameCapture.start(at: raw)
                }
                defer { if runFolder == nil { try? FileManager.default.removeItem(at: raw) } }
                let start = Date()
                benchmarkStatus = .recording(seconds)
                try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                let end = Date()
                benchmarkStatus = .calculating
                // The system publishes completed timing intervals asynchronously.
                try await Task.sleep(nanoseconds: UInt64(2) * 1_000_000_000)
                let metrics = try await Task.detached(priority: .utility) {
                    var metrics = try MetalBenchmark.capture(pid: target, from: start, to: end)
                    metrics.addFrameIntervals(VulkanFrameCapture.frames(at: raw, pid: target, from: start, to: end))
                    return metrics
                }.value
                try Task.checkCancellation()
                let engineName = runtime.kind == .gamePortingToolkit ? "GPTK / D3DMetal" : runtime.name
                let run = BenchmarkRun(scene: scene, condition: condition, engine: engine, engineName: engineName, engineKind: runtime.kind,
                                       configuration: configuration,
                                       duration: seconds, inputMilliseconds: input, metrics: metrics)
                benchmarkHistory[entry.id] = try store.appendBenchmark(run, for: entry.id)
                if let runFolder {
                    let file = runFolder.appendingPathComponent("benchmark-\(run.id.uuidString).json")
                    try? JSONEncoder().encode(run).write(to: file, options: .atomic)
                }
                benchmarkStatus = .saved
            } catch is CancellationError {
                benchmarkStatus = .canceled
            } catch {
                benchmarkStatus = .failed(error.localizedDescription)
                appendLog(AppLanguage.text("\(entry.name) · 基准采集失败：\(error.localizedDescription)", "\(entry.name) · Benchmark recording failed (\(error.localizedDescription))"))
            }
        }
    }

    func stopBenchmark() { benchmarkTask?.cancel() }

    func setHidden(_ hidden: Bool, for entry: AppEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].isHidden = hidden ? true : nil
        save()
    }

    func remove(_ entry: AppEntry) {
        guard states[entry.id]?.active != true, !cleaningSteamGames.contains(entry.id) else { return }
        removedDiscoveries.insert(store.discoveryKey(for: entry))
        if let source = entry.importedFrom { removedDiscoveries.insert(source) }
        persistSettings()
        entries.removeAll { $0.id == entry.id }
        forgetEntryState(entry)
        saveSettings(for: entry)
    }

    private func forgetEntryState(_ entry: AppEntry) {
        pendingLaunchIDs.remove(entry.id)
        states.removeValue(forKey: entry.id)
        performance.removeValue(forKey: entry.id)
        steamMonitors.removeValue(forKey: entry.id)?.stop()
        processIDs.removeValue(forKey: entry.id)
        launchProfiles.removeValue(forKey: entry.id)
        runFolders.removeValue(forKey: entry.id)
        benchmarkHistory.removeValue(forKey: entry.id)
        if shownPerformanceID == entry.id { shownPerformanceID = nil }
    }

    func probeRuntime() {
        guard let runtime, !probing else { return }
        probing = true
        Task {
            do {
                let version = try await RuntimeProbe.check(runtime)
                if runtimeID == runtime.id { detectedEngineVersion = version }
            } catch {
                if runtimeID == runtime.id { detectedEngineVersion = error.localizedDescription }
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
            if !NSWorkspace.shared.open(url) { errorMessage = AppLanguage.text("Finder 无法打开该文件夹。", "Finder could not open the folder.") }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openGameData(_ entry: AppEntry) {
        let bottle = store.initializedBottle(for: entry) ?? store.bottleURL(for: entry.id, name: entry.name)
        openFolder(bottle)
    }

    func requestTermination() -> Bool {
        guard runningCount > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = AppLanguage.text("退出轻启？", "Quit WinLift?")
        alert.informativeText = AppLanguage.text("仍有 \(runningCount) 个启动进程。直接退出后，Windows 程序可能继续运行；停止启动进程也不保证关闭所有窗口，请先保存文件。", "Launch processes still running: \(runningCount). Save your work in Windows apps before quitting WinLift. Some apps may stay open.")
        alert.addButton(withTitle: AppLanguage.text("取消", "Cancel"))
        alert.addButton(withTitle: AppLanguage.text("直接退出", "Quit"))
        alert.addButton(withTitle: AppLanguage.text("停止启动进程并退出", "Stop Launch Processes and Quit"))
        switch alert.runModal() {
        case .alertSecondButtonReturn: return true
        case .alertThirdButtonReturn: launcher.stopAll(); return true
        default: return false
        }
    }

    private func save() {
        do { try store.save(entries) }
        catch { errorMessage = AppLanguage.text("保存应用库失败：\(error.localizedDescription)", "Could not save the app library (\(error.localizedDescription)).") }
    }

    private func persistSettings() {
        guard workspaceReady else { return }
        var settings = WorkspaceSettings()
        settings.language = language
        settings.runtimeID = runtimeID
        settings.customPath = customPath
        settings.bottle = bottle
        settings.autoLaunch = autoLaunch
        settings.automaticGraphics = automaticGraphics
        settings.steamAdaptiveDPI = steamAdaptiveDPI
        settings.libraryScanMode = libraryScanMode
        settings.scanFolders = scanFolders.isEmpty ? nil : scanFolders
        settings.removedDiscoveries = removedDiscoveries.isEmpty ? nil : removedDiscoveries
        do { try store.saveSettings(settings) }
        catch { errorMessage = error.localizedDescription }
    }

    private func saveSettings(for entry: AppEntry) {
        do { try store.save(entries) }
        catch {
            errorMessage = AppLanguage.text("保存游戏设置失败：\(error.localizedDescription)", "Could not save game settings (\(error.localizedDescription)).")
            return
        }
        if entry.steamGame != nil, let runtime {
            Task {
                do { try await launcher.refreshSteamRules(for: entry, runtime: runtime) }
                catch { errorMessage = AppLanguage.text("更新 Steam 图形规则失败：\(error.localizedDescription)", "Could not refresh Steam graphics rules (\(error.localizedDescription)).") }
            }
        }
    }

    private func appendLog(_ message: String, archive: Bool = true) {
        let stamp = logClock.string(from: Date())
        if archive { applicationDiagnostics?.record("[\(stamp)] \(message)\n") }
        let lines = message.split(separator: "\n", omittingEmptySubsequences: true)
        logs.append(contentsOf: lines.suffix(400).map { "[\(stamp)] \($0.prefix(2048))" })
        if logs.count > 400 { logs.removeFirst(logs.count - 400) }
    }
}

/// Batch diagnostics independently of frame rendering. A noisy EXE cannot queue
/// an unbounded number of UI updates or retain unbounded output in memory.
private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var scheduled = false
    private var active = true
    private let deliver: @MainActor @Sendable (String) -> Void

    init(deliver: @escaping @MainActor @Sendable (String) -> Void) { self.deliver = deliver }

    func setActive(_ value: Bool) {
        lock.lock()
        active = value
        scheduleIfNeeded()
        lock.unlock()
    }

    func submit(_ output: String) {
        lock.lock()
        // Retain the newest bytes without walking all previous Unicode text
        // for every pipe write. This limit applies to the preview only.
        let limit = 16 * 1024
        if output.utf8.count >= limit {
            pending = Data(output.utf8.suffix(limit))
        } else {
            if pending.count + output.utf8.count > limit {
                pending.removeFirst(pending.count + output.utf8.count - limit)
            }
            pending.append(contentsOf: output.utf8)
        }
        scheduleIfNeeded()
        lock.unlock()
    }

    // Called under the lock. No periodic flush while another app is active.
    private func scheduleIfNeeded() {
        guard active, !pending.isEmpty, !scheduled else { return }
        scheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) { [self] in
            lock.lock()
            scheduled = false
            guard active else { lock.unlock(); return }
            let bytes = pending
            pending = Data()
            lock.unlock()
            let text = String(decoding: bytes.drop(while: { $0 & 0xc0 == 0x80 }), as: UTF8.self)
            Task { @MainActor [deliver] in deliver(text) }
        }
    }
}
