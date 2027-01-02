import Foundation

public struct PerformanceSnapshot: Encodable, Sendable {
    public enum Phase: String, Sendable, Encodable {
        case measuring, testing, tuned, reverted, belowTarget, lowLatency, monitoring
    }

    public let framesPerSecond: Double
    public let p95Milliseconds: Double
    public let frameLimit: Int?
    public let phase: Phase
}

public final class SteamAdaptiveMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.winlift.steam-frames", qos: .utility)
    private let session: AdaptiveSession
    private let live: URL
    private let handle: FileHandle
    private let timer: DispatchSourceTimer
    private let entry: AppEntry
    private let store: LibraryStore
    private let onExit: @Sendable () -> Void
    private let pollingSeconds: Int
    private var attachedPID: Int32?
    private var misses = 0
    private var stopped = false

    public static func shouldStart(for entry: AppEntry, store: LibraryStore) -> Bool {
        let config = PerformanceConfiguration(entry: entry)
        if config.adaptive || config.settings.vulkanTiming { return true }
        guard config.settings.adaptiveFontClarity == true, ProcessInfo.processInfo.environment["FREETYPE_PROPERTIES"] == nil else { return false }
        return GraphicsPlan.resolve(entry, enabled: (try? store.loadSettings().automaticGraphics) ?? true).mayPresentWithVulkan
    }

    public init(entry: AppEntry, runtime: WineRuntime, store: LibraryStore,
                onExit: @escaping @Sendable () -> Void,
                onFontClarity: @escaping @Sendable (String) -> Void = { _ in },
                report: @escaping @Sendable (PerformanceSnapshot) -> Void) throws {
        guard entry.steamGame != nil, let layer = RuntimeDiscovery.adaptiveLayer(for: runtime) else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("Steam 帧时间监测需要内置 Vulkan 调度模块。", "Steam frame timing requires the bundled Vulkan pacing layer."))
        }
        self.entry = entry
        self.store = store
        self.onExit = onExit
        let settings = PerformanceConfiguration(entry: entry)
        let graphics = GraphicsPlan.resolve(entry, enabled: (try? store.loadSettings().automaticGraphics) ?? true)
        let fontClarity = AdaptiveFontClarity(entry: entry, runtime: runtime, store: store, graphics: graphics)
        pollingSeconds = settings.adaptive && !settings.lowLatency ? settings.settings.pacingIntensity.sampleSeconds : 1
        live = store.liveFrameURL(for: entry.id)
        let location = live
        try VulkanFrameCapture.start(at: location)
        do {
            session = try AdaptiveSession(entry: entry, runtime: runtime, layer: layer, root: store.root,
                                          monitoringOnly: entry.adaptivePerformance != true,
                                          controlPath: store.liveControlURL(for: entry.id), fontClarity: fontClarity,
                                          onFontClarity: { onFontClarity(AdaptiveFontClarity.notice(sharpen: $0)) }, report: report)
            handle = try FileHandle(forReadingFrom: location)
        } catch {
            try? FileManager.default.removeItem(at: location)
            throw error
        }
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(pollingSeconds), leeway: .milliseconds(150))
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
    }

    public func stop() { queue.async { [self] in finish() } }

    private func poll() {
        if attachedPID == nil || (misses > 0 && misses.isMultiple(of: 3)) {
            attachedPID = try? MetalBenchmark.gamePID(entry: entry, store: store, launchedPID: nil)
            if let attachedPID { session.attach(to: attachedPID) }
        }
        let bytes = (try? handle.read(upToCount: 32768)) ?? Data()
        if bytes.isEmpty { misses += 1 }
        else {
            misses = 0
            session.consume(String(decoding: bytes, as: UTF8.self))
        }
        if misses >= 90 / pollingSeconds { finish() }
    }

    private func finish() {
        guard !stopped else { return }
        stopped = true
        timer.cancel()
        try? handle.close()
        try? FileManager.default.removeItem(at: live)
        session.finish()
        onExit()
    }
}

struct FrameStream: Hashable {
    let pid: Int
    let id: UInt64
}

// stdout also carries arbitrary application logs. Only collect short lines
// beginning with the protocol marker, including when it spans pipe reads.
struct FrameSampleReader {
    private static let marker = Array("WINLIFT_FRAME_V1 ".utf8)
    private var line = [UInt8]()
    private var skipping = false

