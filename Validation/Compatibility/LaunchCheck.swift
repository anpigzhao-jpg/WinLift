import Foundation
import WinLiftCore

final class Result: @unchecked Sendable {
    let finished = DispatchSemaphore(value: 0)
    var passed = false
    var prepared = false
    func handle(_ event: LaunchEvent) {
        switch event {
        case .output(let message): print(message, terminator: "")
        case .preparing: prepared = true
        case .finished(let code): passed = code == 0; finished.signal()
        case .failed(let error): print(error); finished.signal()
        case .stopped, .steamRestarting: finished.signal()
        default: break
        }
    }
}

// This fixture is a separate command-line app. It never opens the user's library.
let args = CommandLine.arguments
guard args.count == 5 else { exit(2) }
let workspace = URL(fileURLWithPath: args[1])
let store = LibraryStore(root: workspace)
try store.saveSettings(WorkspaceSettings())
let launcher = WineLauncher(root: workspace)
let identity = UUID()
guard let runtime = RuntimeDiscovery.discover().first, runtime.executableURL.path.hasSuffix("/" + args[2] + "/bin/wine"),
      RuntimeDiscovery.isBundledWine(runtime) == (args[2] != "WineLegacy") else { exit(3) }
var installedAt: Date?
for (cycle, index) in [3, 4, 3].enumerated() {
    if cycle == 2 {
        // Let the private server finish its registry write, then re-open the bottle.
        let server = Process()
        server.executableURL = runtime.executableURL.deletingLastPathComponent().appendingPathComponent("wineserver")
        server.arguments = ["-w"]
        server.environment = ["WINEPREFIX": store.bottleURL(for: identity).path, "PATH": "/usr/bin:/bin"]
        try server.run()
        server.waitUntilExit()
        guard server.terminationStatus == 0 else { exit(6) }
    }
    let url = URL(fileURLWithPath: args[index])
    let image = try PEInspector.inspect(url)
    let entry = AppEntry(id: identity, name: "Compatibility", executablePath: url.path, architecture: image.architecture)
    let result = Result()
    print("BEGIN cycle \(cycle)")
    fflush(stdout)
    try launcher.launch(entry: entry, runtime: runtime) { result.handle($0) }
    guard result.finished.wait(timeout: .now() + 150) == .success, result.passed else {
        launcher.stopAll()
        exit(4)
    }
    let folder = store.bottleURL(for: identity)
    for name in [".winlift-ready", ".winlift-fonts"] {
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) else {
            print("Missing \(name)")
            exit(5)
        }
    }
    guard result.prepared == (cycle == 0) else { print("Unexpected initialization"); exit(7) }
    let fontStamp = try folder.appendingPathComponent(".winlift-fonts").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    if cycle > 0 && installedAt != fontStamp { print("Repeated font registration"); exit(8) }
    installedAt = fontStamp
    print("Registry flushed", FileManager.default.fileExists(atPath: folder.appendingPathComponent("system.reg").path))
    print("PASS \(args[2]) \(image.architecture.rawValue)")
}
