import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WinLiftCore

private extension LibraryScanMode {
    var title: String {
        switch self {
        case .quick: AppLanguage.text("快速扫描", "Quick Scan")
        case .full: AppLanguage.text("全盘扫描", "Full Disk Scan")
        case .off: AppLanguage.text("关闭", "Off")
        }
    }

    var detail: String {
        switch self {
        case .quick:
            AppLanguage.text("在前台约每 10 分钟检查下载、常用游戏位置和你添加的文件夹。",
                             "Checks Downloads, common game locations, and added folders about every 10 minutes while in front.")
        case .full:
            AppLanguage.text("在前台约每 30 分钟检查本机和外接磁盘上的可读位置。",
                             "Checks readable locations on local and external disks about every 30 minutes while in front.")
        case .off:
            AppLanguage.text("自动扫描已关闭。仍可手动添加 EXE 或导入 Steam 游戏。",
                             "Automatic scanning is off. You can still add EXEs or import Steam games manually.")
        }
    }
}

enum Theme {
    static let background = Color(red: 0.073, green: 0.083, blue: 0.101)
    static let panel = Color(red: 0.092, green: 0.105, blue: 0.127)
    static let card = Color(red: 0.125, green: 0.140, blue: 0.165)
    static let accent = Color(red: 1, green: 0.58, blue: 0.38)
    static let muted = Color(red: 0.69, green: 0.73, blue: 0.78)
    static let line = Color.white.opacity(0.095)
}

@MainActor
struct MainView: View {
    @ObservedObject var model: AppModel
    // Keep the drop highlight compatible with Command Line Tools without SwiftUI macros.
    private var dropTargetState = State(wrappedValue: false)

    init(model: AppModel) {
        self.model = model
    }

