import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WinLiftCore

enum Theme {
    static let background = Color(red: 0.067, green: 0.075, blue: 0.086)
    static let panel = Color(red: 0.092, green: 0.102, blue: 0.114)
    static let card = Color(red: 0.115, green: 0.129, blue: 0.145)
    static let accent = Color(red: 1, green: 0.48, blue: 0.28)
    static let muted = Color(red: 0.54, green: 0.59, blue: 0.64)
    static let line = Color.white.opacity(0.075)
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
                dropBar
            }
        }
        .background(Theme.background)
        .tint(Theme.accent)
        .sheet(isPresented: $model.showSettings, onDismiss: model.resumePendingLaunches) { EngineSettingsView(model: model) }
        .sheet(isPresented: Binding(get: { model.shownPerformanceID != nil },
                                   set: { if !$0 { model.shownPerformanceID = nil } })) {
            if let id = model.shownPerformanceID, let entry = model.entries.first(where: { $0.id == id }) {
                GamePerformanceView(model: model, entry: entry)
            }
        }
        .alert("需要处理", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("知道了") { model.errorMessage = nil }
            Button("查看诊断") { model.errorMessage = nil; model.section = .diagnostics }
        } message: { Text(model.errorMessage ?? "") }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: dropTargetState.projectedValue, perform: acceptDrop)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.forward.square.fill")
                    .font(.system(size: 30)).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("轻启").font(.system(size: 21, weight: .semibold))
                    Text("WINLIFT").font(.system(size: 9, weight: .medium, design: .monospaced)).tracking(2).foregroundStyle(Theme.muted)
                }
            }.padding(.top, 34).padding(.bottom, 38).padding(.horizontal, 24)

            Text("工作空间").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.muted)
                .padding(.leading, 24).padding(.bottom, 12)
            ForEach(LibrarySection.allCases) { section in
                Button { model.section = section } label: {
                    HStack(spacing: 11) {
                        Image(systemName: section.symbol).font(.system(size: 15)).frame(width: 19)
                        Text(section.rawValue).font(.system(size: 13, weight: .medium))
                        Spacer()
                        if section == .running && model.runningCount > 0 {
                            Text("\(model.runningCount)").font(.system(size: 10, design: .monospaced))
                        }
                    }
                    .foregroundStyle(model.section == section ? Theme.accent : Color.secondary)
                    .padding(.horizontal, 13).padding(.vertical, 11)
                    .background(model.section == section ? Theme.accent.opacity(0.10) : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).padding(.horizontal, 12).padding(.bottom, 4)
            }
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                Label("Apple 芯片优先", systemImage: "cpu").font(.system(size: 11, weight: .medium))
                Text("原生界面 · 复用运行环境").font(.system(size: 10)).foregroundStyle(Theme.muted)
            }.padding(.horizontal, 24).padding(.bottom, 22)
            Rectangle().fill(Theme.line).frame(height: 1)
            Button { model.refreshRuntimes(); model.showSettings = true } label: {
                HStack(spacing: 9) {
                    Circle().fill(model.runtime == nil ? Theme.accent : Color.green).frame(width: 6, height: 6)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.runtime?.name ?? "配置运行引擎").font(.system(size: 11, weight: .medium)).lineLimit(1)
                        Text(model.runtime == nil ? "点击完成首次设置" : "运行设置").font(.system(size: 10)).foregroundStyle(Theme.muted)
                    }
                    Spacer()
                    Image(systemName: "slider.horizontal.3").font(.system(size: 12)).foregroundStyle(Theme.muted)
                }.padding(20)
            }.buttonStyle(.plain)
        }
        .frame(width: 194).background(Theme.panel)
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.section.rawValue).font(.system(size: 25, weight: .semibold))
                Text(model.section == .diagnostics ? "进程日志与运行环境" : "\(model.entries.count) 个应用  /  \(model.runningCount) 个运行中")
                    .font(.system(size: 11)).foregroundStyle(Theme.muted)
            }
            Spacer()
            if model.section != .diagnostics {
                if model.hasSteamClient {
                    Button("导入 Steam 游戏", action: model.importSteamGames).disabled(model.importing)
                }
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                    TextField("搜索应用", text: $model.search).textFieldStyle(.plain)
                }.font(.system(size: 12)).padding(10).frame(width: 155)
                    .background(Theme.panel).clipShape(RoundedRectangle(cornerRadius: 8))
                Button(action: model.chooseFiles) { Image(systemName: "plus").font(.system(size: 13, weight: .semibold)).padding(6) }
                    .buttonStyle(.bordered).help("添加 EXE（⌘O）")
            }
        }.padding(.horizontal, 30).padding(.top, 34).padding(.bottom, 24)
    }

    private var library: some View {
        VStack(spacing: 0) {
            if !model.entries.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "sparkle").foregroundStyle(Theme.accent)
                    Text("游戏性能").fontWeight(.medium)
                    Text("在游戏卡片设置后端、低延迟与基准").foregroundStyle(Theme.muted)
                    Spacer()
                    Button("配置") { model.showSettings = true }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                }.font(.system(size: 11)).padding(13).background(Theme.panel)
                    .clipShape(RoundedRectangle(cornerRadius: 9)).padding(.horizontal, 30)
            }

            if model.filteredEntries.isEmpty {
                Spacer()
                VStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 23).fill(Theme.accent.opacity(0.08)).frame(width: 86, height: 86)
                        Image(systemName: model.section == .running ? "play.rectangle" : "arrow.down.app")
                            .font(.system(size: 34, weight: .light)).foregroundStyle(Theme.accent)
                    }.padding(.bottom, 5)
                    Text(emptyTitle).font(.system(size: 22, weight: .medium))
                    Text(emptyDetail).font(.system(size: 12)).foregroundStyle(Theme.muted)
                        .multilineTextAlignment(.center).lineSpacing(6)
                    if model.entries.isEmpty {
                        Button("选择 EXE 文件", action: model.chooseFiles).buttonStyle(.borderedProminent).padding(.top, 8)
                        Text("支持 x86 / x64 EXE · 兼容性由运行引擎决定").font(.system(size: 10)).foregroundStyle(Theme.muted)
                    }
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 16)], spacing: 16) {
                        ForEach(model.filteredEntries) { entry in ApplicationCard(entry: entry, model: model) }
                    }.padding(30)
                }
            }
        }
    }

    private var emptyTitle: String {
        if !model.search.isEmpty { return "没有匹配的应用" }
        if model.section == .running { return "没有正在运行的应用" }
        return model.configurationReady && model.autoLaunch ? "拖入 EXE 即可运行" : "添加 Windows 应用"
    }

    private var emptyDetail: String {
        if !model.search.isEmpty { return "换个关键词试试。" }
        if model.section == .running { return "启动的应用会显示在这里。" }
        if model.configurationReady && model.runtime?.kind == .wine && model.autoLaunch {
            return "WinLift 会在首次运行这个程序时自动准备 Windows 环境。"
        }
        return "也可以点击下方按钮选择 EXE 文件。"
    }

    private var dropBar: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.down.to.line.compact").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 5) {
                Text(dropTargeted ? "松开即可添加" : "拖入 .exe 文件")
                    .font(.system(size: 13, weight: .medium))
                Text(model.importing ? "正在读取应用…" : "保留完整目录，自动复用运行环境")
                    .font(.system(size: 10)).foregroundStyle(Theme.muted)
            }
            Spacer()
            Toggle("添加后运行", isOn: $model.autoLaunch).toggleStyle(.switch).controlSize(.mini).font(.system(size: 11))
        }
        .padding(20)
        .background(dropTargeted ? Theme.accent.opacity(0.10) : Theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(dropTargeted ? Theme.accent : Theme.line, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        .padding(.horizontal, 30).padding(.bottom, 24)
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label("最近 400 行 · 仅保留在本次会话", systemImage: "terminal").foregroundStyle(Theme.muted)
                Spacer()
                Button("复制日志", action: model.copyLogs).disabled(model.logs.isEmpty)
                Button("清空") { model.logs.removeAll() }.disabled(model.logs.isEmpty)
            }.font(.system(size: 11))
            ScrollView {
                Text(model.logs.isEmpty ? "尚无运行日志。添加并启动一个 EXE 后，日志会出现在这里。" : model.logs.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.muted).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(16)
            }.background(Theme.panel).clipShape(RoundedRectangle(cornerRadius: 10))
            Text("进程已启动不代表游戏已完成加载；帧率和兼容性需要在实际程序中测试。")
                .font(.system(size: 10)).foregroundStyle(Theme.muted)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Image(systemName: "app.fill").font(.system(size: 29, weight: .light)).foregroundStyle(Theme.muted)
                Spacer()
                Text(entry.steamGame.map { "Steam · \($0.appID)" } ?? entry.architecture.displayName)
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.muted).padding(.horizontal, 7).padding(.vertical, 4)
                    .background(Color.white.opacity(0.04)).clipShape(Capsule())
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                Text(entry.gameSettings?.backend.title ?? URL(fileURLWithPath: entry.executablePath).lastPathComponent)
                    .font(.system(size: 10)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            if model.lowLatencyAvailable || entry.lowInputLatency == true {
                Toggle("低输入延迟", isOn: Binding(
                    get: { entry.lowInputLatency == true },
                    set: { model.setLowInputLatency($0, for: entry) }
                ))
                .toggleStyle(.switch).controlSize(.mini).font(.system(size: 11))
                .disabled(state?.active == true || !model.lowLatencyAvailable)
                .help("下次从 WinLift 启动时生效。取消调度限帧等待，内置 DX12 后端尝试缩短帧队列。")
            }
            if model.adaptiveAvailable || entry.adaptivePerformance == true {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(entry.lowInputLatency == true ? "帧时间监测（Vulkan / DX12）" : "自动调度（Vulkan / DX12）", isOn: Binding(
                        get: { entry.adaptivePerformance == true },
                        set: { model.setAdaptivePerformance($0, for: entry) }
                    ))
                    .toggleStyle(.switch).controlSize(.mini).font(.system(size: 10))
                    .disabled(state?.active == true || !model.adaptiveAvailable)
                    .help(entry.lowInputLatency == true ? "监测 FPS 和帧间隔。"
                          : "运行时监测帧间隔，试调帧率上限，并按游戏保存验证过的设置。")
                    if let sample = model.performance[entry.id] {
                        let limit = sample.frameLimit.map { " · 上限 \($0)" } ?? ""
                        Text("\(sample.framesPerSecond, specifier: "%.0f") FPS · P95 \(sample.p95Milliseconds, specifier: "%.1f") ms\(limit)")
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.muted)
                        Text(pacingStatus(sample.phase)).font(.system(size: 10)).foregroundStyle(Theme.muted)
                    } else if (entry.adaptivePerformance == true || entry.gameSettings?.vulkanTiming == true),
                              state?.active == true {
                        Text("等待 Vulkan 帧数据").font(.system(size: 10)).foregroundStyle(Theme.muted)
                    }
                }
            }
            HStack {
                HStack(spacing: 5) {
                    Circle().fill(state?.failed == true ? Theme.accent : state?.active == true ? Color.green : Theme.muted).frame(width: 5, height: 5)
                    Text(state?.label ?? "待启动").lineLimit(1)
                }.font(.system(size: 10)).foregroundStyle(Theme.muted)
                Spacer()
                Button("性能") { model.showPerformance(entry) }
                    .font(.system(size: 11)).buttonStyle(.bordered)
                if state?.active == true {
                    if model.canShowSteamWindow(entry) {
                        Button { model.showSteamWindow(entry) } label: {
                            Image(systemName: "macwindow").font(.system(size: 10)).padding(3)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("显示 Steam")
                        .help("显示 Steam")
                    }
                    Button { model.stop(entry) } label: { Image(systemName: "stop.fill").font(.system(size: 10)).padding(3) }
                        .buttonStyle(.bordered)
                        .help("停止启动进程；部分子进程可能需要在应用中退出")
                } else {
                    Button { model.launch(entry) } label: {
                        HStack(spacing: 5) { Text("启动"); Image(systemName: "arrow.up.right") }.font(.system(size: 11, weight: .medium))
                    }.buttonStyle(.bordered).tint(Theme.accent)
                }
            }
        }.padding(18).background(Theme.card).clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
            .contextMenu {
                Button("在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.steamGame?.installationPath ?? entry.executablePath)])
                }
                Button("从启动栏移除", role: .destructive) { model.remove(entry) }.disabled(state?.active == true)
            }
    }

    private func pacingStatus(_ phase: PerformanceSnapshot.Phase) -> String {
        switch phase {
        case .measuring: "测量帧间隔"
        case .testing: "正在比较新上限"
        case .tuned: "已验证并保存"
        case .reverted: "已恢复原设置"
        case .lowLatency: "低延迟 · 仅监测帧时间"
        case .monitoring: "仅监测帧时间"
        }
    }
}

