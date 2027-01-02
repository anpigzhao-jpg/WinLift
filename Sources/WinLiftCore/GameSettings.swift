import Foundation

public enum GraphicsBackend: String, Codable, CaseIterable, Sendable {
    case automatic, engineDefault, direct3D9, direct3D10, direct3D11, direct3D12, vulkan, wineD3D

    public var title: String {
        switch self {
        case .automatic: AppLanguage.text("按游戏自动选择", "Auto-select for Each Game")
        case .engineDefault: AppLanguage.text("引擎默认", "Engine Default")
        case .direct3D9: "DX9 / mtld3d"
        case .direct3D10: "DX10 / DXMT"
        case .direct3D11: "DX11 / DXMT"
        case .direct3D12: "DX12 / vkd3d-proton"
        case .vulkan: "Vulkan / KosmicKrisp"
        case .wineD3D: AppLanguage.text("WineD3D 兼容", "WineD3D Compatibility")
        }
    }
}

public enum MouseInput: String, Codable, CaseIterable, Sendable {
    case automatic, gameController, cursor

    public var title: String {
        switch self {
        case .automatic: AppLanguage.text("引擎默认", "Engine Default")
        case .gameController: AppLanguage.text("GameController 原始位移", "GameController Raw Movement")
        case .cursor: AppLanguage.text("macOS 光标位移", "macOS Pointer Movement")
        }
    }
}

public enum FrameQueue: String, Codable, CaseIterable, Sendable {
    case automatic, engineDefault, two, one, immediate

    public var title: String {
        switch self {
        case .automatic: AppLanguage.text("自动", "Automatic")
        case .immediate: AppLanguage.text("立即呈现", "Immediate Presentation")
        case .engineDefault: AppLanguage.text("引擎默认", "Engine Default")
        case .two: AppLanguage.text("最多 2 帧", "Up to 2 Frames")
        case .one: AppLanguage.text("最多 1 帧", "Up to 1 Frame")
        }
    }
}

public enum AdaptiveIntensity: String, Codable, CaseIterable, Sendable {
    case low, standard, high

    public var title: String {
        switch self {
        case .low: AppLanguage.text("低", "Low")
        case .standard: AppLanguage.text("标准", "Standard")
        case .high: AppLanguage.text("高", "High")
        }
    }

    var sampleSeconds: Int { self == .low ? 2 : 1 }
}

public struct GameSettings: Codable, Equatable, Sendable {
    public static let frameRateTargets = [30, 40, 45, 50, 60, 72, 75, 90, 100, 120, 144, 165, 180, 200, 240]

    public var backend: GraphicsBackend = .automatic
    public var mouse: MouseInput = .automatic
    public var queue: FrameQueue = .automatic
    public var metalHUD = false
    public var metalFX = false
    public var fexDiskCache = false
    public var backendDiagnostics: Bool = false
    public var vulkanTiming: Bool = false
    public var launchArguments = ""
    public var minimumFPS: Int?
    public var adaptiveIntensity: AdaptiveIntensity?
    public var adaptiveFontClarity: Bool?
    public var compactX86Blocks: Bool?

    public init() {}

    var frameRateTarget: Int? {
        minimumFPS.flatMap { (30...240).contains($0) ? $0 : nil }
    }

    var pacingIntensity: AdaptiveIntensity { adaptiveIntensity ?? .standard }

    var arguments: [String] {
        launchArguments.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\0", with: "")
        }.filter { !$0.isEmpty }
    }
}

public struct PerformanceConfiguration: Codable, Equatable, Sendable {
    public let settings: GameSettings
    public let lowLatency: Bool
    public let adaptive: Bool

    public init(entry: AppEntry) {
        settings = entry.gameSettings ?? GameSettings()
        lowLatency = entry.lowInputLatency == true
        adaptive = entry.adaptivePerformance == true
    }

    public var usesTwoFrames: Bool { settings.queue == .two || (lowLatency && settings.queue == .automatic) }

    func queueLimit(for graphics: GraphicsPlan) -> Int? {
        let canUseDX12 = graphics.backend == .direct3D12 || graphics.backend == .engineDefault
        switch settings.queue {
        case .one: return canUseDX12 ? 1 : nil
        case .two: return 2
        case .automatic: return lowLatency && canUseDX12 ? 2 : nil
        case .engineDefault, .immediate: return nil
        }
    }

