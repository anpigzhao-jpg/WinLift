import Foundation

public enum CacheCondition: String, Codable, CaseIterable, Sendable {
    case warm, cold
    public var title: String { self == .warm ? AppLanguage.text("热缓存", "Warm Cache") : AppLanguage.text("冷缓存", "Cold Cache") }
}

public struct BenchmarkMetrics: Codable, Equatable, Sendable {
    public let frameCount: Int
    public let fps: Double
    public let gpuMilliseconds: Double?
    public let cpuMilliseconds: Double?
    public let nextDrawableWaitMilliseconds: Double?
    public let presentedIntervalMilliseconds: Double?
    public let worstPresentedIntervalMilliseconds: Double?
    public let gpuToDisplayMilliseconds: Double?
    public let width: Int?
    public let height: Int?
    public var p95Milliseconds: Double?
    public var p99Milliseconds: Double?

    public mutating func addFrameIntervals(_ samples: [Double]) {
        let values = samples.filter { $0.isFinite && $0 > 0 }.sorted()
        guard values.count >= 100 else { return }
        p95Milliseconds = Self.percentile(values, 0.95)
        p99Milliseconds = Self.percentile(values, 0.99)
    }

    private static func percentile(_ sorted: [Double], _ point: Double) -> Double {
        sorted[max(0, Int(ceil(Double(sorted.count) * point)) - 1)]
    }
}

public struct BenchmarkRun: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let date: Date
    public let scene: String
    public let condition: CacheCondition
    public let engine: String
    public let configuration: PerformanceConfiguration
    public let duration: Int
    public let inputMilliseconds: Double?
    public let metrics: BenchmarkMetrics

    public init(scene: String, condition: CacheCondition, engine: String, configuration: PerformanceConfiguration,
                duration: Int, inputMilliseconds: Double?, metrics: BenchmarkMetrics) {
        id = UUID()
        date = Date()
        self.scene = scene
        self.condition = condition
        self.engine = engine
        self.configuration = configuration
        self.duration = duration
        self.inputMilliseconds = inputMilliseconds
        self.metrics = metrics
    }
}

public struct BenchmarkChoice: Sendable {
    public let run: BenchmarkRun
    public let medianFPS: Double
    public let trials: Int
    public let medianInputMilliseconds: Double?
    public let medianPresentationMilliseconds: Double?

    public static func ranked(_ runs: [BenchmarkRun]) -> [Self] {
        var groups: [[BenchmarkRun]] = []
        for run in runs {
            if let index = groups.firstIndex(where: { $0[0].configuration == run.configuration }) {
                groups[index].append(run)
            } else {
                groups.append([run])
            }
        }
        return groups.filter { $0.count >= 3 }.map { group in
            let sorted = group.sorted { $0.metrics.fps < $1.metrics.fps }
            let input = group.compactMap(\.inputMilliseconds)
            let present = group.compactMap { $0.metrics.gpuToDisplayMilliseconds }
            return Self(run: sorted[sorted.count / 2], medianFPS: median(sorted.map { $0.metrics.fps }),
                        trials: group.count, medianInputMilliseconds: input.count >= 3 ? median(input) : nil,
                        medianPresentationMilliseconds: present.count >= 3 ? median(present) : nil)
        }.sorted { $0.medianFPS > $1.medianFPS }
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }
}

public extension LibraryStore {
    func frameCaptureURL(for id: UUID) -> URL { frameChannel(id, suffix: "frames") }
    func liveFrameURL(for id: UUID) -> URL { frameChannel(id, suffix: "live") }
    func liveControlURL(for id: UUID) -> URL { frameChannel(id, suffix: "control") }

    private func frameChannel(_ id: UUID, suffix: String) -> URL {
        cacheDirectory.appendingPathComponent("运行时记录", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).\(suffix)")
    }

    func benchmarkRuns(for id: UUID) throws -> [BenchmarkRun] {
        let url = benchmarkURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([BenchmarkRun].self, from: Data(contentsOf: url))
    }

    func appendBenchmark(_ run: BenchmarkRun, for id: UUID) throws -> [BenchmarkRun] {
        let saved = [run] + (try benchmarkRuns(for: id)).prefix(59)
        let url = benchmarkURL(id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: url, options: .atomic)
        return saved
    }

    private func benchmarkURL(_ id: UUID) -> URL {
        configurationDirectory.appendingPathComponent("基准测试", isDirectory: true).appendingPathComponent("\(id.uuidString).json")
    }
}

public enum VulkanFrameCapture {
    public static func start(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url, options: .atomic)
    }

    public static func frames(at url: URL, pid: Int32, from start: Date, to end: Date) -> [Double] {
        guard let data = try? Data(contentsOf: url), data.count <= 17 * 1024 * 1024 else { return [] }
        var streams: [UInt64: [Double]] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count >= 5, fields[0] == "WINLIFT_RAW_V1", Int32(fields[1]) == pid,
                  let stream = UInt64(fields[2]), let epoch = Double(fields[3]),
                  epoch >= start.timeIntervalSince1970 + 1, epoch <= end.timeIntervalSince1970,
                  let count = Int(fields[4]), (1...320).contains(count), fields.count == count + 5 else { continue }
            streams[stream, default: []].append(contentsOf: fields.dropFirst(5).compactMap {
                UInt64($0).map { Double($0) / 1000 }
            })
        }
        return streams.values.max(by: { $0.count < $1.count }) ?? []
    }
}

public enum MetalBenchmark {
    private static let tool = URL(fileURLWithPath: "/usr/bin/metalperftrace")