    private var dropTargeted: Bool { dropTargetState.wrappedValue }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Theme.line).frame(width: 1)
            VStack(spacing: 0) {
                header
                if model.section == .diagnostics { diagnostics }
                else { library }
                if model.section == .all { dropBar }
            }
        }
        .background(Theme.background)
        .accentColor(Theme.accent)
        .sheet(isPresented: $model.showSettings, onDismiss: model.resumePendingLaunches) { EngineSettingsView(model: model) }
        .sheet(isPresented: Binding(get: { model.shownPerformanceID != nil },
                                   set: { if !$0 { model.shownPerformanceID = nil } })) {
            if let id = model.shownPerformanceID, let entry = model.entries.first(where: { $0.id == id }) {
                GamePerformanceView(model: model, entry: entry)
            }
        }
        .alert(isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Alert(title: Text(AppLanguage.text("需要处理", "Attention Required")), message: Text(model.errorMessage ?? ""),
                  primaryButton: .default(Text(AppLanguage.text("知道了", "OK"))),
                  secondaryButton: .default(Text(AppLanguage.text("查看诊断", "View Diagnostics"))) { model.section = .diagnostics })
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: dropTargetState.projectedValue, perform: acceptDrop)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.forward.square.fill")
                    .font(.system(size: 24, weight: .medium)).foregroundColor(Theme.accent)
                Text("WinLift").font(.system(size: 21, weight: .semibold))
            }.padding(.top, 34).padding(.bottom, 28).padding(.horizontal, 23)

            ForEach(LibrarySection.allCases) { section in
                Button { model.section = section } label: {
                    HStack(spacing: 11) {
                        Image(systemName: section.symbol).font(.system(size: 15)).frame(width: 19)
                        Text(section.title).font(.system(size: 14, weight: .medium))
                        Spacer()
                        if section == .running && model.runningCount > 0 {
                            Text("\(model.runningCount)").font(.system(size: 12)).stableDigits()
                        }
                    }
                    .foregroundColor(model.section == section ? Theme.accent : Color.secondary)
                    .padding(.horizontal, 13).padding(.vertical, 11)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(model.section == section ? Theme.accent.opacity(0.10) : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }.buttonStyle(PlainButtonStyle()).padding(.horizontal, 12).padding(.bottom, 4)
            }
            Spacer()
            Button { model.openFolder(model.store.root) } label: {
                Label(AppLanguage.text("WinLift 主文件夹", "WinLift Folder"), systemImage: "folder")
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }.buttonStyle(PlainButtonStyle()).padding(.horizontal, 12).padding(.bottom, 6)
            Rectangle().fill(Theme.line).frame(height: 1)
            Button { model.refreshRuntimes(); model.showSettings = true } label: {
                HStack(spacing: 9) {
                    Circle().fill(model.runtime == nil ? Theme.accent : Color.green).frame(width: 6, height: 6)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AppLanguage.text("运行设置", "Run Settings")).font(.system(size: 13, weight: .medium))
                        if let runtime = model.runtime {
                            Text(model.lowLatencyAvailable ? AppLanguage.text("内置 Wine", "Bundled Wine") : runtime.name)
                                .font(.system(size: 12)).foregroundColor(Theme.muted).lineLimit(1).help(runtime.name)
                        }
                    }
                    Spacer()
                    Image(systemName: "slider.horizontal.3").font(.system(size: 12)).foregroundColor(Theme.muted)
                }
                .padding(20)
                .contentShape(Rectangle())
            }.buttonStyle(PlainButtonStyle()).disabled(model.workspaceOpening)
        }
        .frame(width: 194).background(Theme.panel)
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 5) {
                Text(model.section.title).font(.system(size: 26, weight: .semibold))
                if model.section == .all && !model.workspaceOpening {
                    Text(AppLanguage.text("\(model.entries.count) 个应用", "\(model.entries.count) apps"))
                        .font(.system(size: 13)).foregroundColor(Theme.muted)
                }
            }
            Spacer()
            if model.section != .diagnostics {
                Button(AppLanguage.text("导入 Steam 游戏", "Import Steam Games"), action: model.importSteamGames)
                    .disabled(model.importing || model.workspaceOpening)
                Menu {
                    Picker(AppLanguage.text("自动搜索应用", "Automatically Find Apps"), selection: $model.libraryScanMode) {
                        ForEach(LibraryScanMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Divider()
                    Button(AppLanguage.text("立即扫描", "Scan Now"), action: model.rescanLibrary)
                        .disabled(model.libraryScanMode == .off)
                    Button(AppLanguage.text("添加扫描文件夹…", "Add Scan Folder…"), action: model.chooseScanFolder)
                        .disabled(model.libraryScanMode == .off)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .accessibilityLabel(AppLanguage.text("扫描应用", "Scan Apps"))
                }
                .menuStyle(BorderedButtonMenuStyle())
                .fixedSize()
                .help(AppLanguage.text("扫描应用", "Scan Apps"))
                .disabled(model.workspaceOpening)
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundColor(Theme.muted)
                    let title = AppLanguage.text("搜索应用", "Search apps")
                    TextField(title, text: $model.search)
                        .textFieldStyle(.plain)
                }.font(.system(size: 13)).padding(9).frame(width: 145)
                    .background(Theme.panel).clipShape(RoundedRectangle(cornerRadius: 8))
                Button(action: model.chooseFiles) {
                    Image(systemName: "plus").font(.system(size: 13, weight: .semibold))
                        .frame(minWidth: 24, minHeight: 24)
                        .contentShape(Rectangle())
                }
                    .buttonStyle(BorderedButtonStyle()).help(AppLanguage.text("添加 EXE（⌘O）", "Add EXE (⌘O)"))
            }
        }.padding(.horizontal, 30).padding(.top, 34).padding(.bottom, 24)
    }

    private var library: some View {
        VStack(spacing: 0) {
            if model.workspaceOpening {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(AppLanguage.text("正在打开应用库", "Opening Library"))
                        .font(.system(size: 14)).foregroundColor(Theme.muted)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                libraryContents
            }
        }
    }

    private var libraryContents: some View {
        VStack(spacing: 0) {
            let visibleEntries = model.filteredEntries
            if model.section == .all {
                HStack(spacing: 8) {
                    Picker(AppLanguage.text("应用分类", "App Category"), selection: $model.libraryFilter) {
                        ForEach(LibraryFilter.allCases) { filter in Text(filter.title).tag(filter) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    if model.scanningLibrary {
                        ProgressView().controlSize(.mini)
                        Text(AppLanguage.text("正在扫描应用", "Scanning for apps")).foregroundColor(Theme.muted)
                    }
                }.font(.system(size: 12)).padding(.horizontal, 30)
            }

            if visibleEntries.isEmpty {
                Spacer()
                VStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 15).fill(Theme.accent.opacity(0.09)).frame(width: 58, height: 58)
                        Image(systemName: model.section == .running ? "play.rectangle" : "arrow.down.app")
                            .font(.system(size: 24, weight: .medium)).foregroundColor(Theme.accent)
                    }.padding(.bottom, 5)
                    Text(emptyTitle).font(.system(size: 22, weight: .medium))
                    Text(emptyDetail).font(.system(size: 13)).foregroundColor(Theme.muted)
                        .multilineTextAlignment(.center).lineSpacing(6)
                    if model.entries.isEmpty {
                        Button(AppLanguage.text("选择 EXE 文件", "Choose EXE"), action: model.chooseFiles).primaryAction().padding(.top, 8)
                    }
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: model.language == .english ? 245 : 220), spacing: 16)], spacing: 16) {
                        ForEach(visibleEntries) { entry in ApplicationCard(entry: entry, model: model) }
                    }.padding(30)
                }
            }
        }
    }

    private var emptyTitle: String {
        if !model.search.isEmpty { return AppLanguage.text("没有匹配的应用", "No Matching Apps") }
        if model.section == .running { return AppLanguage.text("没有正在运行的应用", "No Apps Running") }
        return model.configurationReady && model.autoLaunch ? AppLanguage.text("拖入 EXE 即可运行", "Drop an EXE to Run It") : AppLanguage.text("添加 Windows 应用", "Add a Windows App")
    }

    private var emptyDetail: String {
        if !model.search.isEmpty { return AppLanguage.text("换个关键词试试。", "Try a different search.") }
        if model.section == .running { return AppLanguage.text("启动的应用会显示在这里。", "Running apps appear here.") }
        if model.libraryFilter == .hidden { return AppLanguage.text("右键点击卡片可隐藏应用。", "Right-click a card to hide an app.") }
        if model.libraryScanMode == .off {
            return AppLanguage.text("自动搜索已关闭。可以拖入 EXE 或手动导入 Steam 游戏。",
                                    "Automatic search is off. Drop an EXE or import Steam games manually.")
        }
        if model.libraryFilter == .steam { return AppLanguage.text("完成 SteamSetup 安装后，客户端和已安装的游戏会自动出现。",
                                                                    "Steam and its installed games appear after SteamSetup finishes.") }
        if model.libraryFilter != .all { return AppLanguage.text("此分类暂无应用。", "No apps in this category yet.") }
        if model.configurationReady && model.runtime?.kind == .wine && model.autoLaunch {
            return AppLanguage.text("WinLift 会在首次运行这个程序时自动准备 Windows 环境。", "WinLift prepares a Windows environment the first time you run this app.")
        }
        return AppLanguage.text("也可以点击下方按钮选择 EXE 文件。", "Choose an EXE with the button below.")
    }

    private var dropBar: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.down.to.line.compact").font(.system(size: 22, weight: .light)).foregroundColor(Theme.accent)
            VStack(alignment: .leading, spacing: 5) {
                Text(dropTargeted ? AppLanguage.text("松开即可添加", "Release to Add") : AppLanguage.text("拖入 .exe 文件", "Drop an .exe File"))
                    .font(.system(size: 13, weight: .medium))
                if model.importing {
                    Text(AppLanguage.text("正在导入应用…", "Importing apps…"))
                        .font(.system(size: 12)).foregroundColor(Theme.muted)
                }
            }
            Spacer()
            Toggle(AppLanguage.text("添加后运行", "Run After Adding"), isOn: $model.autoLaunch)
                .toggleStyle(.switch).controlSize(.small).font(.system(size: 12)).disabled(model.workspaceOpening)
        }
        .padding(.horizontal, 15).padding(.vertical, 11)
        .background(dropTargeted ? Theme.accent.opacity(0.10) : Theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(dropTargeted ? Theme.accent : Theme.line, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        .padding(.horizontal, 30).padding(.bottom, 24)
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label(AppLanguage.text("实时预览 · 最近 400 行", "Live Preview · Last 400 Lines"), systemImage: "terminal").foregroundColor(Theme.muted)
                Spacer()
                Button(AppLanguage.text("打开日志文件夹", "Open Logs Folder")) { model.openFolder(model.store.logsDirectory) }
                Button(AppLanguage.text("复制预览", "Copy Preview"), action: model.copyLogs).disabled(model.logs.isEmpty)
                Button(AppLanguage.text("清空预览", "Clear Preview")) { model.logs.removeAll() }.disabled(model.logs.isEmpty)
            }.font(.system(size: 11))
            ScrollView {
                Text(model.logs.isEmpty ? AppLanguage.text("尚无运行日志。添加并启动一个 EXE 后，日志会出现在这里。", "Launch an EXE to see its logs here.") : model.logs.joined(separator: "\n"))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(Theme.muted).selectableText()
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(16)
            }.background(Theme.panel).clipShape(RoundedRectangle(cornerRadius: 10))
            Text(AppLanguage.text("完整日志保存在 Logs。WinLift 会自动清理超过 30 天的诊断记录。",
                                  "Full logs are saved in Logs. WinLift automatically removes diagnostics older than 30 days."))
                .font(.system(size: 10)).foregroundColor(Theme.muted)
        }.padding(.horizontal, 30).padding(.bottom, 22)
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { value, _ in
                let url: URL?
                if let data = value as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                else if let fileURL = value as? URL { url = fileURL }
                else if let string = value as? String { url = URL(string: string) }
                else { url = nil }
                if let url { Task { @MainActor in model.importFiles([url]) } }
            }
        }
        return true
    }
}

