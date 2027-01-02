import Foundation

struct AdaptiveFontClarity {
    static let freeTypeProperties = "cff:no-stem-darkening=0 cff:darkening-parameters=500,120,1000,80,1667,50,2333,0"

    private struct Profile: Codable {
        let fingerprint: String
        let sharpen: Bool
        let retryAfter: Date?
    }

    private let file: URL
    private let fingerprint: String
    private let budget: Double
    private var retryAfter: Date?
    private var warmup = 0.0
    private var streak = 0.0
    private(set) var sharpen: Bool

    init?(entry: AppEntry, runtime: WineRuntime, store: LibraryStore, graphics: GraphicsPlan) {
        guard entry.gameSettings?.adaptiveFontClarity == true, graphics.mayPresentWithVulkan,
              !entry.isSteamClient, !entry.isSteamInstaller,
              ProcessInfo.processInfo.environment["FREETYPE_PROPERTIES"] == nil else { return nil }
        let target = entry.gameSettings?.frameRateTarget ?? 60
        budget = 1000 / Double(target)
        file = store.configurationDirectory.appendingPathComponent("Performance", isDirectory: true)
            .appendingPathComponent("\(entry.id.uuidString)-fonts.json")
        let executable = URL(fileURLWithPath: entry.steamGame?.gameExecutablePath ?? entry.executablePath)
        let revision = try? executable.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let fingerprint = "\(WorkspacePaths.engineKey(for: runtime))|\(graphics.backend.rawValue)|\(target)|\(revision?.fileSize ?? 0)|\(revision?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        self.fingerprint = fingerprint
        let profile = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Profile.self, from: $0) }
            .flatMap { $0.fingerprint == fingerprint ? $0 : nil }
        sharpen = profile?.sharpen ?? false
        retryAfter = profile?.retryAfter
    }

    mutating func resetWindow() {
        warmup = 0
        streak = 0
    }

    mutating func ingest(_ sample: PresentSample, now: Date = Date()) -> Bool? {
        let seconds = min(Double(sample.count) * sample.mean / 1000, 2)
        if warmup < 4 { warmup += seconds; return nil }
        if !sharpen, let retryAfter, now < retryAfter { return nil }

        let meetsChangeThreshold = sharpen
            ? sample.mean > budget * 1.01 || sample.p95 > budget * 1.15
            : sample.mean <= budget / 1.20 && sample.p95 <= budget * 0.90
        streak = meetsChangeThreshold ? streak + seconds : 0
        guard streak >= (sharpen ? 6 : 20) else { return nil }

        let newMode = !sharpen
        let retry = newMode ? nil : now.addingTimeInterval(12 * 60 * 60)
        streak = 0
        do {
            let profile = Profile(fingerprint: fingerprint, sharpen: newMode, retryAfter: retry)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(profile).write(to: file, options: .atomic)
            sharpen = newMode
            retryAfter = retry
            return newMode
        } catch {
            return nil
        }
    }

    static func notice(sharpen: Bool) -> String {
        sharpen ? AppLanguage.text("字体清晰度将在下次启动时提高。\n", "Small-text contrast will increase on the next launch.\n")
            : AppLanguage.text("帧时间超过目标，字体将在下次启动时恢复为标准。\n", "Frame times exceeded the target. Text contrast will return to standard on the next launch.\n")
    }
}
