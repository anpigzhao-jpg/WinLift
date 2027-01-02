import Foundation

/// Compile this file with the WinLiftCore sources to compare two revisions.
@main
struct LauncherBench {
    static func main() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = LibraryStore(root: scratch)
        let entry = AppEntry(name: "Bench", executablePath: "/fixture/bench.exe", architecture: .x64)
        let runtime = WineRuntime(name: "Bench", executableURL: scratch.appendingPathComponent("wine"), kind: .wine)
        let monitor = try AdaptiveSession(entry: entry, runtime: runtime, layer: scratch, root: scratch,
                                          monitoringOnly: true) { _ in }
        defer { monitor.finish() }
        let block = Data(String(repeating: "Application update 12345 | 字体渲染测试 | sample 1.25\n", count: 1024).utf8)
        let repetitions = 96
        for round in 0..<6 {
            let archive = try store.startDiagnosticRun(for: entry)
            let pump = try OutputPump { bytes in
                archive.record(bytes)
                monitor.consume(String(decoding: bytes, as: UTF8.self))
            }
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<repetitions { try pump.pipe.fileHandleForWriting.write(contentsOf: block) }
            try pump.pipe.fileHandleForWriting.close()
            pump.drainPending()
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            let archived = try Data(contentsOf: archive.directory.appendingPathComponent("run.log"))
            precondition(archived.count == block.count * repetitions)
            for i in 0..<repetitions {
                precondition(archived[(i * block.count)..<((i + 1) * block.count)] == block)
            }
            print("Round", round, "bytes", archived.count, "ms", elapsed)
        }
        guard CommandLine.arguments.count == 3 else { return }
        let pack = WineFontPack(directory: URL(fileURLWithPath: CommandLine.arguments[1]))
        let prefix = URL(fileURLWithPath: CommandLine.arguments[2])
        var values = [Double]()
        for _ in 0..<50 {
            let start = ProcessInfo.processInfo.systemUptime
            _ = try pack.install(in: prefix) { _ in fatalError("Expected initialized disposable bottle") }
            values.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        print("Font check in ms, first, median, p95", values[0], values.sorted()[25], values.sorted()[47])
    }
}