    mutating func read(_ chunk: String) -> [PresentSample] {
        var samples = [PresentSample]()
        var bytes = chunk.utf8[...]
        while !bytes.isEmpty {
            let newline = bytes.firstIndex(of: 10)
            let fragment = bytes[..<(newline ?? bytes.endIndex)]
            if !skipping {
                let prefix = Self.marker.dropFirst(line.count)
                if line.count + fragment.count > 256 ||
                    !fragment.prefix(prefix.count).elementsEqual(prefix.prefix(fragment.count)) {
                    skipping = true
                } else {
                    line.append(contentsOf: fragment)
                }
            }
            guard let newline else { break }
            if !skipping && line.count >= Self.marker.count {
                if line.last == 13 { line.removeLast() }
                if let sample = PresentSample(line: String(decoding: line, as: UTF8.self)[...]) {
                    samples.append(sample)
                }
            }
            line.removeAll(keepingCapacity: true)
            skipping = false
            bytes = bytes[bytes.index(after: newline)...]
        }
        return samples
    }
}

struct PresentSample {
    let stream: FrameStream
    let count: Int
    let mean: Double
    let p95: Double
    let cap: Int

    init?(line: Substring) {
        guard line.hasPrefix("WINLIFT_FRAME_V1 ") else { return nil }
        let fields = line.split(separator: " ", maxSplits: 7)
        guard fields.count == 7, fields[0] == "WINLIFT_FRAME_V1",
              let pid = Int(fields[1]), pid > 0,
              let id = UInt64(fields[2]), id > 0,
              let count = Int(fields[3]), (8...320).contains(count),
              let mean = Int(fields[4]), (500...1_000_000).contains(mean),
              let p95 = Int(fields[5]), (500...1_000_000).contains(p95),
              let cap = Int(fields[6]), cap == 0 || (30...240).contains(cap) else { return nil }
        stream = FrameStream(pid: pid, id: id)
        self.count = count
        self.mean = Double(mean) / 1000
        self.p95 = Double(p95) / 1000
        self.cap = cap
    }
}

private struct FrameWindow {
    let mean: Double
    let p95: Double
    var fps: Double { 1000 / mean }
    var variation: Double { p95 / mean }

    init(_ samples: [PresentSample]) {
        let count = samples.reduce(0) { $0 + $1.count }
        mean = samples.reduce(0) { $0 + $1.mean * Double($1.count) } / Double(count)
        let sorted = samples.map(\.p95).sorted()
        p95 = sorted[sorted.count / 2]
    }
}

struct PacingController {
    private enum Phase {
        case measuring
        case testing(cap: Int, baseline: FrameWindow)
        case tuned(cap: Int, baseline: FrameWindow)
        case reverted
        case belowTarget
    }

    private static let limits = [30, 36, 40, 45, 48, 50, 60, 72, 80, 90, 100, 120, 144]
    private static let targetLimits = Array(Set(limits + GameSettings.frameRateTargets)).sorted()
    private let target: Int?
    private let intensity: AdaptiveIntensity
    private var phase: Phase = .measuring
    private var windows: [PresentSample] = []
    private var warmup = 0
    private var belowTargetCount = 0
    private var recoveryCount = 0
    private var tunedChecks = 0
    private var rejectedCaps = Set<Int>()
    private(set) var requestedCap = 0
    private(set) var learnedCap: Int?

    init(settings: GameSettings = GameSettings(), learnedCap: Int? = nil) {
        target = settings.frameRateTarget
        intensity = settings.pacingIntensity
        self.learnedCap = learnedCap
    }

    mutating func ingest(_ sample: PresentSample) -> PerformanceSnapshot {
        let fps = 1000 / sample.mean
        if sample.cap == requestedCap {
            collect(sample, fps: fps)
        }

        let displayPhase: PerformanceSnapshot.Phase = switch phase {
        case .measuring: .measuring
        case .testing: .testing
        case .tuned: .tuned
        case .reverted: .reverted
        case .belowTarget: .belowTarget
        }
        return PerformanceSnapshot(framesPerSecond: fps, p95Milliseconds: sample.p95,
                                   frameLimit: sample.cap == 0 ? nil : sample.cap, phase: displayPhase)
    }

    private var measurementWindows: Int {
        switch intensity {
        case .low: 14
        case .standard: 12
        case .high: 8
        }
    }

    private func meetsTarget(_ fps: Double) -> Bool {
        // Allow fractional refresh rates and rounding at the target.
        target.map { fps >= Double($0) * 0.99 } ?? true
    }

