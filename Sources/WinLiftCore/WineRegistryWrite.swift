import Foundation

/// Wine can acknowledge a new registry before wineserver flushes system.reg.
/// Only the launcher which observed a successful setup may reuse that result.
/// An existing registry always goes through the normal integrity checks.
final class WineRegistryWrite: @unchecked Sendable {
    static let shared = WineRegistryWrite()
    private let lock = NSLock()
    private var pending: [String: (inode: UInt64, deadline: TimeInterval)] = [:]

    private func markerIdentity(_ url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    func remember(_ marker: URL, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let registry = marker.deletingLastPathComponent().appendingPathComponent("system.reg")
        guard !FileManager.default.fileExists(atPath: registry.path), let inode = markerIdentity(marker) else { return }
        let key = marker.resolvingSymlinksInPath().path
        lock.lock()
        defer { lock.unlock() }
        pending = pending.filter { $0.value.deadline > now }
        pending[key] = (inode, now + 10)
    }

    func awaitingFlush(_ marker: URL, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let key = marker.resolvingSymlinksInPath().path
        lock.lock()
        let record = pending[key]
        lock.unlock()
        guard let record, now < record.deadline, markerIdentity(marker) == record.inode else { return false }
        let root = marker.deletingLastPathComponent()
        return !FileManager.default.fileExists(atPath: root.appendingPathComponent("system.reg").path)
            && FileManager.default.fileExists(atPath: root.appendingPathComponent("drive_c/windows/system32/ntdll.dll").path)
    }
}