    // Keep frame latency and presentation mode separate. An explicit
    // one/two-frame queue must never silently override vertical sync.
    func tuning(for entry: AppEntry, graphics: GraphicsPlan,
                inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        guard !entry.isSteamClient, !entry.isSteamInstaller else { return [:] }
        var result: [String: String] = [:]
        let confirmed = graphics.backend == .direct3D12
        let requested = settings.queue == .immediate && (confirmed || graphics.backend == .engineDefault)
        if requested && inherited["VKD3D_SWAPCHAIN_PRESENT_MODE"] == nil {
            result["VKD3D_SWAPCHAIN_PRESENT_MODE"] = "IMMEDIATE"
        }
        // A launcher can have a different bitness from the game it starts.
        // Match the executable in compatdb, never export this to the whole bottle.
        if entry.steamGame == nil, entry.architecture == .x86, settings.compactX86Blocks == true,
           inherited["FEX_MAXINST"] == nil {
            result["FEX_MAXINST"] = "64"
        }
        return result
    }
}

enum GameRules {
    private static let steamRulesLock = NSLock()

    static func file(for prefix: URL, store: LibraryStore) -> URL {
        store.configurationDirectory.appendingPathComponent("EngineRules", isDirectory: true)
            .appendingPathComponent(prefix.lastPathComponent + ".rules")
    }

