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
    public let engineName: String?
    public let engineKind: RuntimeKind?
    public let configuration: PerformanceConfiguration
    public let duration: Int
    public let inputMilliseconds: Double?
    public let metrics: BenchmarkMetrics

    public init(scene: String, condition: CacheCondition, engine: String, engineName: String? = nil, engineKind: RuntimeKind? = nil,
                configuration: PerformanceConfiguration,
                duration: Int, inputMilliseconds: Double?, metrics: BenchmarkMetrics) {
        id = UUID()
        date = Date()
        self.scene = scene
        self.condition = condition
        self.engine = engine
        self.engineName = engineName
        self.engineKind = engineKind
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
            if let index = groups.firstIndex(where: { $0[0].engine == run.engine && $0[0].configuration == run.configuration }) {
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
    private static let benchmarkLock = NSLock()

    var benchmarkDirectory: URL { logsDirectory.appendingPathComponent("Benchmarks", isDirectory: true) }

    func frameCaptureURL(for id: UUID) -> URL { frameChannel(id, suffix: "frames") }
    func liveFrameURL(for id: UUID) -> URL { frameChannel(id, suffix: "live") }
    func liveControlURL(for id: UUID) -> URL { frameChannel(id, suffix: "control") }

    private func frameChannel(_ id: UUID, suffix: String) -> URL {
        cacheDirectory.appendingPathComponent("RunRecords", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).\(suffix)")
    }

    func benchmarkRuns(for id: UUID) throws -> [BenchmarkRun] {
        Self.benchmarkLock.lock()
        defer { Self.benchmarkLock.unlock() }
        return try readBenchmarkHistory(id).filter { $0.date >= Date().addingTimeInterval(-Self.diagnosticRetention) }
    }

    func appendBenchmark(_ run: BenchmarkRun, for id: UUID) throws -> [BenchmarkRun] {
        Self.benchmarkLock.lock()
        defer { Self.benchmarkLock.unlock() }
        let limit = Date().addingTimeInterval(-Self.diagnosticRetention)
        let saved = [run] + (try readBenchmarkHistory(id)).filter { $0.date >= limit }
        try saveBenchmarkHistory(saved, for: id)
        return saved
    }

    internal func pruneBenchmarkHistory(before limit: Date) {
        Self.benchmarkLock.lock()
        defer { Self.benchmarkLock.unlock() }
        let files = FileManager.default
        var ids: Set<UUID> = []
        for folder in [benchmarkDirectory, legacyBenchmarkDirectory] {
            let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
            let items = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for item in items where item.pathExtension == "json" {
                if let id = UUID(uuidString: item.deletingPathExtension().lastPathComponent) { ids.insert(id) }
            }
        }
        for id in ids {
            guard let history = try? readBenchmarkHistory(id) else { continue }
            let kept = history.filter { $0.date >= limit }
            if kept.count != history.count || files.fileExists(atPath: benchmarkURL(id, in: legacyBenchmarkDirectory).path) {
                try? saveBenchmarkHistory(kept, for: id)
            }
        }
    }

    private var legacyBenchmarkDirectory: URL {
        configurationDirectory.appendingPathComponent("Benchmarks", isDirectory: true)
    }

    private func benchmarkURL(_ id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent("\(id.uuidString).json")
    }

    private func readBenchmarkHistory(_ id: UUID) throws -> [BenchmarkRun] {
        var runs: [BenchmarkRun] = []
        for folder in [benchmarkDirectory, legacyBenchmarkDirectory] {
            if FileManager.default.fileExists(atPath: folder.path) {
                let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
            }
            let path = benchmarkURL(id, in: folder)
            guard FileManager.default.fileExists(atPath: path.path) else { continue }
            let values = try path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
            runs += try JSONDecoder().decode([BenchmarkRun].self, from: Data(contentsOf: path))
        }
        var seen: Set<UUID> = []
        return runs.filter { seen.insert($0.id).inserted }.sorted { $0.date > $1.date }
    }

    private func saveBenchmarkHistory(_ runs: [BenchmarkRun], for id: UUID) throws {
        let files = FileManager.default
        let path = benchmarkURL(id, in: benchmarkDirectory)
        if !runs.isEmpty {
            try files.createDirectory(at: benchmarkDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(runs).write(to: path, options: .atomic)
        } else if files.fileExists(atPath: path.path) {
            try files.removeItem(at: path)
        }
        let legacy = benchmarkURL(id, in: legacyBenchmarkDirectory)
        if files.fileExists(atPath: legacy.path) { try files.removeItem(at: legacy) }
    }
}

public enum VulkanFrameCapture {
    public static func start(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url, options: .atomic)
    }

    public static func frames(at url: URL, pid: Int32, from start: Date, to end: Date) -> [Double] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let tailSize: UInt64 = 16 * 1024 * 1024
        guard let size = try? handle.seekToEnd() else { return [] }
        let offset = size > tailSize ? size - tailSize : 0
        do { try handle.seek(toOffset: offset) } catch { return [] }
        guard let data = try? handle.read(upToCount: Int(tailSize)) else { return [] }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").dropFirst(offset == 0 ? 0 : 1)
        var streams: [UInt64: [Double]] = [:]
        for line in lines {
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

    public static func gamePID(entry: AppEntry, store: LibraryStore, launchedPID: Int32?, runtime: WineRuntime? = nil) throws -> Int32 {
        let executable = URL(fileURLWithPath: entry.executablePath).resolvingSymlinksInPath()
        let prefix = runtime?.kind == .gamePortingToolkit ? store.toolkitBottle(for: entry)
            : store.initializedBottle(containing: executable) ?? store.bottleURL(for: entry.id, name: entry.name)
        let install = entry.steamGame.map { URL(fileURLWithPath: $0.installationPath).resolvingSymlinksInPath().pathComponents }
        let output = try run(URL(fileURLWithPath: "/bin/ps"), ["-axww", "-o", "pid=,comm="])
        let lines = String(decoding: output, as: UTF8.self).split(separator: "\n")
        var gamePIDs: [Int32] = []
        var toolkitPID: Int32?
        for line in lines {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]), pid > 1 else { continue }
            // The GPTK preloader may retain its native command name after exec.
            if runtime?.kind == .gamePortingToolkit, pid == launchedPID { toolkitPID = pid }
            guard let path = WinePaths.hostURL(String(fields[1]), prefix: prefix)?.resolvingSymlinksInPath() else { continue }
            if let install {
                let name = path.lastPathComponent.lowercased()
                if path.pathComponents.starts(with: install), name.hasSuffix(".exe"),
                   !name.hasPrefix("unitycrashhandler"), !name.hasSuffix("crashreportclient.exe") { gamePIDs.append(pid) }
            } else if path.path == executable.path, launchedPID == nil || launchedPID == pid {
                return pid
            }
        }
        if let pid = gamePIDs.first ?? toolkitPID { return pid }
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
        let expectedSeconds = floor(end.timeIntervalSince1970) - ceil(start.timeIntervalSince1970)
        var best: BenchmarkMetrics?
        for trace in traces.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            let bytes = try run(tool, ["overview", "--json", "--predicate", "pid == \(pid)", trace.path])
            if let metrics = try parse(bytes, expectedPID: pid, expectedSeconds: expectedSeconds),
               metrics.frameCount > (best?.frameCount ?? 0) {
                best = metrics
            }
        }
        guard let best, best.frameCount >= 30, best.fps > 0 else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("有效画面不足。请等加载结束，保持游戏在前台再录一次。", "Insufficient frame coverage. Let loading finish and keep the game in front while recording."))
        }
        return best
    }

    static func parse(_ bytes: Data, expectedPID: Int32, expectedSeconds: Double? = nil) throws -> BenchmarkMetrics? {
        let json = try JSONSerialization.jsonObject(with: bytes)
        let processes = (json as? [[String: Any]]) ?? (json as? [String: Any]).map { [$0] } ?? []
        let layers = processes.filter { ($0["PID"] as? Int32) == expectedPID }
            .flatMap { $0["Layers"] as? [[String: Any]] ?? [] }
        return layers.compactMap { layer -> BenchmarkMetrics? in
            guard let metrics = metrics(for: layer) else { return nil }
            // Metal can report a short, fast burst followed by a paused window.
            // Do not rank that burst against a full run.
            if let expectedSeconds {
                let total = layer["Total Session Stats"] as? [String: Any]
                let active = total?["Time Active (sec)"] as? Double ?? Double(metrics.frameCount) / metrics.fps
                guard expectedSeconds > 0, active >= expectedSeconds * 0.8 else { return nil }
            }
            return metrics
        }.max(by: { $0.frameCount < $1.frameCount })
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
