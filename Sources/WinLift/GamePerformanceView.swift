import SwiftUI
import WinLiftCore

@MainActor
struct GamePerformanceView: View {
    @ObservedObject var model: AppModel
    let entry: AppEntry
    @Environment(\.dismiss) private var dismiss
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

    private var comparison: [BenchmarkChoice] {
        let candidates = runs.filter { $0.scene == sceneLabel && $0.condition == draft.condition
            && $0.duration == draft.seconds && $0.engine == model.activeEngineKey }
        guard let resolution = candidates.first?.metrics else { return [] }
        return BenchmarkChoice.ranked(candidates.filter {
            $0.metrics.width == resolution.width && $0.metrics.height == resolution.height
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.name).font(.system(size: 23, weight: .semibold))
                    Text(AppLanguage.text("游戏性能", "Game Performance")).foregroundStyle(Theme.muted)
                }
                Spacer()
                Button(AppLanguage.text("完成", "Done")) { dismiss() }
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
        .tint(Theme.accent)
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
                }
            }
            Picker(AppLanguage.text("图形后端", "Graphics Backend"), selection: fields.settings.backend) {
                ForEach(GraphicsBackend.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Text(backendHelp).font(.caption).foregroundStyle(Theme.muted)
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                Picker(AppLanguage.text("鼠标", "Mouse"), selection: fields.settings.mouse) {
                    ForEach(MouseInput.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker(AppLanguage.text("DX12 队列", "DX12 Queue"), selection: fields.settings.queue) {
                    ForEach(FrameQueue.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            HStack(spacing: 18) {
                Toggle(AppLanguage.text("低输入延迟", "Low Input Latency"), isOn: fields.lowLatency)
                Toggle(AppLanguage.text("Vulkan 自动调度", "Vulkan Adaptive Pacing"), isOn: fields.adaptive).disabled(!model.adaptiveAvailable)
                Toggle(AppLanguage.text("Vulkan 逐帧记录", "Vulkan Frame Recording"), isOn: fields.settings.vulkanTiming).disabled(!model.adaptiveAvailable)
            }.controlSize(.small)
            HStack(spacing: 18) {
                Toggle("Metal HUD", isOn: fields.settings.metalHUD)
                Toggle(AppLanguage.text("DXMT 空间升频", "DXMT Spatial Upscaling"), isOn: fields.settings.metalFX)
                Toggle(AppLanguage.text("FEX JIT 缓存（实验）", "FEX JIT Cache (Experimental)"), isOn: fields.settings.fexDiskCache)
            }.controlSize(.small)
            Toggle(AppLanguage.text("后端诊断日志", "Backend Diagnostics"), isOn: fields.settings.backendDiagnostics).controlSize(.small)
            TextField(AppLanguage.text("自定义游戏启动参数，每行一个", "Game launch arguments, one per line"), text: fields.settings.launchArguments, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2...4)
            HStack {
                Text(entry.steamGame == nil ? AppLanguage.text("配置在下次启动时生效。", "Settings apply on the next launch.")
                    : AppLanguage.text("首次使用此版本请重启 Steam。规则随后在游戏下次启动时生效。", "Restart Steam after upgrading WinLift. Rules apply the next time you launch the game."))
                    .foregroundStyle(Theme.muted)
                Spacer()
                if let runtime = model.runtime {
                    Button(AppLanguage.text("打开本游戏缓存", "Open Game Cache")) { model.openFolder(WorkspacePaths.renderingCache(for: entry, runtime: runtime)) }
                }
            }.font(.caption)
        }.disabled(!model.lowLatencyAvailable)
    }

    private var benchmark: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(AppLanguage.text("同场景基准", "Repeatable Benchmark"), systemImage: "chart.xyaxis.line").font(.headline)
            Text(AppLanguage.text("固定路线、画质和刷新率并关闭插帧。每种配置录三轮，冷缓存和热缓存分别比较。", "Keep the route, graphics and refresh rate fixed and disable frame generation. Record three runs per setup and compare cold and warm caches separately."))
                .font(.caption).foregroundStyle(Theme.muted)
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
                    .foregroundStyle(Theme.muted)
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
                        Text("\(run.scene) · \(run.configuration.settings.backend.title) · \(run.condition.title)")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text("\(run.metrics.fps, specifier: "%.1f") FPS").monospacedDigit()
                    }
                    Text(metricsLine(run)).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                }.padding(10).background(Theme.card).clipShape(RoundedRectangle(cornerRadius: 7))
            }
            Text(AppLanguage.text("GPU 完成到显示是呈现指标。鼠标到画面的延迟来自你填写的录像测量。", "Presentation latency measures GPU completion to display. Input latency uses the value you enter from your video."))
                .font(.caption).foregroundStyle(Theme.muted)
        }
    }

    private var backendHelp: String {
        switch draft.settings.backend {
        case .automatic: AppLanguage.text("沿用游戏与 Mach9 的默认选择。", "Use the game and Mach9 defaults.")
        case .direct3D9: AppLanguage.text("为使用 Direct3D 9 的游戏选用 mtld3d。", "Use mtld3d for Direct3D 9 games.")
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
