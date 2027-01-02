import Foundation
import XCTest
@testable import WinLiftCore

final class GamePerformanceTests: XCTestCase {
    func testShortMetalBurstCannotWinAFullBenchmark() throws {
        let data = Data(#"""
        [{"PID":82,"Layers":[
          {"Total Session Stats":{"Time Active (sec)":4,"Presented Frame Stats":{"Frame Count":800,"FPS":200}}},
          {"Total Session Stats":{"Time Active (sec)":11.8,"Presented Frame Stats":{"Frame Count":708,"FPS":60}}}
        ]}]
        """#.utf8)
        XCTAssertEqual(try MetalBenchmark.parse(data, expectedPID: 82, expectedSeconds: 12)?.fps, 60)
        XCTAssertNil(try MetalBenchmark.parse(data, expectedPID: 82, expectedSeconds: 30))
    }

    func testMetalCoverageFallbackUsesFrameCountAndRate() throws {
        let data = Data(#"""
        [{"PID":14,"Layers":[{"Total Session Stats":{"Presented Frame Stats":{"Frame Count":480,"FPS":60}}}]}]
        """#.utf8)
        XCTAssertNotNil(try MetalBenchmark.parse(data, expectedPID: 14, expectedSeconds: 10))
        XCTAssertNil(try MetalBenchmark.parse(data, expectedPID: 14, expectedSeconds: 11))
    }

    func testDX12TuningRespectsLowLatencyManualQueuesAndOverrides() {
        var entry = AppEntry(name: "Sample", executablePath: "/tmp/Sample.exe", architecture: .x64)
        let dx12 = GraphicsPlan(backend: .direct3D12, source: .imports)
        let unknown = GraphicsPlan(backend: .engineDefault, source: .engineDefault)
        let key = "VKD3D_SWAPCHAIN_PRESENT_MODE"
        func mode(_ graphics: GraphicsPlan, _ inherited: [String:String] = [:]) -> String? {
            PerformanceConfiguration(entry: entry).tuning(for: entry, graphics: graphics, inherited: inherited)[key]
        }
        XCTAssertNil(mode(dx12))
        XCTAssertNil(mode(unknown))
        entry.lowInputLatency = true
        XCTAssertNil(mode(dx12))
        entry.lowInputLatency = false
        var settings = GameSettings()
        for queue in [FrameQueue.engineDefault, .one, .two] {
            settings.queue = queue
            entry.gameSettings = settings
            XCTAssertNil(mode(dx12))
        }
        settings.queue = .immediate
        entry.gameSettings = settings
        XCTAssertEqual(mode(unknown), "IMMEDIATE")
        XCTAssertEqual(mode(dx12), "IMMEDIATE")
        XCTAssertNil(mode(dx12, [key: "MAILBOX"]))
        let root = FileManager.default.temporaryDirectory
        let runtime = WineRuntime(name: "Test", executableURL: root.appendingPathComponent("wine"), kind: .wine)
        let rules = GameRules.ruleLines(entry: entry, runtime: runtime, prefix: root, store: LibraryStore(root: root),
                                        graphics: dx12, cache: [:])
        XCTAssertTrue(rules.contains("exe=Sample.exe;env=VKD3D_SWAPCHAIN_PRESENT_MODE=IMMEDIATE"))
        XCTAssertFalse(rules.contains { $0.contains("VKD3D_SWAPCHAIN_LATENCY_FRAMES") })
        for api in [GraphicsBackend.direct3D9, .direct3D10, .direct3D11, .vulkan, .wineD3D] {
            XCTAssertNil(mode(GraphicsPlan(backend: api, source: .manual)))
        }
    }

    func testCompactTranslationIsPerExecutableAndOptIn() throws {
        var entry = AppEntry(name: "Sample", executablePath: "/tmp/Sample.exe", architecture: .x86)
        let graphics = GraphicsPlan(backend: .engineDefault, source: .engineDefault)
        let key = "FEX_MAXINST"
        func option(_ inherited: [String:String] = [:]) -> String? {
            PerformanceConfiguration(entry: entry).tuning(for: entry, graphics: graphics, inherited: inherited)[key]
        }
        var settings = GameSettings()
        let oldData = try JSONEncoder().encode(settings)
        XCTAssertNil(try JSONDecoder().decode(GameSettings.self, from: oldData).compactX86Blocks)
        XCTAssertNil(option())
        settings.compactX86Blocks = true
        entry.gameSettings = settings
        XCTAssertEqual(option(), "64")
        XCTAssertNil(option([key: "128"]))
        let root = FileManager.default.temporaryDirectory
        let runtime = WineRuntime(name: "Test", executableURL: root.appendingPathComponent("wine"), kind: .wine)
        let rules = GameRules.ruleLines(entry: entry, runtime: runtime, prefix: root, store: LibraryStore(root: root),
                                        graphics: graphics, cache: [:])
        XCTAssertTrue(rules.contains("exe=Sample.exe;env=FEX_MAXINST=64"))
        entry = AppEntry(name: "Sample", executablePath: "/tmp/Other.exe", architecture: .x64)
        entry.gameSettings = settings
        XCTAssertNil(option())
    }

    func testTranslationCacheUsesDirectoryForDirectAndSteamLaunches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let runtime = WineRuntime(name: "Test", executableURL: root.appendingPathComponent("wine"), kind: .wine)
        let prefix = store.bottleURL(for: UUID())
        let devices = prefix.appendingPathComponent("dosdevices")
        try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: devices.appendingPathComponent("z:"), withDestinationURL: root)
        var entry = AppEntry(name: "Example", executablePath: "/tmp/Example.exe", architecture: .x64)
        let off = GameRules.cacheSettings(entry: entry, runtime: runtime, prefix: prefix, store: store, fex: false)
        XCTAssertNil(off["FEX_DISKCACHEPATH"])
        XCTAssertNil(off["FEX_DISKCACHE"])
        let on = GameRules.cacheSettings(entry: entry, runtime: runtime, prefix: prefix, store: store, fex: true)
        let path = try XCTUnwrap(on["FEX_DISKCACHEPATH"])
        XCTAssertEqual(on["FEX_DISKCACHE"], "1")
        XCTAssertTrue(path.hasSuffix("\\FEX\\"))
        let graphics = GraphicsPlan(backend: .engineDefault, source: .manual)
        for selector in ["Example.exe", "steam:444"] {
            let rules = GameRules.ruleLines(entry: entry, runtime: runtime, prefix: prefix, store: store,
                                            graphics: graphics, cache: on)
            XCTAssertTrue(rules.contains("exe=\(selector);env=FEX_DISKCACHEPATH=\(path)"))
            entry.steamGame = SteamGame(appID: 444, installationPath: root.path)
        }
    }

    func testSteamDisplayChangesOnlyWhenTheBottleHasIdleProcesses() {
        let output = "\"Steam.exe\",\"120\",\"Console\"\r\n\"steamwebhelper.exe\",\"121\",\"Console\"\r\n\"lsass.exe\",\"124\",\"Console\"\r\n\"tasklist.exe\",\"130\",\"Console\"\r\n"
        let idle = SteamDisplay.Processes(output: output)
        XCTAssertTrue(idle.idle)
        XCTAssertTrue(idle.steamOpen)
        XCTAssertFalse(SteamDisplay.Processes(output: output + "\"Game.exe\",\"200\",\"Console\"\r\n").idle)
        XCTAssertFalse(SteamDisplay.Processes(output: "tasklist error").idle)

        let retina = #"""
        WINE REGISTRY Version 2

        [Control Panel\\Desktop] 0
        "LogPixels"=dword:000000c0

        [Software\\Wine\\Mac Driver] 0
        "RetinaMode"="y"
        """#
        XCTAssertTrue(SteamDisplay.retina.matches(Data(retina.utf8)))
        XCTAssertFalse(SteamDisplay.standard.matches(Data(retina.utf8)))
        XCTAssertTrue(SteamDisplay.standard.matches(Data("WINE REGISTRY Version 2\n".utf8)))
        XCTAssertTrue(SteamDisplay.standard.registry.contains("dword:00000060"))
        XCTAssertTrue(SteamDisplay.retina.registry.contains("dword:000000c0"))
    }

    func testSteamImportFindsInstalledManifestAndUsesItsExistingBottle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let prefix = store.bottleURL(for: UUID())
        let steam = prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam")
        let game = steam.appendingPathComponent("steamapps/common/Game")
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
        for file in ["system.reg", ".winlift-ready"] { try Data().write(to: prefix.appendingPathComponent(file)) }
        try Data(#""AppState" {"appid" "42" "name" "A Game" "installdir" "Game" "StateFlags" "4"}"#.utf8)
            .write(to: steam.appendingPathComponent("steamapps/appmanifest_42.acf"))
        try Data(#""AppState" {"appid" "43" "name" "Uninstalled" "installdir" "Game" "StateFlags" "2"}"#.utf8)
            .write(to: steam.appendingPathComponent("steamapps/appmanifest_43.acf"))
        let client = AppEntry(name: "steam", executablePath: steam.appendingPathComponent("steam.exe").path, architecture: .x64)
        let result = SteamLibrary.installedGames(client: client, store: store)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.steamGame?.appID, 42)
        XCTAssertEqual(result.first?.steamGame?.installationPath, game.resolvingSymlinksInPath().path)
    }

    func testMetalTraceUsesRequestedPIDAndLargestRenderingLayer() throws {
        let report = #"""
        [{"PID":7,"Layers":[{"Total Session Stats":{"Presented Frame Stats":{"Frame Count":1000,"FPS":98}}}]},
         {"PID":12,"Layers":[{"Total Session Stats":{"Presented Frame Stats":{"Frame Count":15,"FPS":15}}},
         {"Configuration Timeline":[{"Width (pixels)":1280,"Height (pixels)":720}],
          "Total Session Stats":{"Presented Frame Stats":{"Frame Count":900,"FPS":60,"On-GPU Walltime Stats":{"Average (ms)":7}},
          "Frame-On-Glass Interval Stats":{"Average (ms)":16,"Max (ms)":32}}}]}]
        """#
        let metrics = try XCTUnwrap(MetalBenchmark.parse(Data(report.utf8), expectedPID: 12))
        XCTAssertEqual(metrics.frameCount, 900)
        XCTAssertEqual(metrics.fps, 60)
        XCTAssertEqual(metrics.gpuMilliseconds, 7)
        XCTAssertEqual(metrics.width, 1280)
        XCTAssertNil(metrics.p99Milliseconds)
    }

    func testWineDrivePathsAcceptStandardAbsoluteDirectorySeparators() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dos = root.appendingPathComponent("dosdevices")
        let drive = root.appendingPathComponent("drive_c")
        try FileManager.default.createDirectory(at: dos, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dos.appendingPathComponent("c:"), withDestinationURL: drive)
        let expected = drive.resolvingSymlinksInPath().appendingPathComponent("Program Files/Game.exe").path
        XCTAssertEqual(WinePaths.hostURL(#"C:\Program Files\Game.exe"#, prefix: root)?.path, expected)
        XCTAssertNil(WinePaths.hostURL(#"C:Program Files\Game.exe"#, prefix: root))
        XCTAssertNil(WinePaths.hostURL(#"C:\..\Game.exe"#, prefix: root))
    }

    func testVulkanPercentilesKeepOutliersAndIgnoreOtherProcesses() throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: raw) }
        let normal = Array(repeating: "16000", count: 97) + ["300000", "310000", "330000"]
        let payload = "WINLIFT_RAW_V1 44 1 123.5 100 \(normal.joined(separator: " "))\n"
            + "WINLIFT_RAW_V1 45 1 123.5 1 90000\n"
        try Data(payload.utf8).write(to: raw)
        let samples = VulkanFrameCapture.frames(at: raw, pid: 44,
            from: Date(timeIntervalSince1970: 120), to: Date(timeIntervalSince1970: 125))
        var metrics = BenchmarkMetrics(frameCount: 100, fps: 59, gpuMilliseconds: nil,
                                       cpuMilliseconds: nil, nextDrawableWaitMilliseconds: nil,
                                       presentedIntervalMilliseconds: nil, worstPresentedIntervalMilliseconds: nil,
                                       gpuToDisplayMilliseconds: nil, width: nil, height: nil)
        metrics.addFrameIntervals(samples)
        XCTAssertEqual(metrics.p95Milliseconds, 16)
        XCTAssertEqual(metrics.p99Milliseconds, 310)
    }

    func testLegacyLowLatencyAndExplicitQueueChoices() {
        var entry = AppEntry(name: "Game", executablePath: "/tmp/Game.exe", architecture: .x64)
        XCTAssertFalse(PerformanceConfiguration(entry: entry).usesTwoFrames)
        entry.lowInputLatency = true
        XCTAssertTrue(PerformanceConfiguration(entry: entry).usesTwoFrames)
        var settings = GameSettings()
        settings.queue = .engineDefault
        entry.gameSettings = settings
        XCTAssertFalse(PerformanceConfiguration(entry: entry).usesTwoFrames)
        XCTAssertEqual(GameRules.escaped("a;%,\n"), "a%3B%25%2C%0A")
    }

    func testOneFrameQueueIsAppliedToDX12WithoutAffectingOtherBackends() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let runtime = WineRuntime(name: "Test Wine", executableURL: root.appendingPathComponent("wine"), kind: .wine)
        let prefix = store.bottleURL(for: UUID())
        var entry = AppEntry(name: "Game", executablePath: "/tmp/Game.exe", architecture: .x64)
        var settings = GameSettings()
        settings.queue = .one
        entry.gameSettings = settings
        let dx12 = GraphicsPlan(backend: .direct3D12, source: .manual)
        let dx11 = GraphicsPlan(backend: .direct3D11, source: .manual)
        let config = PerformanceConfiguration(entry: entry)
        XCTAssertEqual(config.queueLimit(for: dx12), 1)
        XCTAssertNil(config.queueLimit(for: dx11))
        XCTAssertTrue(GameRules.ruleLines(entry: entry, runtime: runtime, prefix: prefix, store: store, graphics: dx12, cache: [:])
            .contains("exe=Game.exe;env=VKD3D_SWAPCHAIN_LATENCY_FRAMES=1"))
        entry.steamGame = SteamGame(appID: 42, installationPath: root.path)
        XCTAssertTrue(GameRules.ruleLines(entry: entry, runtime: runtime, prefix: prefix, store: store, graphics: dx11, cache: [:])
            .contains("exe=steam:42;env=VKD3D_SWAPCHAIN_LATENCY_FRAMES"))
    }
}