    public static var available: Bool { FileManager.default.isExecutableFile(atPath: tool.path) }

    public static func gamePID(entry: AppEntry, store: LibraryStore, launchedPID: Int32?) throws -> Int32 {
        let executable = URL(fileURLWithPath: entry.executablePath).resolvingSymlinksInPath()
        let prefix = store.initializedBottle(containing: executable) ?? store.bottleURL(for: entry.id, name: entry.name)
        let install = entry.steamGame.map { URL(fileURLWithPath: $0.installationPath).resolvingSymlinksInPath().pathComponents }
        let output = try run(URL(fileURLWithPath: "/bin/ps"), ["-axww", "-o", "pid=,comm="])
        let lines = String(decoding: output, as: UTF8.self).split(separator: "\n")
        var gamePIDs: [Int32] = []
        for line in lines {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]), pid > 1,
                  let path = WinePaths.hostURL(String(fields[1]), prefix: prefix)?.resolvingSymlinksInPath() else { continue }
            if let install {
                let name = path.lastPathComponent.lowercased()
                if path.pathComponents.starts(with: install), name.hasSuffix(".exe"),
                   !name.hasPrefix("unitycrashhandler"), !name.hasSuffix("crashreportclient.exe") { gamePIDs.append(pid) }
            } else if path.path == executable.path, launchedPID == nil || launchedPID == pid {
                return pid
            }
        }
        if let pid = gamePIDs.first { return pid }
        throw WinLiftError.runtimeUnavailable(AppLanguage.text("找不到正在运行的游戏进程。请先进入游戏画面。", "The game process was not found. Enter the game before recording."))
    }

    public static func capture(pid: Int32, from start: Date, to end: Date) throws -> BenchmarkMetrics {
        guard available else { throw WinLiftError.runtimeUnavailable(AppLanguage.text("当前系统没有 metalperftrace。", "This system does not provide metalperftrace.")) }
        try Task.checkCancellation()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("WinLiftTrace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let epochStart = "@\(Int(ceil(start.timeIntervalSince1970)))"
        let epochEnd = "@\(Int(floor(end.timeIntervalSince1970)))"
        _ = try run(tool, ["collect", "--start", epochStart, "--end", epochEnd, "--json", scratch.path])
        let traces = try FileManager.default.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "atrc" }
        var best: BenchmarkMetrics?
        for trace in traces.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            let bytes = try run(tool, ["overview", "--json", "--predicate", "pid == \(pid)", trace.path])
            if let metrics = try parse(bytes, expectedPID: pid), metrics.frameCount > (best?.frameCount ?? 0) {
                best = metrics
            }
        }
        guard let best, best.frameCount >= 30, best.fps > 0 else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("这段时间没有足够的 Metal 帧。请保持游戏画面活动后重录。", "Too few Metal frames were captured. Keep the game active and record again."))
        }
        return best
    }

    static func parse(_ bytes: Data, expectedPID: Int32) throws -> BenchmarkMetrics? {
        let json = try JSONSerialization.jsonObject(with: bytes)
        let processes = (json as? [[String: Any]]) ?? (json as? [String: Any]).map { [$0] } ?? []
        let layers = processes.filter { ($0["PID"] as? Int32) == expectedPID }
            .flatMap { $0["Layers"] as? [[String: Any]] ?? [] }
        return layers.compactMap(metrics(for:)).max(by: { $0.frameCount < $1.frameCount })
    }

    private static func metrics(for layer: [String: Any]) -> BenchmarkMetrics? {
        guard let total = layer["Total Session Stats"] as? [String: Any],
              let frames = total["Presented Frame Stats"] as? [String: Any],
              let count = frames["Frame Count"] as? Int, count > 0,
              let fps = frames["FPS"] as? Double, fps.isFinite, fps > 0 else { return nil }
        let interval = total["Frame-On-Glass Interval Stats"] as? [String: Any]
        let gpu = frames["On-GPU Walltime Stats"] as? [String: Any]
        let cpu = frames["End-to-end Walltime Stats (CPU)"] as? [String: Any]
        let drawable = frames["Next Drawable Wait Walltime Stats"] as? [String: Any]
        let wait = frames["GPU Done-to-Completion Walltime Stats"] as? [String: Any]
        let config = (layer["Configuration"] as? [String: Any])
            ?? (layer["Configuration Timeline"] as? [[String: Any]])?.last
        var result = BenchmarkMetrics(frameCount: count, fps: fps,
                                gpuMilliseconds: gpu?["Average (ms)"] as? Double,
                                cpuMilliseconds: cpu?["Average (ms)"] as? Double,
                                nextDrawableWaitMilliseconds: drawable?["Average (ms)"] as? Double,
                                presentedIntervalMilliseconds: interval?["Average (ms)"] as? Double,
                                worstPresentedIntervalMilliseconds: interval?["Max (ms)"] as? Double,
                                gpuToDisplayMilliseconds: wait?["Average (ms)"] as? Double,
                                width: config?["Width (pixels)"] as? Int, height: config?["Height (pixels)"] as? Int)
        if let timeline = layer["Frame Timeline"] as? [[String: Any]] {
            result.addFrameIntervals(timeline.compactMap { $0["Frame-On-Glass Interval (ms)"] as? Double })
        }
        return result
    }

    private static func run(_ executable: URL, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let watchdog = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20, execute: watchdog)
        defer { watchdog.cancel() }
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("\(executable.lastPathComponent) 采集失败（\(process.terminationStatus)）。", "\(executable.lastPathComponent) capture failed with exit code \(process.terminationStatus)."))
        }
        return bytes
    }
}