@MainActor
private struct ApplicationCard: View {
    let entry: AppEntry
    @ObservedObject var model: AppModel
    private var state: AppRunState? { model.states[entry.id] }
    private var title: String { entry.isSteamClient ? "Steam" : entry.name }
    private var symbol: String {
        switch entry.librarySource {
        case .steam: entry.isSteamInstaller ? "arrow.down.to.line" : "gamecontroller"
        case .epic: "shippingbox"
        case .standalone: "app"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium)).foregroundColor(Theme.accent)
                    .frame(width: 37, height: 37)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Theme.accent.opacity(0.10)))
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(1).help(title)
                    Text(entry.steamGame.map { "Steam · \($0.appID)" } ?? entry.architecture.displayName)
                        .font(.system(size: 12)).foregroundColor(Theme.muted).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            Text(entry.libraryPath).font(.system(size: 12)).foregroundColor(Theme.muted)
                .lineLimit(1).truncationMode(.middle).help(entry.libraryPath)

            if let sample = model.performance[entry.id] {
                let limit = sample.frameLimit.map { AppLanguage.text(" · 上限 \($0)", " · Cap \($0)") } ?? ""
                Text("\(sample.framesPerSecond, specifier: "%.0f") FPS · P95 \(sample.p95Milliseconds, specifier: "%.1f") ms\(limit)")
                    .font(.system(size: 12)).stableDigits().foregroundColor(Theme.muted).help(pacingStatus(sample.phase))
            } else if (entry.adaptivePerformance == true || entry.gameSettings?.vulkanTiming == true),
                      state?.active == true {
                Text(AppLanguage.text("等待 Vulkan 帧数据", "Waiting for Vulkan Frames"))
                    .font(.system(size: 12)).foregroundColor(Theme.muted)
            }

            HStack {
                if let state {
                    HStack(spacing: 5) {
                        Circle().fill(state.failed ? Theme.accent : state.active ? Color.green : Theme.muted).frame(width: 6, height: 6)
                        Text(state.label).lineLimit(1)
                    }.font(.system(size: 12)).foregroundColor(Theme.muted)
                }
                Spacer(minLength: 4)
                Button(AppLanguage.text("性能", "Performance")) { model.showPerformance(entry) }
                    .buttonStyle(BorderedButtonStyle())
                if state?.active == true {
                    if model.canShowSteamWindow(entry) {
                        Button { model.showSteamWindow(entry) } label: {
                            Image(systemName: "macwindow").font(.system(size: 10)).padding(3)
                        }
                        .buttonStyle(BorderedButtonStyle())
                        .accessibilityLabel(AppLanguage.text("显示 Steam", "Show Steam"))
                        .help(AppLanguage.text("显示 Steam", "Show Steam"))
                    }
                    Button { model.stop(entry) } label: { Image(systemName: "stop.fill").font(.system(size: 10)).padding(3) }
                        .buttonStyle(BorderedButtonStyle())
                        .help(AppLanguage.text("停止启动进程；部分子进程可能需要在应用中退出", "Stop the launcher process. Some child processes may need to be closed in the app."))
                } else {
                    Button(AppLanguage.text("启动", "Launch")) { model.launch(entry) }
                        .primaryAction()
                }
            }.font(.system(size: 12, weight: .medium))
        }.padding(15).background(Theme.card).clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
            .contextMenu {
                if entry.isSteamClient && model.lowLatencyAvailable {
                    Button(AppLanguage.text("兼容启动 Steam", "Launch Steam in Compatibility Mode")) {
                        model.launch(entry, steamCompatibilityMode: true)
                    }.disabled(state?.active == true)
                    Divider()
                }
                if model.lowLatencyAvailable {
                    Toggle(AppLanguage.text("低输入延迟", "Low Input Latency"), isOn: Binding(
                        get: { entry.lowInputLatency == true },
                        set: { model.setLowInputLatency($0, for: entry) }
                    )).disabled(state?.active == true)
                }
                if model.adaptiveAvailable {
                    Toggle(AppLanguage.text("Vulkan 自动调度", "Vulkan Adaptive Pacing"), isOn: Binding(
                        get: { entry.adaptivePerformance == true },
                        set: { model.setAdaptivePerformance($0, for: entry) }
                    )).disabled(state?.active == true)
                }
                if model.lowLatencyAvailable || model.adaptiveAvailable { Divider() }
                Button(entry.isHidden == true ? AppLanguage.text("取消隐藏", "Unhide") : AppLanguage.text("隐藏", "Hide")) {
                    model.setHidden(entry.isHidden != true, for: entry)
                }
                Button(AppLanguage.text("复制路径", "Copy Path")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.libraryPath, forType: .string)
                }
                Button(AppLanguage.text("打开游戏数据", "Open Game Data")) { model.openGameData(entry) }
                Button(AppLanguage.text("在 Finder 中显示", "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.libraryPath)])
                }
                Button(AppLanguage.text("从启动栏移除", "Remove from App Library")) { model.remove(entry) }.disabled(state?.active == true)
            }
    }

    private func pacingStatus(_ phase: PerformanceSnapshot.Phase) -> String {
        switch phase {
        case .measuring: AppLanguage.text("测量帧间隔", "Measuring Frame Intervals")
        case .testing: AppLanguage.text("正在比较新上限", "Testing a New Frame Cap")
        case .tuned: AppLanguage.text("已验证并保存", "Verified and Saved")
        case .reverted: AppLanguage.text("已恢复原设置", "Previous Settings Restored")
        case .belowTarget: AppLanguage.text("低于目标 · 轻量监测", "Below Target · Light Monitoring")
        case .lowLatency: AppLanguage.text("低延迟 · 仅监测帧时间", "Low Latency · Frame Timing Only")
        case .monitoring: AppLanguage.text("仅监测帧时间", "Frame Timing Only")
        }
    }
}

