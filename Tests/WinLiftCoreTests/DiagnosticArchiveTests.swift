import XCTest
@testable import WinLiftCore

final class DiagnosticArchiveTests: XCTestCase {
    func testPumpKeepsEveryByteAcrossMultipleDrainsAndEOF() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try LibraryStore(root: folder).startDiagnosticRun()
        let pump = try OutputPump { run.record($0) }
        let payload = Data(String(repeating: "字体测试🎮\n", count: 75_000).utf8) + Data([0, 255, 65])
        for start in stride(from: 0, to: payload.count, by: 8191) {
            try pump.pipe.fileHandleForWriting.write(contentsOf: payload[start..<min(start + 8191, payload.count)])
        }
        try pump.pipe.fileHandleForWriting.close()
        pump.drainPending()
        pump.drainPending()
        XCTAssertEqual(try Data(contentsOf: run.directory.appendingPathComponent("run.log")), payload)
    }

    func testDistinctRunsKeepAllOutputBytesAndPerformance() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LibraryStore(root: folder)
        let entry = AppEntry(name: "Test", executablePath: "/fixture/test.exe", architecture: .x64)
        let first = try store.startDiagnosticRun(for: entry)
        let bytes = Data(repeating: 0xff, count: 3 * 1024 * 1024)
        first.record(bytes)
        first.record(PerformanceSnapshot(framesPerSecond: 77, p95Milliseconds: 18, frameLimit: nil, phase: .monitoring))
        let second = try store.startDiagnosticRun(for: entry)
        second.record("Second launch\n")

        XCTAssertNotEqual(first.directory, second.directory)
        XCTAssertEqual(try Data(contentsOf: first.directory.appendingPathComponent("run.log")), bytes)
        XCTAssertEqual(try String(contentsOf: second.directory.appendingPathComponent("run.log")), "Second launch\n")
        let metrics = try String(contentsOf: first.directory.appendingPathComponent("performance.jsonl"))
        XCTAssertTrue(metrics.contains("framesPerSecond"))
        XCTAssertTrue(metrics.contains("monitoring"))
    }

    func testRetentionKeepsActiveRecentAndUnrelatedFiles() throws {
        let folder = try temporaryFolder()
        let files = FileManager.default
        defer { try? files.removeItem(at: folder) }
        let store = LibraryStore(root: folder)
        let now = Date()
        let expired = now.addingTimeInterval(-31 * 86400)
        let recent = now.addingTimeInterval(-29 * 86400)
        let active = try store.startDiagnosticRun(at: expired)
        try setLogDates(active.directory, to: expired)
        let removable = try archivedRun(in: store, at: expired)
        let retained = try archivedRun(in: store, at: recent)
        let legacy = store.logsDirectory.appendingPathComponent("\(UUID().uuidString).log")
        let userFile = store.configurationDirectory.appendingPathComponent("keeper.json")
        try files.createDirectory(at: store.configurationDirectory, withIntermediateDirectories: true)
        for file in [legacy, userFile] {
            try Data().write(to: file)
            try files.setAttributes([.modificationDate: expired], ofItemAtPath: file.path)
        }
        let alias = store.logsDirectory.appendingPathComponent("\(UUID().uuidString).log")
        try files.createSymbolicLink(at: alias, withDestinationURL: userFile)

        withExtendedLifetime(active) { store.cleanExpiredDiagnostics(now: now) }
        XCTAssertTrue(files.fileExists(atPath: active.directory.path))
        XCTAssertTrue(files.fileExists(atPath: retained.path))
        XCTAssertTrue(files.fileExists(atPath: userFile.path))
        XCTAssertTrue(files.fileExists(atPath: alias.path))
        XCTAssertFalse(files.fileExists(atPath: removable.path))
        XCTAssertFalse(files.fileExists(atPath: legacy.path))
    }

    private func archivedRun(in store: LibraryStore, at date: Date) throws -> URL {
        let run = try store.startDiagnosticRun(at: date)
        try setLogDates(run.directory, to: date)
        return run.directory
    }

    private func setLogDates(_ path: URL, to date: Date) throws {
        for name in ["run.json", "run.log"] {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.appendingPathComponent(name).path)
        }
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
