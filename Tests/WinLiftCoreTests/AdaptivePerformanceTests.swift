import XCTest
@testable import WinLiftCore

final class AdaptivePerformanceTests: XCTestCase {
    func testFrameReaderAcceptsEverySplitAndIgnoresUnrelatedLogs() {
        let row = "WINLIFT_FRAME_V1 123 9 60 16500 17500 60\r\n"
        for index in 0...row.count {
            var reader = FrameSampleReader()
            let first = reader.read("中文日志\n" + row.prefix(index))
            let second = reader.read(String(row.dropFirst(index)))
            let samples = first + second
            XCTAssertEqual(samples.count, 1)
            XCTAssertEqual(samples.first?.stream.pid, 123)
            XCTAssertEqual(samples.first?.p95, 17.5)
        }
        var reader = FrameSampleReader()
        XCTAssertTrue(reader.read("WINLIFT_FRAME_V1 " + String(repeating: "x", count: 131072)).isEmpty)
        XCTAssertTrue(reader.read(row + "other text" + row).isEmpty)
        XCTAssertEqual(reader.read(row + row).count, 2)
    }

    func testStableFramesKeepOriginalPacing() {
        var controller = PacingController()
        feed(&controller, mean: 16_667, p95: 17_200, cap: 0, times: 30)
        XCTAssertEqual(controller.requestedCap, 0)
        XCTAssertNil(controller.learnedCap)
    }

    func testVerifiedImprovementIsRemembered() {
        var controller = PacingController()
        feed(&controller, mean: 12_500, p95: 22_000, cap: 0, times: 12)
        XCTAssertEqual(controller.requestedCap, 72)
        feed(&controller, mean: 13_900, p95: 16_000, cap: 72, times: 12)
        XCTAssertEqual(controller.learnedCap, 72)

        var nextRun = PacingController(learnedCap: controller.learnedCap)
        feed(&nextRun, mean: 11_700, p95: 22_000, cap: 0, times: 12)
        XCTAssertEqual(nextRun.requestedCap, 72)
    }

    func testRejectsUnconfirmedAndRegressiveLimits() {
        var controller = PacingController(learnedCap: 72)
        feed(&controller, mean: 12_500, p95: 22_000, cap: 0, times: 12)
        feed(&controller, mean: 12_500, p95: 22_000, cap: 0, times: 12)
        XCTAssertEqual(controller.requestedCap, 72)
        feed(&controller, mean: 15_200, p95: 25_800, cap: 72, times: 12)
        XCTAssertEqual(controller.requestedCap, 0)
        XCTAssertNil(controller.learnedCap)
    }

    func testRejectsMalformedFrameSamples() {
        XCTAssertNil(PresentSample(line: "WINLIFT_FRAME_V1 33 17 60 0 16000 0"))
        XCTAssertNil(PresentSample(line: "WINLIFT_FRAME_V1 33 17 60 16667 16000 999"))
    }

    func testTargetProtectsFrameRateAndReleasesCapDuringDrops() {
        var settings = GameSettings()
        settings.minimumFPS = 120
        var controller = PacingController(settings: settings, learnedCap: 90)

        feed(&controller, mean: 8_000, p95: 18_000, cap: 0, times: 12)
        XCTAssertEqual(controller.requestedCap, 0, "The available caps are below 120 fps")
        feed(&controller, mean: 7_143, p95: 18_000, cap: 0, times: 12)
        XCTAssertEqual(controller.requestedCap, 120)
        feed(&controller, mean: 8_350, p95: 9_000, cap: 120, times: 12)
        XCTAssertEqual(controller.learnedCap, 120, "Fractional frame rates near the target are valid")

        let dip = PresentSample(line: "WINLIFT_FRAME_V1 33 17 60 9500 22000 120")!
        _ = controller.ingest(dip)
        XCTAssertEqual(controller.requestedCap, 120)
        let snapshot = controller.ingest(dip)
        guard case .belowTarget = snapshot.phase else { return XCTFail("Expected light monitoring") }
        XCTAssertEqual(controller.requestedCap, 0)
        XCTAssertNil(controller.learnedCap)
        feed(&controller, mean: 9_000, p95: 19_000, cap: 0, times: 40)
        XCTAssertEqual(controller.requestedCap, 0)
        feed(&controller, mean: 5_000, p95: 11_000, cap: 0, times: 20)
        XCTAssertGreaterThan(controller.requestedCap, 120, "Recovery permits a higher cap")
    }

    func testIntensityChangesWhenPacingIntervenesAndTargetsAllowHeadroom() {
        var settings = GameSettings()
        settings.minimumFPS = 60
        settings.adaptiveIntensity = .low
        var low = PacingController(settings: settings)
        settings.adaptiveIntensity = .high
        var high = PacingController(settings: settings)
        feed(&low, mean: 10_000, p95: 13_000, cap: 0, times: 28)
        feed(&high, mean: 10_000, p95: 13_000, cap: 0, times: 8)
        XCTAssertEqual(low.requestedCap, 0)
        XCTAssertEqual(high.requestedCap, 90, "The target is a floor, so frame rate can exceed 60")

        feed(&high, mean: 11_111, p95: 11_250, cap: 90, times: 8)
        XCTAssertEqual(high.learnedCap, 90)
        feed(&high, mean: 11_111, p95: 11_250, cap: 90, times: 32)
        XCTAssertEqual(high.requestedCap, 0, "Recheck headroom without an active cap")
    }