@MainActor
private struct EngineSettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(AppLanguage.text("运行设置", "Run Settings")).font(.system(size: 23, weight: .semibold))
                Spacer()
                if !model.pendingLaunchIDs.isEmpty {
                    Button(AppLanguage.text("仅添加", "Add Only")) { model.pendingLaunchIDs.removeAll(); presentationMode.wrappedValue.dismiss() }
                }
                Button(!model.pendingLaunchIDs.isEmpty && model.configurationReady ? AppLanguage.text("完成并启动", "Done and Launch") : AppLanguage.text("完成", "Done")) { presentationMode.wrappedValue.dismiss() }
                    .keyboardShortcut(.defaultAction)
            }.padding(26)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Picker(AppLanguage.text("界面语言", "Interface Language"), selection: $model.language) {
                        ForEach(AppLanguage.allCases, id: \.self) { Text($0.name).tag($0) }
                    }.pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 8) {
                        Label(AppLanguage.text("自动搜索应用", "Automatically Find Apps"), systemImage: "magnifyingglass").font(.headline)
                        Picker(AppLanguage.text("自动搜索应用", "Automatically Find Apps"), selection: $model.libraryScanMode) {
                            ForEach(LibraryScanMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Text(model.libraryScanMode.detail).font(.system(size: 12)).foregroundColor(Theme.muted)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Label(AppLanguage.text("运行引擎", "Runtime Engine"), systemImage: "shippingbox").font(.headline)
                        if model.runtimes.isEmpty {
                            Text(AppLanguage.text("未检测到运行引擎。请选择已有的 Wine 可执行文件。", "Select an installed Wine executable to set up an engine."))
                                .font(.system(size: 12)).foregroundColor(Theme.muted)
                        } else {
                            Picker(AppLanguage.text("使用", "Engine"), selection: $model.runtimeID) {
                                ForEach(model.runtimes) { runtime in Text(runtime.name).tag(runtime.id) }
                            }
                            if let runtime = model.runtime {
                                Text(runtime.executableURL.path).font(.system(size: 12))
                                    .foregroundColor(Theme.muted).selectableText()
                            }
                        }
                        HStack {
                            Button(AppLanguage.text("选择 Wine…", "Choose Wine…"), action: model.chooseRuntime)
                            Button(AppLanguage.text("选择 GPTK…", "Choose GPTK…"), action: model.chooseToolkit)
                            Button(AppLanguage.text("重新扫描", "Rescan"), action: model.refreshRuntimes)
                            Button(model.probing ? AppLanguage.text("检测中…", "Checking…") : AppLanguage.text("检测版本", "Check Version"), action: model.probeRuntime)
                                .disabled(model.runtime == nil || model.probing)
                        }.controlSize(.small)
                        Text(model.engineVersion).font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.muted)
                        if model.runtime?.kind == .gamePortingToolkit {
                            Text(AppLanguage.text("使用独立容器运行 64 位 EXE。对照测试可在同一张游戏卡片上分别记录 GPTK 和内置 Mach9。",
                                                  "Standalone 64-bit EXEs run in a separate bottle. Record GPTK and bundled Mach9 on the same game card for comparison."))
                                .font(.caption).foregroundColor(Theme.muted)
                        }
                    }

                    if model.runtime?.kind == .crossOver {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(AppLanguage.text("CrossOver 运行瓶", "CrossOver Bottle"), systemImage: "cube").font(.headline)
                            Picker(AppLanguage.text("使用已有瓶", "Use an Existing Bottle"), selection: $model.bottle) {
                                Text(AppLanguage.text("请选择…", "Select a Bottle…")).tag("")
                                ForEach(model.bottles, id: \.self) { Text($0).tag($0) }
                            }
                            Text(AppLanguage.text("先在 CrossOver 创建 Windows 64 位瓶、安装所需运行库，并配置图形后端。轻启会沿用该瓶的设置。", "Create a 64-bit Windows bottle in CrossOver and set up its libraries and graphics backend. WinLift uses the bottle's settings."))
                                .font(.system(size: 11)).foregroundColor(Theme.muted).lineSpacing(4)
                            Button(AppLanguage.text("打开 CrossOver", "Open CrossOver"), action: model.openCrossOver).controlSize(.small)
                            Text(AppLanguage.text("同一瓶内的程序共享配置；请退出程序后再更换图形设置。", "Apps in a bottle share its settings. Close the apps before changing graphics settings."))
                                .font(.system(size: 10)).foregroundColor(Theme.muted)
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Label(AppLanguage.text("Apple 芯片图形方案", "Apple Silicon Graphics"), systemImage: "cpu").font(.headline)
                        Toggle(AppLanguage.text("按游戏自动选择图形后端", "Automatically Choose the Graphics Backend"), isOn: $model.automaticGraphics)
                            .disabled(!model.lowLatencyAvailable)
                        Text(model.lowLatencyAvailable
                             ? AppLanguage.text("内置 Mach9 会按已知游戏、启动参数或图形依赖选择 DX9、DX10、DX11、DX12 或 Vulkan。下次启动时生效，游戏的手动设置优先。",
                                                "Bundled Mach9 picks DX9, DX10, DX11, DX12, or Vulkan from the game profile, launch arguments or graphics imports. Changes apply on the next launch. Per-game manual settings take priority.")
                             : AppLanguage.text("切换到内置 Mach9 后可以启用自动选择。外部引擎使用自己的图形设置。",
                                                "Select bundled Mach9 to use auto-selection. External engines use their own graphics settings."))
                            .font(.system(size: 12)).foregroundColor(Theme.muted).lineSpacing(4)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(AppLanguage.text("Steam 自适应 DPI", "Adaptive Steam DPI"), isOn: Binding(
                            get: { model.steamAdaptiveDPI == true },
                            set: { model.steamAdaptiveDPI = $0 }
                        ))
                        Text(AppLanguage.text("单独打开 Steam 使用 192 DPI，通过 WinLift 启动其他游戏时可切到 96 DPI。切换需要正常重开 Steam。共享容器里有游戏运行时，等下次打开 Steam 再判断。",
                                              "Steam uses 192 DPI on its own and can switch to 96 DPI when you launch games from WinLift. Switching requires reopening Steam normally. If a game is active in its bottle, WinLift checks again the next time you open Steam."))
                            .font(.caption).foregroundColor(Theme.muted)
                    }.disabled(!model.lowLatencyAvailable)

                    VStack(alignment: .leading, spacing: 10) {
                        Label(AppLanguage.text("文件与缓存", "Files and Caches"), systemImage: "folder").font(.headline)
                        HStack {
                            Button(AppLanguage.text("主文件夹", "Main Folder")) { model.openFolder(model.store.root) }
                            Button(AppLanguage.text("配置", "Settings Files")) { model.openFolder(model.store.configurationDirectory) }
                            Button(AppLanguage.text("下载", "Downloads")) { model.openFolder(model.store.downloadsDirectory) }
                        }.controlSize(.small)
                        HStack {
                            Button(AppLanguage.text("游戏数据", "Game Data")) { model.openFolder(model.store.bottlesDirectory) }
                            Button(AppLanguage.text("可清理缓存", "Cache Folder")) { model.openFolder(model.store.cacheDirectory) }
                            Button(AppLanguage.text("日志", "Logs")) { model.openFolder(model.store.logsDirectory) }
                        }.controlSize(.small)
                        Text(AppLanguage.text("游戏进度和已安装的文件在 GameData 里。退出游戏后，可按游戏名清理 Cache 中的渲染缓存和临时文件。",
                                              "Saves and installed files are in Game Data. Close the game before clearing its rendering cache or temporary files."))
                            .font(.system(size: 11)).foregroundColor(Theme.muted)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Label(AppLanguage.text("首次使用", "Getting Started"), systemImage: "info.circle").font(.headline)
                        Text(RuntimeDiscovery.compatibilityHint)
                        Text(AppLanguage.text("首次创建运行环境和编译着色器需要一些时间，后续启动会复用运行环境。", "First launch may take longer while WinLift prepares the environment and compiles shaders. Later launches reuse the environment."))
                        HStack {
                            Link(AppLanguage.text("Wine 官方下载", "Download Wine"), destination: URL(string: "https://www.winehq.org/download")!)
                            Link("CrossOver", destination: URL(string: "https://www.codeweavers.com/crossover")!)
                        }.foregroundColor(Theme.accent)
                    }.font(.system(size: 11)).foregroundColor(Theme.muted).lineSpacing(5)
                }.padding(26)
            }
        }.frame(width: 630, height: 650).background(Theme.background).accentColor(Theme.accent)
    }
}

extension View {
    @ViewBuilder func selectableText() -> some View {
        if #available(macOS 12, *) { textSelection(.enabled) } else { self }
    }

    @ViewBuilder func primaryAction() -> some View {
        if #available(macOS 12, *) { buttonStyle(.borderedProminent) }
        else { buttonStyle(BorderedButtonStyle()) }
    }
}

extension View {
    @ViewBuilder func stableDigits() -> some View {
        if #available(macOS 12, *) { monospacedDigit() } else { self }
    }
}
