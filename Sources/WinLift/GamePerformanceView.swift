import SwiftUI
import WinLiftCore

@MainActor
struct GamePerformanceView: View {
    @ObservedObject var model: AppModel
    let entry: AppEntry
    @Environment(\.presentationMode) private var presentationMode
    private struct Draft {
        var settings: GameSettings
        var lowLatency: Bool
        var adaptive: Bool
        var scene = ""
        var condition = CacheCondition.warm
        var seconds = 30
        var input = ""
    }
    private var draftState: State<Draft>
    private var draft: Draft {
        get { draftState.wrappedValue }
        nonmutating set { draftState.wrappedValue = newValue }
    }
    private var fields: Binding<Draft> { draftState.projectedValue }

    init(model: AppModel, entry: AppEntry) {
        self.model = model
        self.entry = entry
        draftState = State(wrappedValue: Draft(settings: entry.gameSettings ?? GameSettings(),
                                              lowLatency: entry.lowInputLatency == true,
                                              adaptive: entry.adaptivePerformance == true))
    }

    private var runs: [BenchmarkRun] { model.benchmarkHistory[entry.id] ?? [] }
    private var sceneLabel: String { draft.scene.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var inputValue: Double? { Double(draft.input.trimmingCharacters(in: .whitespaces)) }
    private var validInput: Bool { draft.input.isEmpty || inputValue.map { $0.isFinite && $0 > 0 && $0 < 2000 } == true }
    private var recording: Bool { model.benchmarkID == entry.id }

    private var matchingRuns: [BenchmarkRun] {
        runs.filter { $0.scene == sceneLabel && $0.condition == draft.condition && $0.duration == draft.seconds }
    }

    private var comparison: [BenchmarkChoice] {
        let candidates = matchingRuns.filter { $0.engine == model.activeEngineKey }
        guard let resolution = candidates.first?.metrics else { return [] }
        return BenchmarkChoice.ranked(candidates.filter {
            $0.metrics.width == resolution.width && $0.metrics.height == resolution.height
        })
    }

    private var toolkitComparison: (mach9: BenchmarkChoice, toolkit: BenchmarkChoice)? {
        guard let reference = matchingRuns.first(where: { $0.engineKind == .gamePortingToolkit }),
              let width = reference.metrics.width, let height = reference.metrics.height else { return nil }
        let candidates = matchingRuns.filter {
            $0.metrics.width == width && $0.metrics.height == height
                && $0.configuration == reference.configuration
                && ($0.engine == model.bundledEngineKey || $0.engine == reference.engine)
        }
        let choices = BenchmarkChoice.ranked(candidates)
        guard let mach9 = choices.first(where: { $0.run.engine == model.bundledEngineKey }), mach9.medianFPS > 0,
              let toolkit = choices.first(where: { $0.run.engine == reference.engine }) else { return nil }
        return (mach9, toolkit)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.name).font(.system(size: 23, weight: .semibold))
                    Text(AppLanguage.text("游戏性能", "Game Performance")).foregroundColor(Theme.muted)
                }
                Spacer()
                Button(AppLanguage.text("完成", "Done")) { presentationMode.wrappedValue.dismiss() }
                Button(AppLanguage.text("保存配置", "Save Settings")) { save() }.keyboardShortcut(.defaultAction)
                    .disabled(!model.lowLatencyAvailable)
            }.padding(22)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 21) {
                    options
                    Divider()
                    benchmark
                    if !runs.isEmpty { history }
                }.padding(22)
            }
        }
        .frame(width: 650, height: 660)
        .background(Theme.background)
        .accentColor(Theme.accent)
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label(AppLanguage.text("启动配置", "Launch Settings"), systemImage: "slider.horizontal.3").font(.headline)
                Spacer()
                Button(AppLanguage.text("设为无调度基线", "Use Baseline Without Adaptive Pacing")) {
                    draft.lowLatency = false
                    draft.adaptive = false
                    draft.settings.queue = .engineDefault
                    draft.settings.compactX86Blocks = nil
                }
            }
            Picker(AppLanguage.text("图形后端", "Graphics Backend"), selection: fields.settings.backend) {
                ForEach(GraphicsBackend.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Text(backendHelp).font(.caption).foregroundColor(Theme.muted)
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                Picker(AppLanguage.text("鼠标", "Mouse"), selection: fields.settings.mouse) {
                    ForEach(MouseInput.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker(AppLanguage.text("DX12 呈现", "DX12 Presentation"), selection: fields.settings.queue) {
                    ForEach(FrameQueue.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            HStack(spacing: 18) {
                Toggle(AppLanguage.text("低输入延迟", "Low Input Latency"), isOn: fields.lowLatency)
                Toggle(AppLanguage.text("Vulkan 自动调度", "Vulkan Adaptive Pacing"), isOn: fields.adaptive).disabled(!model.adaptiveAvailable)
                Toggle(AppLanguage.text("Vulkan 逐帧记录", "Vulkan Frame Recording"), isOn: fields.settings.vulkanTiming).disabled(!model.adaptiveAvailable)
            }.controlSize(.small)
            if draft.settings.queue == .one {
                Text(AppLanguage.text("单帧队列适用于内置引擎的 DX12。重负载场景可能需要两帧队列来维持帧率。",
                                      "The one-frame queue applies to bundled DX12. Heavy scenes may need two frames to sustain FPS."))
                    .font(.caption).foregroundColor(Theme.muted)
            } else if draft.settings.queue == .immediate {
                Text(AppLanguage.text("立即呈现会覆盖 DX12 的垂直同步，可能减少卡顿，也可能导致画面撕裂或增加耗电。选「自动」恢复默认行为。",
                                      "Immediate presentation overrides DX12 VSync. It may reduce stalls, but can cause tearing or increase power use. Select Automatic to restore normal behavior."))
                    .font(.caption).foregroundColor(Theme.muted)
            }
            if entry.architecture == .x86 && entry.steamGame == nil && !entry.isSteamClient && !entry.isSteamInstaller {
                Toggle(AppLanguage.text("32 位短代码块（实验）", "Short 32-bit Translation Blocks (Experimental)"),
                       isOn: Binding(get: { draft.settings.compactX86Blocks == true },
                                     set: { draft.settings.compactX86Blocks = $0 ? true : nil }))
                    .controlSize(.small)
                    .help(AppLanguage.text("适合短任务，长时间计算可能变慢。", "May help short tasks. Sustained computation can slow down."))
            }
            adaptiveOptions
            if !entry.isSteamClient && !entry.isSteamInstaller { fontClarityOptions }
            HStack(spacing: 18) {
                Toggle("Metal HUD", isOn: fields.settings.metalHUD)
                Toggle(AppLanguage.text("DXMT 空间升频", "DXMT Spatial Upscaling"), isOn: fields.settings.metalFX)
                Toggle(AppLanguage.text("FEX JIT 缓存（实验）", "FEX JIT Cache (Experimental)"), isOn: fields.settings.fexDiskCache)
            }.controlSize(.small)
            Toggle(AppLanguage.text("后端诊断日志", "Backend Diagnostics"), isOn: fields.settings.backendDiagnostics).controlSize(.small)
            let prompt = AppLanguage.text("自定义游戏启动参数，每行一个", "Game launch arguments, one per line")
            if #available(macOS 13, *) {
                TextField(prompt, text: fields.settings.launchArguments, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...4)
            } else {
                Text(prompt).font(.caption)
                TextEditor(text: fields.settings.launchArguments).frame(height: 56)
            }
            HStack {
                Text(entry.steamGame == nil ? AppLanguage.text("配置在下次启动时生效。", "Settings apply on the next launch.")
                    : AppLanguage.text("首次使用此版本请重启 Steam。规则随后在游戏下次启动时生效。", "Restart Steam after upgrading WinLift. Rules apply the next time you launch the game."))
                    .foregroundColor(Theme.muted)
                Spacer()
                if let runtime = model.runtime {
                    Button(AppLanguage.text("打开本游戏缓存", "Open Game Cache")) { model.openFolder(WorkspacePaths.renderingCache(for: entry, runtime: runtime)) }
                }
            }.font(.caption)
        }.disabled(!model.lowLatencyAvailable)
    }

    private var adaptiveOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 18) {
                Picker(AppLanguage.text("最低目标帧率", "Minimum FPS Target"), selection: fields.settings.minimumFPS) {
                    Text(AppLanguage.text("不设目标", "No Target")).tag(Optional<Int>.none)
                    ForEach(GameSettings.frameRateTargets, id: \.self) { fps in
                        Text("\(fps) FPS").tag(Optional(fps))
                    }
                }
                .disabled(!model.adaptiveAvailable || (!draft.adaptive || draft.lowLatency) && draft.settings.adaptiveFontClarity != true)
                Picker(AppLanguage.text("调度强度", "Pacing Intensity"), selection: Binding(
                    get: { draft.settings.adaptiveIntensity ?? .standard },
                    set: { draft.settings.adaptiveIntensity = $0 }
                )) {
                    ForEach(AdaptiveIntensity.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(!draft.adaptive || draft.lowLatency || !model.adaptiveAvailable)
            }
            Text(draft.lowLatency
                 ? AppLanguage.text("低输入延迟已开启，自动调度只监测帧时间。", "Low Input Latency is on. Adaptive Pacing only monitors frame timing.")
                 : AppLanguage.text("低于目标时撤掉 WinLift 的限帧并暂缓试调。低强度减少采样和试调频率，高强度更快响应。", "Below the target, WinLift removes its cap and pauses testing. Low samples and tests less often. High reacts sooner."))
                .font(.caption).foregroundColor(Theme.muted)
        }
    }

    private var fontClarityOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(AppLanguage.text("自适应字体清晰度", "Adaptive Text Clarity"), isOn: Binding(
                get: { draft.settings.adaptiveFontClarity == true },
                set: { draft.settings.adaptiveFontClarity = $0 ? true : nil }
            ))
            .controlSize(.small)
            .disabled(!model.adaptiveAvailable)
            Text(AppLanguage.text("有可用的 Vulkan 帧时间时，按最低目标帧率判断余量。下次从 WinLift 启动时调整小字号笔画对比度。未设置目标时按 60 FPS 判断。",
                                  "Uses available Vulkan frame timings to judge headroom against the FPS target. Small-text contrast adjusts on the next launch from WinLift. The default target is 60 FPS."))
                .font(.caption).foregroundColor(Theme.muted)
        }
    }

    private var benchmark: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(AppLanguage.text("同场景基准", "Repeatable Benchmark"), systemImage: "chart.xyaxis.line").font(.headline)
            Text(AppLanguage.text("固定路线、画质和刷新率并关闭插帧。每种配置录三轮，冷缓存和热缓存分别比较。", "Keep the route, graphics and refresh rate fixed and disable frame generation. Record three runs per setup and compare cold and warm caches separately."))
                .font(.caption).foregroundColor(Theme.muted)
            TextField(AppLanguage.text("场景标签（例如 主菜单 · 1080p · 120Hz）", "Scene label (e.g. Main menu · 1080p · 120 Hz)"), text: fields.scene).textFieldStyle(.roundedBorder)
            HStack(spacing: 13) {
                Picker(AppLanguage.text("缓存", "Cache"), selection: fields.condition) {
                    ForEach(CacheCondition.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker(AppLanguage.text("时长", "Duration"), selection: fields.seconds) {
                    ForEach([15, 30, 60], id: \.self) { Text(AppLanguage.text("\($0) 秒", "\($0) sec")).tag($0) }
                }
                TextField(AppLanguage.text("录像测得的输入延迟（可选 ms）", "Input latency from video (optional, ms)"), text: fields.input).textFieldStyle(.roundedBorder)
            }
            HStack {
                if recording {
                    ProgressView().controlSize(.small)
                    Button(AppLanguage.text("取消录制", "Cancel Recording"), action: model.stopBenchmark)
                } else {
                    Button(AppLanguage.text("开始录制", "Start Recording")) {
                        model.benchmark(entry, scene: sceneLabel, condition: draft.condition, seconds: draft.seconds, input: inputValue)
                    }
                    .disabled(sceneLabel.isEmpty || sceneLabel.count > 120 || !validInput
                              || model.benchmarkID != nil || !MetalBenchmark.available)
                }
                Text(recording || model.benchmarkID == nil ? model.benchmarkMessage : "").font(.caption)
                    .foregroundColor(Theme.muted)
            }
            if let pair = toolkitComparison {
                let mach9 = decimal(pair.mach9.medianFPS)
                let toolkit = decimal(pair.toolkit.medianFPS)
                let percentage = decimal(100 * pair.toolkit.medianFPS / pair.mach9.medianFPS)
                Text(AppLanguage.text("Mach9 \(mach9) FPS · GPTK \(toolkit) FPS · GPTK 为 Mach9 的 \(percentage)%",
                                      "Mach9 \(mach9) FPS · GPTK \(toolkit) FPS · GPTK at \(percentage)% of Mach9"))
                    .font(.caption.monospacedDigit())
            }
            if let best = comparison.first, comparison.count > 1 {
                HStack {
                    let result = "\(best.run.configuration.settings.backend.title) · \(decimal(best.medianFPS)) FPS"
                    Text(AppLanguage.text("最高三轮中位帧率 · \(result)", "Best median over three runs · \(result)"))
                    Spacer()
                    Button(AppLanguage.text("载入这套配置", "Load These Settings")) {
                        draft.settings = best.run.configuration.settings
                        draft.lowLatency = best.run.configuration.lowLatency
                        draft.adaptive = best.run.configuration.adaptive
                    }
                }.font(.caption)
                let eligible = comparison.filter { $0.medianFPS >= best.medianFPS * 0.97 && $0.medianInputMilliseconds != nil }
                if eligible.count > 1, let fastestInput = eligible.min(by: {
                    ($0.medianInputMilliseconds ?? .infinity) < ($1.medianInputMilliseconds ?? .infinity)
                }), let latency = fastestInput.medianInputMilliseconds {
                    HStack {
                        let result = milliseconds(latency)
                        Text(AppLanguage.text("保留 97% 帧率时最短实测输入延迟 · \(result)",
                                              "Lowest measured input latency at 97% FPS or higher · \(result)"))
                        Spacer()
                        Button(AppLanguage.text("载入低延迟配置", "Load Low-Latency Settings")) {
                            draft.settings = fastestInput.run.configuration.settings
                            draft.lowLatency = fastestInput.run.configuration.lowLatency
                            draft.adaptive = fastestInput.run.configuration.adaptive
                        }
                    }.font(.caption)
                }
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(AppLanguage.text("最近基准", "Recent Benchmarks"), systemImage: "clock").font(.headline)
            ForEach(runs.prefix(10)) { run in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        let backend = run.engineKind == .gamePortingToolkit ? nil : run.configuration.settings.backend.title
                        Text([run.scene, run.engineName, backend, run.condition.title].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text("\(run.metrics.fps, specifier: "%.1f") FPS").stableDigits()
                    }
                    Text(metricsLine(run)).font(.caption.monospacedDigit()).foregroundColor(Theme.muted)
                }.padding(10).background(Theme.card).clipShape(RoundedRectangle(cornerRadius: 7))
            }
            Text(AppLanguage.text("GPU 完成到显示是呈现指标。鼠标到画面的延迟来自你填写的录像测量。", "Presentation latency measures GPU completion to display. Input latency uses the value you enter from your video."))
                .font(.caption).foregroundColor(Theme.muted)
        }
    }

    private var backendHelp: String {
        switch draft.settings.backend {
        case .automatic:
            model.automaticGraphics
                ? AppLanguage.text("根据有效的启动参数和游戏图形依赖选择，无法确定时沿用引擎默认。", "Use launch arguments or graphics imports. Use the engine defaults when the API is unclear.")
                : AppLanguage.text("运行设置中的自动选择已关闭，本游戏使用引擎默认。", "Auto-selection is off in Run Settings. This game uses the engine defaults.")
        case .engineDefault: AppLanguage.text("由游戏及 Mach9 决定使用的后端。", "Let the game and Mach9 choose the backend.")
        case .direct3D9: AppLanguage.text("为使用 Direct3D 9 的游戏选用 mtld3d。", "Use mtld3d for Direct3D 9 games.")
        case .direct3D10: AppLanguage.text("为使用 Direct3D 10 的游戏选用 DXMT。", "Use DXMT for Direct3D 10 games.")
        case .direct3D11: AppLanguage.text("使用 DXMT 并隐藏 DX12。游戏需支持 DX11。", "Use DXMT and hide DX12. The game must support DX11.")
        case .direct3D12: AppLanguage.text("开放 DX12。还需在支持的游戏中选择 DX12。", "Enable DX12 and select it in a game that supports it.")
        case .vulkan: AppLanguage.text("在支持的游戏中选择 Vulkan，或填写该游戏的 Vulkan 启动参数。", "Select Vulkan in the game or enter its Vulkan launch arguments.")
        case .wineD3D: AppLanguage.text("使用 WineD3D 的 DX9/10/11 兼容路径。", "Use WineD3D for DX9, DX10 and DX11 compatibility.")
        }
    }

    private func metricsLine(_ run: BenchmarkRun) -> String {
        let metrics = run.metrics
        var values = [AppLanguage.text("\(metrics.frameCount) 帧", "Frames \(metrics.frameCount)")]
        if let width = metrics.width, let height = metrics.height { values.append("\(width) × \(height)") }
        if let gpu = metrics.gpuMilliseconds { values.append("GPU " + milliseconds(gpu)) }
        if let cpu = metrics.cpuMilliseconds { values.append(AppLanguage.text("CPU 路径 ", "CPU path ") + milliseconds(cpu)) }
        if let drawable = metrics.nextDrawableWaitMilliseconds { values.append(AppLanguage.text("取缓冲等待 ", "Drawable wait ") + milliseconds(drawable)) }
        if let delay = metrics.gpuToDisplayMilliseconds { values.append(AppLanguage.text("呈现 ", "Presentation ") + milliseconds(delay)) }
        if let p95 = metrics.p95Milliseconds, let p99 = metrics.p99Milliseconds {
            values += ["Vulkan P95 " + milliseconds(p95), "P99 " + milliseconds(p99)]
        } else if let max = metrics.worstPresentedIntervalMilliseconds {
            values.append(AppLanguage.text("最慢显示间隔 ", "Worst display interval ") + milliseconds(max))
        }
        if let input = run.inputMilliseconds { values.append(AppLanguage.text("输入 ", "Input ") + milliseconds(input)) }
        return values.joined(separator: " · ")
    }

    private func decimal(_ value: Double) -> String { String(format: "%.1f", locale: model.language.locale, value) }
    private func milliseconds(_ value: Double) -> String { "\(decimal(value)) ms" }

    private func save() {
        model.updatePerformance(entry, settings: draft.settings, lowLatency: draft.lowLatency, adaptive: draft.adaptive)
    }
}
