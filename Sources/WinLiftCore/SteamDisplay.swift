import Foundation

enum SteamDisplay: Int {
    case standard = 96
    case retina = 192

    private static let desktop = #"Control Panel\Desktop"#
    private static let driver = #"Software\Wine\Mac Driver"#
    private static let idleProcesses: Set<String> = [
        "start.exe", "services.exe", "explorer.exe", "svchost.exe", "rpcss.exe", "plugplay.exe", "lsass.exe",
        "winedevice.exe", "wineboot.exe", "tasklist.exe", "conhost.exe", "winemenubuilder.exe",
        "steam.exe", "steamwebhelper.exe", "steamservice.exe", "steamerrorreporter.exe",
        "steamerrorreporter64.exe", "crashhandler.exe", "crashhandler64.exe"
    ]

    struct Processes {
        let names: Set<String>

        init(output: String) {
            names = Set(output.split(whereSeparator: \.isNewline).compactMap { line in
                guard line.first == "\"", let end = line.dropFirst().firstIndex(of: "\""),
                      line[line.index(after: end)...].hasPrefix(",\"") else { return nil }
                return line[line.index(after: line.startIndex)..<end].lowercased()
            })
        }

        var idle: Bool { names.contains("tasklist.exe") && names.isSubset(of: SteamDisplay.idleProcesses) }
        var steamOpen: Bool { names.contains("steam.exe") }
    }

    var registry: String {
        """
        Windows Registry Editor Version 5.00

        [HKEY_CURRENT_USER\\\(Self.desktop)]
        "LogPixels"=dword:\(String(format: "%08x", rawValue))

        [HKEY_CURRENT_USER\\\(Self.driver)]
        "RetinaMode"="\(self == .retina ? "y" : "n")"

        """
    }

    func matches(_ data: Data) -> Bool {
        let desktop = WineFontRegistration.values(in: data, key: #"Control Panel\\Desktop"#)
        let driver = WineFontRegistration.values(in: data, key: #"Software\\Wine\\Mac Driver"#)
        let dpi = desktop["logpixels"]
        let retina = driver["retinamode"]
        switch self {
        case .standard: return (dpi == nil || dpi == "dword:00000060") && (retina == nil || retina == "\"n\"")
        case .retina: return dpi == "dword:000000c0" && retina == "\"y\""
        }
    }

    /// Wine reads these values at session startup. Let the current session close normally before applying them.
    func apply(steam: URL, runtime: WineRuntime, plan: LaunchPlan, resumeInBackground: (() -> [String: String])?,
               log: (String) -> Void) throws {
        guard let prefix = plan.prefix else { return }
        let settings = prefix.appendingPathComponent("user.reg")
        guard !matches(try Data(contentsOf: settings, options: .mappedIfSafe)) else { return }
        let server = runtime.executableURL.deletingLastPathComponent().appendingPathComponent("wineserver")
        guard FileManager.default.isExecutableFile(atPath: server.path) else { return }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("WinLiftDisplay-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let output = scratch.appendingPathComponent("output.log")
        let wine = runtime.executableURL
        let tasklist = ["tasklist.exe", "/FO", "CSV", "/NH"]
        let processes = Processes(output: try run(wine, tasklist, plan: plan, output: output, timeout: 6))
        guard processes.idle else {
            log(AppLanguage.text("Steam 分辨率档位将在当前 Windows 程序退出后重新判断。\n",
                                 "Steam display mode will be reconsidered after the current Windows apps exit.\n"))
            return
        }

        var resume = false
        defer {
            if resume, let resumeInBackground {
                let steamClient = process(wine, [steam.path, "-silent"], plan: plan)
                steamClient.environment = resumeInBackground()
                steamClient.standardOutput = FileHandle.nullDevice
                steamClient.standardError = FileHandle.nullDevice
                try? steamClient.run()
            }
        }
        if processes.steamOpen {
            log(AppLanguage.text("正在正常关闭 Steam 以切换 DPI…\n", "Closing Steam normally to switch DPI…\n"))
            _ = try run(wine, [steam.path, "-shutdown"], plan: plan, output: output, timeout: 25)
            resume = true
        }
        _ = try run(server, ["-w"], plan: plan, output: output, timeout: 7)
        let file = scratch.appendingPathComponent("display.reg")
        try registry.write(to: file, atomically: true, encoding: .utf16)
        _ = try run(wine, ["reg.exe", "import", file.path], plan: plan, output: output, timeout: 8)
        _ = try run(server, ["-w"], plan: plan, output: output, timeout: 7)
        guard matches(try Data(contentsOf: settings, options: .mappedIfSafe)) else {
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("Wine 未保存 Steam 的 DPI 设置。", "Wine did not save the Steam DPI setting."))
        }
        log(AppLanguage.text("Steam 显示档位已设为 \(rawValue) DPI。\n", "Steam display mode set to \(rawValue) DPI.\n"))
    }

    private func process(_ executable: URL, _ arguments: [String], plan: LaunchPlan) -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = plan.workingDirectory
        process.environment = plan.environment
        return process
    }

    private func run(_ executable: URL, _ arguments: [String], plan: LaunchPlan, output: URL, timeout: Int) throws -> String {
        try Data().write(to: output)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let command = process(executable, arguments, plan: plan)
        command.standardOutput = handle
        command.standardError = handle
        let finished = DispatchSemaphore(value: 0)
        command.terminationHandler = { _ in finished.signal() }
        try command.run()
        guard finished.wait(timeout: .now() + .seconds(timeout)) == .success else {
            command.terminate()
            throw WinLiftError.runtimeUnavailable(AppLanguage.text("Steam 的显示切换暂缓，Wine 会话仍在使用。", "Steam display change deferred because the Wine session is busy."))
        }
        guard command.terminationStatus == 0 else {
            throw WinLiftError.processFailed(executable.lastPathComponent, command.terminationStatus)
        }
        return String(decoding: try Data(contentsOf: output), as: UTF8.self)
    }
}