    func testOldGameSettingsRetainStandardPacingWithoutATarget() throws {
        let current = try JSONEncoder().encode(GameSettings())
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: current) as? [String: Any])
        legacy.removeValue(forKey: "minimumFPS")
        legacy.removeValue(forKey: "adaptiveIntensity")
        let restored = try JSONDecoder().decode(GameSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(restored.frameRateTarget)
        XCTAssertEqual(restored.pacingIntensity, .standard)
        XCTAssertNil(restored.adaptiveFontClarity)
    }

    func testFontClarityLearnsOnlyFromSustainedHeadroomAndRollsBackForSlowFrames() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LibraryStore(root: folder)
        let runtime = WineRuntime(name: "Test", executableURL: URL(fileURLWithPath: "/fixture/wine"), kind: .wine)
        var app = AppEntry(name: "Test", executablePath: "/fixture/Game.exe", architecture: .x64)
        let graphics = GraphicsPlan(backend: .vulkan, source: .manual)
        XCTAssertNil(AdaptiveFontClarity(entry: app, runtime: runtime, store: store, graphics: graphics))
        var settings = GameSettings()
        settings.adaptiveFontClarity = true
        app.gameSettings = settings
        let atTarget = try XCTUnwrap(PresentSample(line: "WINLIFT_FRAME_V1 33 17 60 16667 16667 60"))
        let fast = try XCTUnwrap(PresentSample(line: "WINLIFT_FRAME_V1 33 17 100 10000 13400 0"))
        let stutter = try XCTUnwrap(PresentSample(line: "WINLIFT_FRAME_V1 33 17 100 10000 25000 0"))
        let now = Date(timeIntervalSince1970: 100)
        var policy = try XCTUnwrap(AdaptiveFontClarity(entry: app, runtime: runtime, store: store, graphics: graphics))
        for _ in 0..<40 { XCTAssertNil(policy.ingest(atTarget, now: now)) }
        for _ in 0..<18 { XCTAssertNil(policy.ingest(fast, now: now)) }
        policy.resetWindow()
        for _ in 0..<23 { XCTAssertNil(policy.ingest(fast, now: now)) }
        XCTAssertEqual(policy.ingest(fast, now: now), true)
        var nextRun = try XCTUnwrap(AdaptiveFontClarity(entry: app, runtime: runtime, store: store, graphics: graphics))
        XCTAssertTrue(nextRun.sharpen)
        for _ in 0..<9 { XCTAssertNil(nextRun.ingest(stutter, now: now)) }
        XCTAssertEqual(nextRun.ingest(stutter, now: now), false)
        var restored = try XCTUnwrap(AdaptiveFontClarity(entry: app, runtime: runtime, store: store, graphics: graphics))
        XCTAssertFalse(restored.sharpen)
        for _ in 0..<30 { XCTAssertNil(restored.ingest(fast, now: now.addingTimeInterval(60))) }
        for _ in 0..<19 { XCTAssertNil(restored.ingest(fast, now: now.addingTimeInterval(43_201))) }
        XCTAssertEqual(restored.ingest(fast, now: now.addingTimeInterval(43_201)), true)
        var otherApp = app
        otherApp.id = UUID()
        XCTAssertEqual(AdaptiveFontClarity(entry: otherApp, runtime: runtime, store: store, graphics: graphics)?.sharpen, false)
        app.gameSettings?.minimumFPS = 120
        XCTAssertEqual(AdaptiveFontClarity(entry: app, runtime: runtime, store: store, graphics: graphics)?.sharpen, false)
        let noVulkan = GraphicsPlan(backend: .direct3D11, source: .manual)
        XCTAssertNil(AdaptiveFontClarity(entry: app, runtime: runtime, store: store, graphics: noVulkan))
    }

    func testLowLatencyReportsFramesWithoutWritingPacingControlOrProfile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var entry = AppEntry(name: "Test", executablePath: "/fixture/Game.exe", architecture: .x64)
        entry.lowInputLatency = true
        let runtime = WineRuntime(name: "Test", executableURL: URL(fileURLWithPath: "/fixture/wine"), kind: .wine)
        let reported = expectation(description: "Low latency telemetry")
        reported.assertForOverFulfill = false
        let session = try AdaptiveSession(entry: entry, runtime: runtime, layer: folder, root: folder) { sample in
            guard case .lowLatency = sample.phase else { return }
            XCTAssertNil(sample.frameLimit)
            XCTAssertEqual(sample.p95Milliseconds, 22)
            reported.fulfill()
        }
        session.attach(to: 33)
        let environment = session.launchEnvironment(["WINLIFT_FRAME_CONTROL": "/fixture/stale.control"])
        XCTAssertNil(environment["WINLIFT_FRAME_CONTROL"])
        XCTAssertEqual(environment["VK_INSTANCE_LAYERS"], AdaptiveSession.layerName)
        for _ in 0..<30 { session.consume("WINLIFT_FRAME_V1 33 17 60 12500 22000 0\n") }
        session.finish()
        wait(for: [reported], timeout: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    private func feed(_ controller: inout PacingController, mean: Int, p95: Int, cap: Int, times: Int) {
        let text = "WINLIFT_FRAME_V1 33 17 60 \(mean) \(p95) \(cap)"
        let sample = PresentSample(line: text[...])!
        for _ in 0..<times { _ = controller.ingest(sample) }
    }
}
