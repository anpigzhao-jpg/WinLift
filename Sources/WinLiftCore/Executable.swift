import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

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
        try inspectImage(url, allowLibrary: false)
    }

    static func inspectImage(_ url: URL, allowLibrary: Bool) throws -> ExecutableInfo {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard url.isFileURL, fm.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { throw WinLiftError.missingFile(url.path) }
        guard url.pathExtension.lowercased() == "exe" || (allowLibrary && url.pathExtension.lowercased() == "dll") else {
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

    static func importedLibraries(_ url: URL) -> Set<String> {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let revision = ImportRevision(handle.fileDescriptor) else { return [] }
        if let cached = importCache.libraries(for: revision) { return cached }
        let libraries = readImportedLibraries(handle, size: revision.size)
        if ImportRevision(handle.fileDescriptor) == revision {
            importCache.remember(libraries, for: revision)
        }
        return libraries
    }

    private static func readImportedLibraries(_ handle: FileHandle, size: UInt64) -> Set<String> {
        func read(_ offset: UInt64, _ count: Int) -> Data? {
            guard offset <= size, UInt64(count) <= size - offset else { return nil }
            do {
                try handle.seek(toOffset: offset)
                guard let data = try handle.read(upToCount: count), data.count == count else { return nil }
                return data
            } catch { return nil }
        }
        guard let dos = read(0, 64), little16(dos, 0) == 0x5a4d else { return [] }
        let peOffset = UInt64(little32(dos, 60))
        guard peOffset >= 64, let pe = read(peOffset, 24), little32(pe, 0) == 0x4550 else { return [] }
        let sectionCount = Int(little16(pe, 6))
        let optionalSize = Int(little16(pe, 20))
        guard (1...96).contains(sectionCount), (112...4096).contains(optionalSize),
              let optional = read(peOffset + 24, optionalSize),
              let sections = read(peOffset + 24 + UInt64(optionalSize), sectionCount * 40) else { return [] }
        let directoryOffset: Int
        switch little16(optional, 0) {
        case 0x10b: directoryOffset = 96
        case 0x20b: directoryOffset = 112
        default: return []
        }
        guard optionalSize >= directoryOffset + 16, little32(optional, directoryOffset - 4) >= 2 else { return [] }

        func range(for rva: UInt32) -> (offset: UInt64, remaining: UInt64)? {
            for index in stride(from: 0, to: sections.count, by: 40) {
                let start = little32(sections, index + 12)
                let length = little32(sections, index + 16)
                guard rva >= start, rva - start < length else { continue }
                let delta = UInt64(rva - start)
                let offset = UInt64(little32(sections, index + 20)) + delta
                guard offset < size else { return nil }
                return (offset, min(UInt64(length) - delta, size - offset))
            }
            return nil
        }

        let importRVA = little32(optional, directoryOffset + 8)
        let importSize = UInt64(little32(optional, directoryOffset + 12))
        guard importRVA != 0, let table = range(for: importRVA) else { return [] }
        let count = Int(min(importSize, table.remaining, 512 * 20) / 20) * 20
        guard count >= 20, let descriptors = read(table.offset, count) else { return [] }

        var libraries: Set<String> = []
        for index in stride(from: 0, to: descriptors.count, by: 20) {
            let rva = little32(descriptors, index + 12)
            if rva == 0 { return libraries }
            guard let name = range(for: rva), let bytes = read(name.offset, Int(min(256, name.remaining))),
                  let end = bytes.firstIndex(of: 0), end > 0,
                  let library = String(bytes: bytes[..<end], encoding: .ascii) else { return [] }
            libraries.insert(library.lowercased())
        }
        return []
    }

    private struct ImportRevision: Hashable {
        let device: dev_t
        let inode: ino_t
        let size: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init?(_ descriptor: Int32) {
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = UInt64(info.st_size)
            #if canImport(Darwin)
            let modified = info.st_mtimespec
            let changed = info.st_ctimespec
            #else
            let modified = info.st_mtim
            let changed = info.st_ctim
            #endif
            modifiedSeconds = Int(modified.tv_sec)
            modifiedNanoseconds = Int(modified.tv_nsec)
            changedSeconds = Int(changed.tv_sec)
            changedNanoseconds = Int(changed.tv_nsec)
        }
    }

    private static let importCache = ImportCache()

    private final class ImportCache: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [ImportRevision: Set<String>] = [:]
        private var slots: [ImportRevision] = []
        private var nextSlot = 0

        func libraries(for revision: ImportRevision) -> Set<String>? {
            lock.lock()
            defer { lock.unlock() }
            return values[revision]
        }

        func remember(_ libraries: Set<String>, for revision: ImportRevision) {
            lock.lock()
            defer { lock.unlock() }
            guard values[revision] == nil else { return }
            if slots.count < 512 {
                slots.append(revision)
            } else {
                values.removeValue(forKey: slots[nextSlot])
                slots[nextSlot] = revision
                nextSlot = (nextSlot + 1) % slots.count
            }
            values[revision] = libraries
        }
    }

    private static func little16(_ data: Data, _ index: Int) -> UInt16 {
        UInt16(data[index]) | UInt16(data[index + 1]) << 8
    }

    private static func little32(_ data: Data, _ index: Int) -> UInt32 {
        UInt32(data[index]) | UInt32(data[index + 1]) << 8 |
        UInt32(data[index + 2]) << 16 | UInt32(data[index + 3]) << 24
    }
}
