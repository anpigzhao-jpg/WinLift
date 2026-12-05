import Foundation

public enum PEArchitecture: String, Codable, Sendable, CaseIterable {
    case x86, x64, arm64

    public var displayName: String {
        switch self {
        case .x86: return AppLanguage.text("32 位 · x86", "32-bit · x86")
        case .x64: return AppLanguage.text("64 位 · x64", "64-bit · x64")
        case .arm64: return "Windows ARM64"
        }
    }
}

public struct ExecutableInfo: Equatable, Sendable {
    public let architecture: PEArchitecture
    public let isDLL: Bool
}

public enum WinLiftError: LocalizedError, Equatable {
    case invalidExecutable(String)
    case missingFile(String)
    case runtimeUnavailable(String)
    case bottleRequired
    case unsupportedARMExecutable
    case alreadyRunning
    case cancelled
    case processFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidExecutable(let detail): return AppLanguage.text("无法导入此文件：\(detail)", "Could not import this file. \(detail)")
        case .missingFile(let path): return AppLanguage.text("文件已移动或无法访问：\(path)", "The file has moved or is inaccessible (\(path)).")
        case .runtimeUnavailable(let detail): return AppLanguage.text("运行引擎不可用：\(detail)", "The runtime engine is unavailable. \(detail)")
        case .bottleRequired: return AppLanguage.text("请先在 CrossOver 中创建容器，并在设置中选择已有容器。", "Create a bottle in CrossOver and select it in Run Settings.")
        case .unsupportedARMExecutable: return AppLanguage.text("当前 Wine/CrossOver 路线支持 Windows x86/x64 程序；此文件是 Windows ARM64 程序，需要其他运行方案。", "This Windows ARM64 program requires a different runtime. The current engine supports Windows x86 and x64 programs.")
        case .alreadyRunning: return AppLanguage.text("此程序的启动进程仍在运行。", "The launch process for this app is still running.")
        case .cancelled: return AppLanguage.text("启动已取消。", "Launch canceled.")
        case .processFailed(let stage, let code): return AppLanguage.text("\(stage)失败（退出码 \(code)），请查看日志。", "\(stage) failed with exit code \(code). Check the logs.")
        }
    }
}

/// Reads only the DOS, COFF, and optional-header prefix; importing a large game
/// does not read its payload into memory. Validation does not establish safety.
public enum PEInspector {
    public static func inspect(_ url: URL) throws -> ExecutableInfo {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard url.isFileURL, fm.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { throw WinLiftError.missingFile(url.path) }
        guard url.pathExtension.lowercased() == "exe" else {
            throw WinLiftError.invalidExecutable(AppLanguage.text("请选择 Windows .exe 文件。", "Choose a Windows .exe file."))
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let dos = try handle.read(upToCount: 64) ?? Data()
        guard dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else {
            throw WinLiftError.invalidExecutable(AppLanguage.text("缺少 Windows DOS 文件头。", "The Windows DOS header is missing."))
        }
        let offset = UInt64(little32(dos, 60))
        guard offset >= 64, size >= 26, offset <= size - 26 else {
            throw WinLiftError.invalidExecutable(AppLanguage.text("PE 文件头位置无效。", "The PE header offset is invalid."))
        }
        try handle.seek(toOffset: offset)
        let header = try handle.read(upToCount: 26) ?? Data()
        guard header.count == 26, Array(header[0..<4]) == [0x50, 0x45, 0, 0] else {
            throw WinLiftError.invalidExecutable(AppLanguage.text("缺少有效的 PE 文件头。", "The executable has no valid PE header."))
        }
        let architecture: PEArchitecture
        switch little16(header, 4) {
        case 0x014c: architecture = .x86
        case 0x8664: architecture = .x64
        case 0xaa64: architecture = .arm64
        default: throw WinLiftError.invalidExecutable(AppLanguage.text("暂不支持此 Windows 处理器架构。", "This Windows processor architecture is unsupported."))
        }
        let optionalSize = UInt64(little16(header, 20))
        let expectedMinimum: UInt64 = architecture == .x86 ? 96 : 112
        guard optionalSize >= expectedMinimum, offset + 24 + optionalSize <= size,
              little16(header, 24) == (architecture == .x86 ? 0x010b : 0x020b),
              little16(header, 22) & 0x0002 != 0 else {
            throw WinLiftError.invalidExecutable(AppLanguage.text("PE 可执行文件头不完整或类型不匹配。", "The PE executable header is incomplete or has the wrong type."))
        }
        return ExecutableInfo(architecture: architecture, isDLL: little16(header, 22) & 0x2000 != 0)
    }

    private static func little16(_ data: Data, _ index: Int) -> UInt16 {
        UInt16(data[index]) | UInt16(data[index + 1]) << 8
    }

    private static func little32(_ data: Data, _ index: Int) -> UInt32 {
        UInt32(data[index]) | UInt32(data[index + 1]) << 8 |
        UInt32(data[index + 2]) << 16 | UInt32(data[index + 3]) << 24
    }
}