    private mutating func collect(_ sample: PresentSample, fps: Double) {
        if case .belowTarget = phase {
            recoveryCount = meetsTarget(fps) ? recoveryCount + 1 : 0
            if recoveryCount >= measurementWindows / 2 {
                phase = .measuring
                belowTargetCount = 0
            }
            return
        }
        belowTargetCount = meetsTarget(fps) ? 0 : belowTargetCount + 1
        if belowTargetCount >= 2 {
            if requestedCap > 0 { revert(requestedCap) }
            phase = .belowTarget
            recoveryCount = 0
            windows.removeAll(keepingCapacity: true)
            return
        }
        if warmup > 0 {
            warmup -= 1
            return
        }
        windows.append(sample)
        let required = switch phase {
        case .measuring, .tuned: measurementWindows
        case .testing: measurementWindows - 2
        case .reverted: measurementWindows * 2
        case .belowTarget: measurementWindows
        }
        if windows.count >= required {
            evaluate(FrameWindow(windows))
            windows.removeAll(keepingCapacity: true)
        }
    }

    private mutating func evaluate(_ window: FrameWindow) {
        switch phase {
        case .measuring, .reverted:
            let threshold = switch intensity {
            case .low: 1.50
            case .standard: 1.35
            case .high: 1.25
            }
            guard window.variation >= threshold else { phase = .measuring; return }
            let limits = target == nil ? Self.limits : Self.targetLimits
            let candidates = limits.filter {
                Double($0) >= window.fps * 0.80 && Double($0) <= window.fps * 0.94
                    && $0 >= (target ?? 0) && !rejectedCaps.contains($0)
            }
            guard let highest = candidates.last else { phase = .measuring; return }
            let preferred = learnedCap.flatMap {
                candidates.contains($0) && (target == nil || Double($0) >= Double(highest) * 0.97) ? $0 : nil
            }
            let cap = preferred ?? highest
            requestedCap = cap
            warmup = 2
            phase = .testing(cap: cap, baseline: window)
        case .testing(let cap, let baseline):
            if meetsTarget(window.fps), window.p95 <= baseline.p95 * 0.90, window.variation <= baseline.variation * 0.88,
               window.fps >= baseline.fps * 0.78, window.fps <= Double(cap) * 1.05 {
                learnedCap = cap
                tunedChecks = 0
                phase = .tuned(cap: cap, baseline: baseline)
            } else {
                revert(cap)
            }
        case .tuned(let cap, let baseline):
            if window.p95 > baseline.p95 * 1.12 || window.fps < Double(cap) * 0.80 {
                revert(cap)
            } else if target != nil {
                tunedChecks += 1
                if tunedChecks >= 4 {
                    // Recheck the uncapped baseline when the workload has had time to change.
                    requestedCap = 0
                    warmup = 2
                    phase = .measuring
                }
            }
        case .belowTarget:
            break
        }
    }

    private mutating func revert(_ cap: Int) {
        rejectedCaps.insert(cap)
        if learnedCap == cap { learnedCap = nil }
        requestedCap = 0
        warmup = 2
        phase = .reverted
    }
}

final class AdaptiveSession: @unchecked Sendable {
    private struct Profile: Codable {
        let fingerprint: String
        var learnedCap: Int?
        var measuredFrames: Int
    }

    static let layerName = "VK_LAYER_WINLIFT_frame_pacing"
    private let lock = NSLock()
    private let control: URL?
    private let monitoringPhase: PerformanceSnapshot.Phase
    private let profileURL: URL
    private let report: @Sendable (PerformanceSnapshot) -> Void
    private let onFontClarity: @Sendable (Bool) -> Void
    private let settings: GameSettings
    private var fontClarity: AdaptiveFontClarity?
    private var profile: Profile
    private var controller: PacingController
    private var reader = FrameSampleReader()
    private var stream: FrameStream?
    private var candidate: FrameStream?
    private var candidateCount = 0
    private var lastSample = ProcessInfo.processInfo.systemUptime
    private var lastSaved = ProcessInfo.processInfo.systemUptime
    private var stopped = false
    private var targetPID: Int?
    let layer: URL

