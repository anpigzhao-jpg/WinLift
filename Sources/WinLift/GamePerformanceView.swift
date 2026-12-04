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
                    Text("游戏性能").foregroundStyle(Theme.muted)
                }
                Spacer()
                Button("完成") { dismiss() }
                Button("保存配置") { save() }.keyboardShortcut(.defaultAction)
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
                Label("启动配置", systemImage: "slider.horizontal.3").font(.headline)
                Spacer()
                Button("设为无调度基线") {
                    draft.lowLatency = false
                    draft.adaptive = false
                    draft.settings.queue = .engineDefault
                }
            }
            Picker("图形后端", selection: fields.settings.backend) {
                ForEach(GraphicsBackend.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Text(backendHelp).font(.caption).foregroundStyle(Theme.muted)
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                Picker("鼠标", selection: fields.settings.mouse) {
                    ForEach(MouseInput.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("DX12 队列", selection: fields.settings.queue) {
                    ForEach(FrameQueue.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            HStack(spacing: 18) {
                Toggle("低输入延迟", isOn: fields.lowLatency)
                Toggle("Vulkan 自动调度", isOn: fields.adaptive).disabled(!model.adaptiveAvailable)
                Toggle("Vulkan 逐帧记录", isOn: fields.settings.vulkanTiming).disabled(!model.adaptiveAvailable)
            }.controlSize(.small)
            HStack(spacing: 18) {
                Toggle("Metal HUD", isOn: fields.settings.metalHUD)
                Toggle("DXMT 空间升频", isOn: fields.settings.metalFX)
                Toggle("FEX JIT 缓存（实验）", isOn: fields.settings.fexDiskCache)
            }.controlSize(.small)
            Toggle("后端诊断日志", isOn: fields.settings.backendDiagnostics).controlSize(.small)
            TextField("自定义游戏启动参数，每行一个", text: fields.settings.launchArguments, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2...4)
            HStack {
                Text(entry.steamGame == nil ? "配置在下次启动时生效。"
                    : "首次使用此版本请重启 Steam。规则随后在游戏下次启动时生效。")
                    .foregroundStyle(Theme.muted)
                Spacer()
                if let runtime = model.runtime {
                    Button("打开本游戏缓存") { model.openFolder(WorkspacePaths.renderingCache(for: entry, runtime: runtime)) }
                }
            }.font(.caption)
        }.disabled(!model.lowLatencyAvailable)
    }

    private var benchmark: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("同场景基准", systemImage: "chart.xyaxis.line").font(.headline)
            Text("固定路线、画质和刷新率并关闭插帧。每种配置录三轮，冷缓存和热缓存分别比较。")
                .font(.caption).foregroundStyle(Theme.muted)
            TextField("场景标签（例如 主菜单 · 1080p · 120Hz）", text: fields.scene).textFieldStyle(.roundedBorder)
            HStack(spacing: 13) {
                Picker("缓存", selection: fields.condition) {
                    ForEach(CacheCondition.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("时长", selection: fields.seconds) {
                    ForEach([15, 30, 60], id: \.self) { Text("\($0) 秒").tag($0) }
                }
                TextField("录像测得的输入延迟（可选 ms）", text: fields.input).textFieldStyle(.roundedBorder)
            }
            HStack {
                if recording {
                    ProgressView().controlSize(.small)
                    Button("取消录制", action: model.stopBenchmark)
                } else {
                    Button("开始录制") {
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
                    Text("最高三轮中位帧率 · \(best.run.configuration.settings.backend.title) · \(best.medianFPS, specifier: "%.1f") FPS")
                    Spacer()
                    Button("载入这套配置") {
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
                        Text("保留 97% 帧率时最短实测输入延迟 · \(latency, specifier: "%.1f") ms")
                        Spacer()
                        Button("载入低延迟配置") {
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
            Label("最近基准", systemImage: "clock").font(.headline)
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
            Text("GPU 完成到显示是呈现指标。鼠标到画面的延迟来自你填写的录像测量。")
                .font(.caption).foregroundStyle(Theme.muted)
        }
    }

    private var backendHelp: String {
        switch draft.settings.backend {
        case .automatic: "沿用游戏与 Mach9 的默认选择。"
        case .direct3D9: "为使用 Direct3D 9 的游戏选用 mtld3d。"
        case .direct3D11: "使用 DXMT 并隐藏 DX12。游戏需支持 DX11。"
        case .direct3D12: "开放 DX12。还需在支持的游戏中选择 DX12。"
        case .vulkan: "在支持的游戏中选择 Vulkan，或填写该游戏的 Vulkan 启动参数。"
        case .wineD3D: "使用 WineD3D 的 DX9/10/11 兼容路径。"
        }
    }

    private func metricsLine(_ run: BenchmarkRun) -> String {
        let metrics = run.metrics
        var values = ["\(metrics.frameCount) 帧"]
        if let width = metrics.width, let height = metrics.height { values.append("\(width) × \(height)") }
        if let gpu = metrics.gpuMilliseconds { values.append("GPU " + milliseconds(gpu)) }
        if let cpu = metrics.cpuMilliseconds { values.append("CPU 路径 " + milliseconds(cpu)) }
        if let drawable = metrics.nextDrawableWaitMilliseconds { values.append("取缓冲等待 " + milliseconds(drawable)) }
        if let delay = metrics.gpuToDisplayMilliseconds { values.append("呈现 " + milliseconds(delay)) }
        if let p95 = metrics.p95Milliseconds, let p99 = metrics.p99Milliseconds {
            values += ["Vulkan P95 " + milliseconds(p95), "P99 " + milliseconds(p99)]
        } else if let max = metrics.worstPresentedIntervalMilliseconds {
            values.append("最慢显示间隔 " + milliseconds(max))
        }
        if let input = run.inputMilliseconds { values.append("输入 " + milliseconds(input)) }
        return values.joined(separator: " · ")
    }

    private func milliseconds(_ value: Double) -> String { String(format: "%.1f ms", value) }

    private func save() {
        model.updatePerformance(entry, settings: draft.settings, lowLatency: draft.lowLatency, adaptive: draft.adaptive)
    }
}
