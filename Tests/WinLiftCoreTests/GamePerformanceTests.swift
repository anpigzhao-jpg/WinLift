import Foundation
import XCTest
@testable import WinLiftCore

final class GamePerformanceTests: XCTestCase {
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
