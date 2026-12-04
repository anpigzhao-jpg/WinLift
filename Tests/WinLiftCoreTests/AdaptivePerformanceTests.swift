import XCTest
@testable import WinLiftCore

final class AdaptivePerformanceTests: XCTestCase {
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
