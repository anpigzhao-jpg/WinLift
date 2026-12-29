import XCTest
@testable import WinLiftCore

final class GraphicsPlanTests: XCTestCase {
    func testReadsGraphicsImportsAndPreservesManualChoices() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("Game.exe")
        try writePE(["KERNEL32.dll", "D3D11.DLL"], to: executable)
        var entry = AppEntry(name: "Game", executablePath: executable.path, architecture: .x64)

        let detected = GraphicsPlan.resolve(entry, enabled: true)
        XCTAssertEqual(detected.backend, .direct3D11)
        XCTAssertEqual(detected.source, .imports)
        XCTAssertEqual(detected.switches, ["dxgi=dxmt"])
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: false).backend, .engineDefault)

        var settings = GameSettings()
        settings.launchArguments = "-vulkan\n"
        entry.gameSettings = settings
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: true), GraphicsPlan(backend: .vulkan, source: .launchArguments))
        settings.backend = .wineD3D
        entry.gameSettings = settings
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: true).backend, .wineD3D)
    }

    func testSteamUsesGameImportsAndFallsBackForConflictingEvidence() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writePE(["D3D12.DLL"], to: directory.appendingPathComponent("Game.exe"))
        try writePE(["D3D9.DLL"], to: directory.appendingPathComponent("UnityCrashHandler64.exe"))
        var entry = AppEntry(name: "Steam Game", executablePath: "/fixture/steam.exe", architecture: .x64)
        entry.steamGame = SteamGame(appID: 42, installationPath: directory.path)

        let detected = GraphicsPlan.resolve(entry, enabled: true)
        XCTAssertEqual(detected.backend, .direct3D12)
        XCTAssertTrue(detected.switches.contains("dll_overrides=d3d12,d3d12core=default"))

        try writePE(["vulkan-1.dll"], to: directory.appendingPathComponent("Alternate.exe"))
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: true).backend, .engineDefault)
        var settings = GameSettings()
        settings.launchArguments = "-dx12\n-vulkan"
        entry.gameSettings = settings
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: true).backend, .engineDefault)
    }

    func testGraphicsImportsFollowInPlaceUpdatesAndReplacedExecutables() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("Game.exe")
        let update = directory.appendingPathComponent("Update.exe")
        let files = FileManager.default
        let date = Date(timeIntervalSince1970: 1600000000)
        try writePE(["d3d11.dll"], to: executable)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: executable.path)
        let entry = AppEntry(name: "Game", executablePath: executable.path, architecture: .x64)
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: true).backend, .direct3D11)
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: true).backend, .direct3D11)

        try writePE(["d3d12.dll"], to: update)
        let writer = try FileHandle(forWritingTo: executable)
        try writer.write(contentsOf: Data(contentsOf: update))
        try writer.close()
        try files.setAttributes([.modificationDate: date], ofItemAtPath: executable.path)
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: true).backend, .direct3D12)

        try writePE(["vulkan-1.dll"], to: update)
        try Data(contentsOf: update).write(to: executable, options: .atomic)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: executable.path)
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: true).backend, .vulkan)
    }

    func testDX10UsesDXMTAndDragonsDogmaUsesDX9WithoutVulkanPacing() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let exe = directory.appendingPathComponent("DX10.exe")
        try writePE(["d3d10core.dll"], to: exe)
        var entry = AppEntry(name: "Game", executablePath: exe.path, architecture: .x64)
        let dx10 = GraphicsPlan.resolve(entry, enabled: true)
        XCTAssertEqual(dx10.backend, .direct3D10)
        XCTAssertEqual(dx10.switches, ["dxgi=dxmt"])
        XCTAssertFalse(dx10.mayPresentWithVulkan)

        entry.steamGame = SteamGame(appID: 367500, installationPath: directory.path)
        let dx9 = GraphicsPlan.resolve(entry, enabled: true)
        XCTAssertEqual(dx9, GraphicsPlan(backend: .direct3D9, source: .steamProfile))
        XCTAssertEqual(dx9.switches, ["d3d9=mtld3d"])
        XCTAssertFalse(dx9.mayPresentWithVulkan)
        var settings = GameSettings()
        settings.backend = .wineD3D
        entry.gameSettings = settings
        XCTAssertEqual(GraphicsPlan.resolve(entry, enabled: true).backend, .wineD3D)
    }

    func testDiscoveryEnablesVulkanPacingOnlyForNewSupportedGames() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let exe = directory.appendingPathComponent("Game.exe")
        try writePE(["vulkan-1.dll"], to: exe)
        let entry = AppEntry(name: "Game", executablePath: exe.path, architecture: .x64)
        let store = LibraryStore(root: directory)
        let automatic = LibraryDiscovery.preparedEntries([entry], existing: [], automaticGraphics: true, store: store)
        XCTAssertEqual(automatic.first?.adaptivePerformance, true)
        XCTAssertEqual(LibraryDiscovery.preparedEntries([entry], existing: [entry], automaticGraphics: true, store: store), [entry])
        XCTAssertEqual(LibraryDiscovery.preparedEntries([entry], existing: [], automaticGraphics: false, store: store), [entry])
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writePE(_ libraries: [String], to url: URL) throws {
        var bytes = Data(repeating: 0, count: 1024)
        func put(_ value: UInt32, at offset: Int, bytes width: Int = 4) {
            for index in 0..<width {
                bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8))
            }
        }
        let optional = 64 + 24
        let optionalSize = 240
        let section = optional + optionalSize
        put(0x5a4d, at: 0, bytes: 2)
        put(64, at: 60)
        put(0x4550, at: 64)
        put(0x8664, at: 68, bytes: 2)
        put(1, at: 70, bytes: 2)
        put(UInt32(optionalSize), at: 84, bytes: 2)
        put(0x22, at: 86, bytes: 2)
        put(0x20b, at: optional, bytes: 2)
        put(16, at: optional + 108)
        put(0x1000, at: optional + 120)
        put(UInt32((libraries.count + 1) * 20), at: optional + 124)
        put(0x1000, at: section + 12)
        put(512, at: section + 16)
        put(512, at: section + 20)
        for (index, name) in libraries.enumerated() {
            let stringOffset = 128 + index * 48
            put(UInt32(0x1000 + stringOffset), at: 512 + index * 20 + 12)
            bytes.replaceSubrange(512 + stringOffset ..< 512 + stringOffset + name.utf8.count, with: name.utf8)
        }
        try bytes.write(to: url)
    }
}
