import Foundation
import XCTest
@testable import WinLiftCore

final class RuntimeCompatibilityTests: XCTestCase {
    private let metadata = [
        "WinLiftEngineMinimumOS": "27.0", "WinLiftEngineRevision": "modern",
        "WinLiftEngine26MinimumOS": "26.4", "WinLiftEngine26Revision": "previous",
        "WinLiftLegacyMinimumOS": "10.15", "WinLiftLegacyRevision": "intel"
    ]

    private func select(_ major: Int, _ minor: Int = 0, _ patch: Int = 0, arm: Bool = true,
                        missing: String? = nil, info: [String: String]? = nil) -> [String] {
        RuntimeDiscovery.packagedEngines(resources: URL(fileURLWithPath: "/Test 数据/Resources"),
            info: info ?? metadata, system: .init(majorVersion: major, minorVersion: minor, patchVersion: patch),
            appleSilicon: arm, executable: { path in !(missing.map { path.hasSuffix($0) } ?? false) })
            .map(\.revision)
    }

    func testSystemBoundariesAndEnginePriority() {
        XCTAssertEqual(select(10, 15), [])
        for major in 11...15 { XCTAssertEqual(select(major), ["intel"]) }
        XCTAssertEqual(select(26, 3, 99), ["intel"])
        XCTAssertEqual(select(26, 4), ["previous", "intel"])
        XCTAssertEqual(select(26, 10), ["previous", "intel"])
        XCTAssertEqual(select(27), ["modern", "intel"])
        XCTAssertEqual(select(28), ["modern"])
        XCTAssertEqual(select(27, arm: false), [])
    }

    func testMissingBinariesAndBadMetadataFailClosed() {
        XCTAssertEqual(select(27, missing: "wine/bin/wineserver"), ["previous", "intel"])
        XCTAssertEqual(select(26, 4, missing: "Wine26/bin/wine"), ["intel"])
        XCTAssertEqual(select(11, missing: "WineLegacy/bin/wine"), [])
        XCTAssertEqual(select(27, info: [:]), [])
        var info = metadata
        for invalid in ["", "26..4", "-1.1", "26.foo.4", "26.5.0.1", "27.0beta"] {
            info["WinLiftEngineMinimumOS"] = invalid
            XCTAssertEqual(select(27, info: info), ["previous", "intel"])
        }
        info["WinLiftEngineMinimumOS"] = "27.0.1"
        XCTAssertEqual(select(27, info: info), ["previous", "intel"])
        XCTAssertEqual(select(27, 0, 1, info: info), ["modern", "intel"])
    }

    func testPendingRegistryRequiresSuccessfulSetupAndExpires() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("drive_c/windows/system32")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent(".winlift-ready")
        let pending = WineRegistryWrite()
        try Data().write(to: marker)
        XCTAssertFalse(pending.awaitingFlush(marker, now: 1))
        pending.remember(marker, now: 1)
        XCTAssertFalse(pending.awaitingFlush(marker, now: 2))
        try Data().write(to: folder.appendingPathComponent("ntdll.dll"))
        XCTAssertTrue(pending.awaitingFlush(marker, now: 2))
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertTrue(pending.awaitingFlush(alias.appendingPathComponent(".winlift-ready"), now: 2))
        XCTAssertFalse(pending.awaitingFlush(marker, now: 11))
        try Data().write(to: marker, options: .atomic)
        XCTAssertFalse(pending.awaitingFlush(marker, now: 3))
        pending.remember(marker, now: 4)
        try Data().write(to: root.appendingPathComponent("system.reg"))
        XCTAssertFalse(pending.awaitingFlush(marker, now: 5))
    }

    func testExistingBottleIsNotRewrittenWhenSwitchingArchitecture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent(".winlift-ready")
        XCTAssertNoThrow(try LaunchPlan.checkBottle(root, legacy: true))
        for family in ["mach9", "wine-x64"] {
            try Data(family.utf8).write(to: marker)
            XCTAssertNoThrow(try LaunchPlan.checkBottle(root, legacy: family == "wine-x64"))
            XCTAssertThrowsError(try LaunchPlan.checkBottle(root, legacy: family != "wine-x64"))
            XCTAssertEqual(try Data(contentsOf: marker), Data(family.utf8))
        }
    }
}
