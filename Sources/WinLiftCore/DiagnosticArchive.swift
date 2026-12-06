import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public final class DiagnosticRun: @unchecked Sendable {
    private struct Metadata: Encodable {
        let startedAt: Date
        let app: String
        let entryID: UUID?
        let steamAppID: UInt32?
        let runtime: String?
    }

    public let directory: URL
    private let lease: Int32
    private let output: FileHandle
    private let lock = NSLock()
    private var performance: FileHandle?

    fileprivate init(directory: URL, entry: AppEntry?, runtime: WineRuntime?, startedAt: Date,
                     legacyName: String? = nil, legacyID: UUID? = nil) throws {
        self.directory = directory
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(descriptor)
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let log = directory.appendingPathComponent("run.log")
            try Data().write(to: log)
            output = try FileHandle(forWritingTo: log)
            let settings = JSONEncoder()
            settings.dateEncodingStrategy = .iso8601
            settings.outputFormatting = [.prettyPrinted, .sortedKeys]
            let metadata = Metadata(startedAt: startedAt, app: entry?.name ?? legacyName ?? "WinLift", entryID: entry?.id ?? legacyID,
                                    steamAppID: entry?.steamGame?.appID, runtime: runtime?.name)
            try settings.encode(metadata).write(to: directory.appendingPathComponent("run.json"), options: .atomic)
            lease = descriptor
        } catch {
            _ = close(descriptor)
            throw error
        }
    }

    public func record(_ text: String) { record(Data(text.utf8)) }

    func record(_ bytes: Data) {
        lock.lock()
        defer { lock.unlock() }
        try? output.write(contentsOf: bytes)
    }

    public func record(_ sample: PerformanceSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        if performance == nil {
            let path = directory.appendingPathComponent("performance.jsonl")
            try? Data().write(to: path)
            performance = try? FileHandle(forWritingTo: path)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var line = try? encoder.encode(TimedSample(time: Date(), sample: sample)) else { return }
        line.append(10)
        try? performance?.write(contentsOf: line)
    }

    deinit {
        try? performance?.close()
        try? output.close()
        _ = close(lease)
    }

    private struct TimedSample: Encodable {
        let time: Date
        let sample: PerformanceSnapshot
    }
}

public extension LibraryStore {
    func startDiagnosticRun(for entry: AppEntry? = nil, runtime: WineRuntime? = nil, at date: Date = Date()) throws -> DiagnosticRun {
        let group = entry.map { WorkspacePaths.namedFolder($0.name, id: $0.id) } ?? "WinLift"
        let directory = newDiagnosticDirectory(group: group, at: date)
        return try DiagnosticRun(directory: directory, entry: entry, runtime: runtime, startedAt: date)
    }

    func cleanExpiredDiagnostics(now: Date = Date()) {
        guard isDiagnosticDirectory(logsDirectory) else { return }
        let expiry = now.addingTimeInterval(-Self.diagnosticRetention)
        let files = FileManager.default
        archiveLegacyBackendLogs()
        for group in diagnosticChildren(of: diagnosticRunsDirectory) where isDiagnosticDirectory(group)
            && (group.lastPathComponent == "WinLift" || WorkspacePaths.identifier(in: group.lastPathComponent) != nil) {
            for run in diagnosticChildren(of: group)
                where isDiagnosticDirectory(run) && WorkspacePaths.identifier(in: run.lastPathComponent) != nil {
                cleanDiagnosticRun(run, before: expiry)
            }
            if (try? files.contentsOfDirectory(atPath: group.path).isEmpty) == true {
                // rmdir fails safely if a new launch has just created a session here.
                _ = rmdir(group.path)
            }
        }
        for file in diagnosticChildren(of: logsDirectory) where file.pathExtension == "log"
            && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
            if let modified = diagnosticFileDate(file), modified < expiry { try? files.removeItem(at: file) }
        }
        if isDiagnosticDirectory(cacheDirectory) {
            for file in diagnosticChildren(of: cacheDirectory.appendingPathComponent("RunRecords"))
                where ["frames", "live", "control"].contains(file.pathExtension)
                && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
                if let modified = diagnosticFileDate(file), modified < expiry { try? files.removeItem(at: file) }
            }
        }
        pruneBenchmarkHistory(before: expiry)
    }
}

extension LibraryStore {
    static let diagnosticRetention: TimeInterval = 30 * 24 * 60 * 60
    var diagnosticRunsDirectory: URL { logsDirectory.appendingPathComponent("Runs", isDirectory: true) }

    func mostRecentDiagnosticLog(for id: UUID) -> URL? {
        diagnosticChildren(of: diagnosticRunsDirectory)
            .filter { isDiagnosticDirectory($0) && WorkspacePaths.identifier(in: $0.lastPathComponent) == id }
            .flatMap { diagnosticChildren(of: $0) }
            .filter { isDiagnosticDirectory($0) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { $0.appendingPathComponent("run.log") }
            .first { diagnosticFileDate($0) != nil }
    }
}

private extension LibraryStore {
    func newDiagnosticDirectory(group: String, at date: Date) -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        let stamp = formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
        return diagnosticRunsDirectory.appendingPathComponent(group, isDirectory: true)
            .appendingPathComponent("\(stamp)-\(UUID().uuidString)", isDirectory: true)
    }

    func archiveLegacyBackendLogs() {
        let files = FileManager.default
        guard isDiagnosticDirectory(cacheDirectory) else { return }
        for game in diagnosticChildren(of: cacheDirectory.appendingPathComponent("Rendering")) where isDiagnosticDirectory(game) {
            let group = game.lastPathComponent
            guard let id = WorkspacePaths.identifier(in: group) else { continue }
            let name = String(group.dropLast(36)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            for engine in diagnosticChildren(of: game) where isDiagnosticDirectory(engine) {
                let backend = engine.appendingPathComponent("Backend", isDirectory: true)
                guard let date = diagnosticChildren(of: backend).compactMap(diagnosticFileDate).max() else { continue }
                let directory = newDiagnosticDirectory(group: WorkspacePaths.namedFolder(name, id: id), at: date)
                guard let archive = try? DiagnosticRun(directory: directory, entry: nil, runtime: nil, startedAt: date,
                                                       legacyName: name, legacyID: id) else { continue }
                do {
                    try files.moveItem(at: backend, to: archive.directory.appendingPathComponent("Backend"))
                    for file in ["run.json", "run.log"] {
                        try files.setAttributes([.modificationDate: date], ofItemAtPath: archive.directory.appendingPathComponent(file).path)
                    }
                } catch { archive.record(error.localizedDescription + "\n") }
            }
        }
    }

    func diagnosticChildren(of url: URL) -> [URL] {
        guard isDiagnosticDirectory(url) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
    }

    func isDiagnosticDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    func diagnosticFileDate(_ url: URL) -> Date? {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink != true else { return nil }
        return values?.contentModificationDate
    }

    func cleanDiagnosticRun(_ directory: URL, before expiry: Date) {
        let manifest = directory.appendingPathComponent("run.json")
        guard let modified = diagnosticFileDate(manifest), modified < expiry else { return }
        let descriptor = open(directory.appendingPathComponent(".lock").path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return }
        defer { _ = close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return }
        if let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) {
            for case let file as URL in files where file.lastPathComponent != ".lock" {
                if let lastWrite = diagnosticFileDate(file), lastWrite >= expiry { return }
            }
        }
        try? FileManager.default.removeItem(at: directory)
    }
}