    static func writeSteamRules(prefix: URL, store: LibraryStore, runtime: WineRuntime,
                                replacing entry: AppEntry? = nil, runFolders: [UUID: URL] = [:]) throws -> URL {
        steamRulesLock.lock()
        defer { steamRulesLock.unlock() }
        let url = file(for: prefix, store: store)
        let automatic = (try? store.loadSettings().automaticGraphics) ?? true
        var entries = try store.load()
        if let entry {
            entries.removeAll { $0.id == entry.id }
            entries.append(entry)
        }
        let engineKey = WorkspacePaths.engineKey(for: runtime)
        let driveMappings = WinePaths.DriveMappings(prefix: prefix)
        var matchingClients: [String: Bool] = [:]
        var lines: [String] = []
        for game in entries where game.steamGame != nil {
            let client = game.executablePath
            let matches = matchingClients[client] ?? (store.initializedBottle(containing: URL(fileURLWithPath: client))?.path == prefix.path)
            matchingClients[client] = matches
            guard matches else { continue }
            let graphics = GraphicsPlan.resolve(game, enabled: automatic)
            let folder = runFolders[game.id].flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            let cache = cacheSettings(entry: game, runtime: runtime, prefix: prefix, store: store,
                                      fex: game.gameSettings?.fexDiskCache == true, engineKey: engineKey, driveMappings: driveMappings)
            lines += ruleLines(entry: game, runtime: runtime, prefix: prefix, store: store,
                               graphics: graphics, runFolder: folder, cache: cache, driveMappings: driveMappings)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(lines.joined(separator: "\n").utf8)
        if (try? Data(contentsOf: url)) != data { try data.write(to: url, options: .atomic) }
        return url
    }

    static func ruleLines(entry: AppEntry, runtime: WineRuntime, prefix: URL, store: LibraryStore,
                          graphics: GraphicsPlan, runFolder: URL? = nil, cache: [String: String]? = nil,
                          driveMappings: WinePaths.DriveMappings? = nil) -> [String] {
        let name = URL(fileURLWithPath: entry.executablePath).lastPathComponent
        guard !name.isEmpty, name != "*", !name.lowercased().hasPrefix("steam:") else { return [] }
        let matcher = entry.steamGame.map { "steam:\($0.appID)" } ?? name
        let selector = "exe=\(escaped(matcher))"
        let config = PerformanceConfiguration(entry: entry)
        let settings = config.settings
        var switches = graphics.switches
        switch settings.mouse {
        case .automatic: break
        case .gameController: switches.append("gcmouse=true")
        case .cursor: switches.append("gcmouse=false")
        }
        if settings.metalHUD { switches.append("metal_hud=true") }

        var options = cache ?? cacheSettings(entry: entry, runtime: runtime, prefix: prefix, store: store,
                                             fex: settings.fexDiskCache, driveMappings: driveMappings)
        let fontClarity = AdaptiveFontClarity(entry: entry, runtime: runtime, store: store, graphics: graphics)
        if graphics.mayPresentWithVulkan, (name.lowercased() != "steam.exe" || entry.steamGame != nil),
           config.adaptive || settings.vulkanTiming || fontClarity != nil, let layer = RuntimeDiscovery.adaptiveLayer(for: runtime) {
            if config.adaptive || settings.vulkanTiming {
                options["WINLIFT_FRAME_RAW_PATH"] = (runFolder?.appendingPathComponent("frames.log")
                    ?? store.frameCaptureURL(for: entry.id)).path
            }
            if fontClarity?.sharpen == true {
                options["FREETYPE_PROPERTIES"] = AdaptiveFontClarity.freeTypeProperties
            }
            if entry.steamGame != nil {
                options["VK_ADD_LAYER_PATH"] = layer.path
                options["VK_INSTANCE_LAYERS"] = AdaptiveSession.layerName
                options["WINLIFT_FRAME_LIVE_PATH"] = store.liveFrameURL(for: entry.id).path
                if config.adaptive && !config.lowLatency {
                    options["WINLIFT_FRAME_CONTROL"] = store.liveControlURL(for: entry.id).path
                    options["WINLIFT_FRAME_SAMPLE_SECONDS"] = String(settings.pacingIntensity.sampleSeconds)
                }
            }
        }
        if settings.metalHUD {
            options["MTL_HUD_ELEMENTS"] = "device,layersize,fps,frameinterval,gputime,presentdelay,frameintervalgraph"
        }
        if settings.backendDiagnostics {
            options["VKD3D_DEBUG"] = "info"
            options["DXMT_LOG_LEVEL"] = "info"
            if let diagnostics = runFolder?.appendingPathComponent("Backend", isDirectory: true),
               (try? FileManager.default.createDirectory(at: diagnostics, withIntermediateDirectories: true)) != nil {
                options["DXMT_LOG_PATH"] = diagnostics.path
                options["VKD3D_LOG_FILE"] = (driveMappings ?? WinePaths.DriveMappings(prefix: prefix))
                    .windowsPath(diagnostics.appendingPathComponent("vkd3d.log"))
            }
        }
        if settings.metalFX {
            options["DXMT_METALFX_SPATIAL_SWAPCHAIN"] = "1"
            options["DXMT_CONFIG"] = "d3d11.metalSpatialUpscaleFactor=1.25;"
        }
        let queueLimit = config.queueLimit(for: graphics)
        options.merge(config.tuning(for: entry, graphics: graphics)) { original, _ in original }
        if let queueLimit, name.lowercased() != "steam.exe" || entry.steamGame != nil {
            options["VKD3D_SWAPCHAIN_LATENCY_FRAMES"] = String(queueLimit)
        }
        var lines = switches.isEmpty ? [] : [[selector] + switches].map { $0.joined(separator: ";") }
        lines += options.sorted { $0.key < $1.key }.map { "\(selector);env=\($0.key)=\(escaped($0.value))" }
        if entry.steamGame != nil && queueLimit == nil {
            lines.append("\(selector);env=VKD3D_SWAPCHAIN_LATENCY_FRAMES")
        }
        return lines
    }

    static func cacheSettings(entry: AppEntry, runtime: WineRuntime, prefix: URL, store: LibraryStore, fex: Bool,
                              engineKey: String? = nil, driveMappings: WinePaths.DriveMappings? = nil) -> [String: String] {
        let root = WorkspacePaths.renderingCache(for: entry, engineKey: engineKey ?? WorkspacePaths.engineKey(for: runtime), root: store.root)
        let files = FileManager.default
        let drives = driveMappings ?? WinePaths.DriveMappings(prefix: prefix)
        func folder(_ name: String) -> URL? {
            let path = root.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            if files.fileExists(atPath: path.path, isDirectory: &isDirectory) {
                return isDirectory.boolValue ? path : nil
            }
            do {
                try files.createDirectory(at: path, withIntermediateDirectories: true)
                return path
            } catch { return nil }
        }
        var options: [String: String] = [
            "MESA_SHADER_CACHE_DIR": folder("Mesa")?.path,
            "MESA_SHADER_CACHE_MAX_SIZE": "512M",
            "DXMT_SHADER_CACHE_PATH": folder("DXMT")?.path,
            "VKD3D_SHADER_CACHE_PATH": folder("VKD3D").flatMap(drives.windowsPath)
        ].compactMapValues { $0 }
        if fex, let directory = folder("FEX").flatMap(drives.windowsPath) {
            options["FEX_DISKCACHE"] = "1"
            // FEX concatenates the build identifier directly onto this path.
            options["FEX_DISKCACHEPATH"] = directory.hasSuffix("\\") ? directory : directory + "\\"
        }
        return options
    }

    static func escaped(_ value: String) -> String {
        let escapes: [Unicode.Scalar: String] = ["%": "%25", ";": "%3B", ",": "%2C", "\r": "%0D", "\n": "%0A", "\0": "%00"]
        return value.unicodeScalars.map { escapes[$0] ?? String($0) }.joined()
    }
}