    init(entry: AppEntry, runtime: WineRuntime, layer: URL, root: URL,
         monitoringOnly: Bool = false, controlPath: URL? = nil,
         fontClarity: AdaptiveFontClarity? = nil,
         onFontClarity: @escaping @Sendable (Bool) -> Void = { _ in },
         report: @escaping @Sendable (PerformanceSnapshot) -> Void) throws {
        self.layer = layer
        self.report = report
        self.fontClarity = fontClarity
        self.onFontClarity = onFontClarity
        settings = entry.gameSettings ?? GameSettings()
        let folder = LibraryStore(root: root).configurationDirectory.appendingPathComponent("Performance", isDirectory: true)
        monitoringPhase = entry.lowInputLatency == true ? .lowLatency : .monitoring
        if entry.lowInputLatency == true || monitoringOnly {
            control = nil
        } else {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = controlPath ?? LibraryStore(root: root).liveControlURL(for: UUID())
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            control = path
        }
        let profileURL = folder.appendingPathComponent("\(entry.id.uuidString).json")
        self.profileURL = profileURL
        let files = [URL(fileURLWithPath: entry.executablePath), runtime.executableURL.resolvingSymlinksInPath(),
                     layer.appendingPathComponent("libWinLiftFramePacing.dylib")]
        let fingerprint = files.map { url -> String in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return "\(url.path):\(values?.fileSize ?? 0):\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: "|")
        let previous = control.flatMap { _ in try? Data(contentsOf: profileURL) }
            .flatMap { try? JSONDecoder().decode(Profile.self, from: $0) }
        let loaded = previous.flatMap { $0.fingerprint == fingerprint ? $0 : nil }
        profile = loaded ?? Profile(fingerprint: fingerprint, learnedCap: nil, measuredFrames: 0)
        controller = PacingController(settings: settings, learnedCap: loaded?.learnedCap)
    }

    func launchEnvironment(_ original: [String: String]) -> [String: String] {
        var env = original
        let pathKey = (env["VK_LAYER_PATH"]?.isEmpty == false) ? "VK_LAYER_PATH" : "VK_ADD_LAYER_PATH"
        env[pathKey] = ([layer.path] + (env[pathKey].map { [$0] } ?? [])).joined(separator: ":")
        env["VK_INSTANCE_LAYERS"] = ([Self.layerName] + (env["VK_INSTANCE_LAYERS"].map { [$0] } ?? [])).joined(separator: ":")
        env["WINLIFT_FRAME_CONTROL"] = control?.path
        env["WINLIFT_FRAME_SAMPLE_SECONDS"] = control.map { _ in String(settings.pacingIntensity.sampleSeconds) }
        return env
    }

    func attach(to pid: Int32) {
        lock.lock()
        defer { lock.unlock() }
        targetPID = Int(pid)
    }

    func consume(_ chunk: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        for sample in reader.read(chunk) { process(sample) }
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
        guard let control else { return }
        try? FileManager.default.removeItem(at: control)
        saveProfile()
    }

    private func process(_ sample: PresentSample) {
        guard sample.stream.pid == targetPID else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let changedStream = stream != sample.stream
        if changedStream {
            if stream != nil && now - lastSample < 4 { return }
            if candidate != sample.stream { candidate = sample.stream; candidateCount = 0 }
            candidateCount += 1
            guard candidateCount >= 3 else { return }
            stream = sample.stream
        }
        let idle = now - lastSample >= 4
        lastSample = now
        if changedStream || idle { fontClarity?.resetWindow() }
        if let sharpen = fontClarity?.ingest(sample) { onFontClarity(sharpen) }
        guard let control else {
            report(PerformanceSnapshot(framesPerSecond: 1000 / sample.mean, p95Milliseconds: sample.p95,
                                       frameLimit: nil, phase: monitoringPhase))
            return
        }
        if changedStream || idle {
            controller = PacingController(settings: settings, learnedCap: profile.learnedCap)
        }
        let snapshot = controller.ingest(sample)
        profile.measuredFrames += sample.count
        let changed = profile.learnedCap != controller.learnedCap
        profile.learnedCap = controller.learnedCap
        if controller.requestedCap > 0 {
            // The layer drops the limit if this process stops refreshing the lease.
            let expiry = Int(Date().timeIntervalSince1970) + 6
            try? Data("\(sample.stream.pid) \(sample.stream.id) \(controller.requestedCap) \(expiry)\n".utf8)
                .write(to: control, options: .atomic)
        } else if FileManager.default.fileExists(atPath: control.path) {
            try? FileManager.default.removeItem(at: control)
        }
        if changed || now - lastSaved >= 30 { saveProfile(); lastSaved = now }
        report(snapshot)
    }

    private func saveProfile() {
        guard profile.measuredFrames > 0, let data = try? JSONEncoder().encode(profile) else { return }
        try? data.write(to: profileURL, options: .atomic)
    }
}