@MainActor
private struct EngineSettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("运行设置").font(.system(size: 23, weight: .semibold))
                    Text("轻启负责启动，运行引擎负责兼容与图形转译。")
                        .font(.system(size: 12)).foregroundStyle(Theme.muted)
                }
                Spacer()
                if !model.pendingLaunchIDs.isEmpty {
                    Button("仅添加") { model.pendingLaunchIDs.removeAll(); dismiss() }
                }
                Button(!model.pendingLaunchIDs.isEmpty && model.configurationReady ? "完成并启动" : "完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }.padding(26)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("运行引擎", systemImage: "shippingbox").font(.headline)
                        if model.runtimes.isEmpty {
                            Text("未检测到运行引擎。请选择已有的 Wine 可执行文件。")
                                .font(.system(size: 12)).foregroundStyle(Theme.muted)
                        } else {
                            Picker("使用", selection: $model.runtimeID) {
                                ForEach(model.runtimes) { runtime in Text(runtime.name).tag(runtime.id) }
                            }
                            if let runtime = model.runtime {
                                Text(runtime.executableURL.path).font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Theme.muted).textSelection(.enabled)
                            }
                        }
                        HStack {
                            Button("选择 Wine…", action: model.chooseRuntime)
                            Button("重新扫描", action: model.refreshRuntimes)
                            Button(model.probing ? "检测中…" : "检测版本", action: model.probeRuntime)
                                .disabled(model.runtime == nil || model.probing)
                        }.controlSize(.small)
                        Text(model.engineVersion).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.muted)
                    }

                    if model.runtime?.kind == .crossOver {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("CrossOver 运行瓶", systemImage: "cube").font(.headline)
                            Picker("使用已有瓶", selection: $model.bottle) {
                                Text("请选择…").tag("")
                                ForEach(model.bottles, id: \.self) { Text($0).tag($0) }
                            }
                            Text("先在 CrossOver 创建 Windows 64 位瓶、安装所需运行库，并配置图形后端。轻启会沿用该瓶的设置。")
                                .font(.system(size: 11)).foregroundStyle(Theme.muted).lineSpacing(4)
                            Button("打开 CrossOver", action: model.openCrossOver).controlSize(.small)
                            Text("同一瓶内的程序共享配置；请退出程序后再更换图形设置。")
                                .font(.system(size: 10)).foregroundStyle(Theme.muted)
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Label("Apple 芯片图形方案", systemImage: "cpu").font(.headline)
                        Picker("目标程序", selection: $model.graphicsTarget) {
                            ForEach(GraphicsTarget.allCases) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented)
                        Text(model.graphicsTarget.recommendation).font(.system(size: 12)).lineSpacing(5)
                        Text("此选项只显示配置建议，不会修改瓶的后端。功能随引擎版本变化，请在引擎中确认可用选项。")
                            .font(.system(size: 10)).foregroundStyle(Theme.muted).lineSpacing(4)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Label("文件与缓存", systemImage: "folder").font(.headline)
                        HStack {
                            if let project = WorkspacePaths.project {
                                Button("项目文件夹") { model.openFolder(project) }
                            }
                            Button("可清理缓存") { model.openFolder(WorkspacePaths.caches) }
                            Button("运行数据") { model.openFolder(LibraryStore.defaultRoot) }
                        }.controlSize(.small)
                        Text("退出游戏和编译任务后，可在 Finder 中选中缓存移到废纸篓。着色器缓存清理后会重新生成。")
                            .font(.system(size: 11)).foregroundStyle(Theme.muted)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Label("首次使用", systemImage: "info.circle").font(.headline)
                        Text("内置 Wine 是免费的开源引擎，适用于 macOS 26.4 或更新版本的 Apple 芯片 Mac。")
                        Text("首次创建运行环境和编译着色器需要一些时间，后续启动会复用运行环境。")
                        HStack {
                            Link("Wine 官方下载", destination: URL(string: "https://www.winehq.org/download")!)
                            Link("CrossOver", destination: URL(string: "https://www.codeweavers.com/crossover")!)
                        }.foregroundStyle(Theme.accent)
                    }.font(.system(size: 11)).foregroundStyle(Theme.muted).lineSpacing(5)
                }.padding(26)
            }
        }.frame(width: 630, height: 650).background(Theme.background).tint(Theme.accent)
    }
}
