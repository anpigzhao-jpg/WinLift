import XCTest
@testable import WinLiftCore

final class WinLiftCoreTests: XCTestCase {
    private var temporary: URL!

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("WinLiftTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: temporary) }

    func testPEArchitecturesAndDLLDetection() throws {
        for architecture in PEArchitecture.allCases {
            let exe = try fixture(name: "\(architecture.rawValue).EXE", architecture: architecture)
            XCTAssertEqual(try PEInspector.inspect(exe).architecture, architecture)
        }
        let dll = try fixture(name: "renamed-library.exe", dll: true)
        XCTAssertTrue(try PEInspector.inspect(dll).isDLL)
        XCTAssertThrowsError(try LibraryStore(root: temporary).makeEntry(for: dll))
    }

    func testMalformedAndTruncatedExecutableRejected() throws {
        let exe = try fixture()
        var bytes = try Data(contentsOf: exe)
        bytes[60] = 0xff; bytes[61] = 0xff; bytes[62] = 0xff; bytes[63] = 0xff
        try bytes.write(to: exe)
        XCTAssertThrowsError(try PEInspector.inspect(exe))
        try Data("MZ".utf8).write(to: exe)
        XCTAssertThrowsError(try PEInspector.inspect(exe))
        let text = temporary.appendingPathComponent("document.txt")
        try Data().write(to: text)
        XCTAssertThrowsError(try PEInspector.inspect(text))
    }

    func testOptionalHeaderAndExecutableFlagValidated() throws {
        let exe = try fixture()
        var bytes = try Data(contentsOf: exe)
        bytes[64 + 24] = 0x0b; bytes[64 + 25] = 0x01 // x64 with x86 optional header
        try bytes.write(to: exe)
        XCTAssertThrowsError(try PEInspector.inspect(exe))
        _ = try fixture()
        bytes = try Data(contentsOf: exe)
        bytes[64 + 22] = 0
        try bytes.write(to: exe)
        XCTAssertThrowsError(try PEInspector.inspect(exe))
    }

    func testLibraryRoundTripDoesNotCopyApplicationFiles() throws {
        let exe = try fixture(name: "My App.exe")
        let store = LibraryStore(root: temporary.appendingPathComponent("data"))
        let entry = try store.makeEntry(for: exe)
        try store.save([entry])
        XCTAssertEqual(try store.load(), [entry])
        XCTAssertEqual(entry.executablePath, exe.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.bottleURL(for: entry.id).path))
        try Data("bad-json".utf8).write(to: store.libraryURL)
        XCTAssertThrowsError(try store.load(), "Corrupt state must never silently replace the user's library")
    }

    func testWineArgumentsPreservePathsAndIndependentPrefix() throws {
        let exe = try fixture(name: "game '; $(touch PWNED) 中文.exe")
        let runtime = try fakeRuntime()
        let store = LibraryStore(root: temporary.appendingPathComponent("data"))
        let entry = try store.makeEntry(for: exe)
        let plan = try LaunchPlan.make(entry: entry, runtime: runtime, bottle: nil, store: store)
        XCTAssertEqual(plan.arguments, [exe.path])
        XCTAssertEqual(plan.workingDirectory.path, temporary.path)
        XCTAssertEqual(plan.environment["WINEPREFIX"], store.bottleURL(for: entry.id, name: entry.name).path)
        XCTAssertNotNil(plan.preparation)
        let other = try store.makeEntry(for: exe)
        XCTAssertNotEqual(store.bottleURL(for: entry.id), store.bottleURL(for: other.id))
    }

    func testReadyWinePrefixSkipsInitialization() throws {
        let entry = try LibraryStore(root: temporary).makeEntry(for: fixture())
        let store = LibraryStore(root: temporary.appendingPathComponent("data"))
        let prefix = store.bottleURL(for: entry.id)
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        try Data().write(to: prefix.appendingPathComponent(".winlift-ready"))
        XCTAssertNotNil(try LaunchPlan.make(entry: entry, runtime: fakeRuntime(), bottle: nil, store: store).preparation)
        try Data().write(to: prefix.appendingPathComponent("system.reg"))
        XCTAssertNil(try LaunchPlan.make(entry: entry, runtime: fakeRuntime(), bottle: nil, store: store).preparation)
    }

    func testInstalledExecutableReusesItsInitializedWinLiftBottle() throws {
        let store = LibraryStore(root: temporary.appendingPathComponent("data"))
        let prefix = store.bottleURL(for: UUID())
        let exe = prefix.appendingPathComponent("drive_c/Program Files/App.exe")
        try FileManager.default.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture(), to: exe)
        let entry = try store.makeEntry(for: exe)
        let runtime = try fakeRuntime()

        let fresh = try LaunchPlan.make(entry: entry, runtime: runtime, bottle: nil, store: store)
        XCTAssertEqual(fresh.prefix, store.bottleURL(for: entry.id, name: entry.name))

        try Data().write(to: prefix.appendingPathComponent(".winlift-ready"))
        try Data().write(to: prefix.appendingPathComponent("system.reg"))

        let installed = try LaunchPlan.make(entry: entry, runtime: runtime, bottle: nil, store: store)
        XCTAssertEqual(installed.prefix?.path, prefix.resolvingSymlinksInPath().path)
        XCTAssertEqual(installed.environment["WINEPREFIX"], installed.prefix?.path)
        XCTAssertNil(installed.preparation)
    }

    func testDiscoveryFindsSteamClientAndInstalledGameInSetupBottle() throws {
        let files = FileManager.default
        let store = LibraryStore(root: temporary.appendingPathComponent("WinLift"))
        try files.createDirectory(at: store.downloadsDirectory, withIntermediateDirectories: true)
        let setup = store.downloadsDirectory.appendingPathComponent("SteamSetup (2).exe")
        try files.copyItem(at: fixture(architecture: .x86), to: setup)
        let installer = try store.makeEntry(for: setup)
        XCTAssertTrue(installer.isSteamInstaller)
        XCTAssertEqual(LibraryDiscovery.scanWorkspace(store: store).map(\.name), [installer.name])

        let prefix = store.bottleURL(for: installer.id, name: installer.name)
        let steam = prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam")
        let game = steam.appendingPathComponent("steamapps/common/DDDA")
        try files.createDirectory(at: game, withIntermediateDirectories: true)
        try Data().write(to: prefix.appendingPathComponent("system.reg"))
        try Data().write(to: prefix.appendingPathComponent(".winlift-ready"))
        try files.copyItem(at: setup, to: steam.appendingPathComponent("steam.exe"))
        try files.copyItem(at: setup, to: game.appendingPathComponent("DDDA.exe"))
        let manifest = #""AppState" { "appid" "367500" "name" "Dragon's Dogma" "installdir" "DDDA" "StateFlags" "4" }"#
        try Data(manifest.utf8).write(to: steam.appendingPathComponent("steamapps/appmanifest_367500.acf"))

        let discovered = LibraryDiscovery.scanWorkspace(store: store, known: [installer])
        XCTAssertEqual(discovered.map(\.name), ["Steam", "Dragon's Dogma"])
        let client = try XCTUnwrap(discovered.first(where: \.isSteamClient))
        let play = try XCTUnwrap(discovered.first(where: { $0.steamGame != nil }))
        XCTAssertEqual(client.architecture, .x86)
        XCTAssertEqual(play.librarySource, .steam)
        XCTAssertEqual(play.libraryPath, game.appendingPathComponent("DDDA.exe").resolvingSymlinksInPath().path)
        let plan = try LaunchPlan.make(entry: play, runtime: fakeRuntime(), bottle: nil, store: store)
        XCTAssertEqual(plan.prefix?.path, prefix.resolvingSymlinksInPath().path)
        XCTAssertEqual(plan.arguments, [client.executablePath, "-applaunch", "367500"])
        XCTAssertNil(plan.preparation)
    }

    func testSteamUninstallRequiresReadableLibraryAndMissingManifestAndGameFolder() throws {
        let files = FileManager.default
        let store = LibraryStore(root: temporary.appendingPathComponent("WinLift"))
        let prefix = store.bottleURL(for: UUID())
        let client = prefix.appendingPathComponent("drive_c/Steam/steam.exe")
        let steamapps = client.deletingLastPathComponent().appendingPathComponent("steamapps")
        let common = steamapps.appendingPathComponent("common")
        let game = common.appendingPathComponent("Game")
        let manifest = steamapps.appendingPathComponent("appmanifest_42.acf")
        try files.createDirectory(at: game, withIntermediateDirectories: true)
        for file in ["system.reg", ".winlift-ready"] { try Data().write(to: prefix.appendingPathComponent(file)) }
        try Data().write(to: manifest)

        var entry = AppEntry(name: "Game", executablePath: client.path, architecture: .x64)
        entry.steamGame = SteamGame(appID: 42, installationPath: game.path)
        func confirmed(installed: [AppEntry] = []) -> [AppEntry] {
            SteamLibrary.confirmedUninstalledGames(known: [entry], installed: installed, store: store)
        }

        XCTAssertTrue(confirmed().isEmpty)
        try files.removeItem(at: manifest)
        XCTAssertTrue(confirmed().isEmpty)
        try files.removeItem(at: game)
        XCTAssertEqual(confirmed().map(\.id), [entry.id])

        var relocated = entry
        relocated.steamGame = SteamGame(appID: 42, installationPath: temporary.appendingPathComponent("Moved Game").path)
        XCTAssertTrue(confirmed(installed: [relocated]).isEmpty)
        let catalog = steamapps.appendingPathComponent("libraryfolders.vdf")
        try Data(#""libraryfolders" {"1" {"path" "D:\\SteamLibrary" "apps" {"42" "12345"}}}"#.utf8).write(to: catalog)
        XCTAssertTrue(confirmed().isEmpty, "An offline library still registers this game")
        let stale = "\"libraryfolders\" {\"0\" {\"path\" \"\(client.deletingLastPathComponent().path)\" \"apps\" {\"42\" \"12345\"}}}"
        try Data(stale.utf8).write(to: catalog)
        XCTAssertEqual(confirmed().map(\.id), [entry.id], "The old library no longer has the install or manifest")
        try files.removeItem(at: catalog)
        try files.removeItem(at: common)
        XCTAssertTrue(confirmed().isEmpty)
    }

    func testSteamUninstallRecyclesOwnedDataAndCanRetryPartialCleanup() throws {
        let files = FileManager.default
        let root = temporary.resolvingSymlinksInPath().appendingPathComponent("WinLift")
        let store = LibraryStore(root: root)
        let prefix = store.bottleURL(for: UUID())
        let steam = prefix.appendingPathComponent("drive_c/Steam")
        let steamapps = steam.appendingPathComponent("steamapps")
        let game = steamapps.appendingPathComponent("common/Game")
        let manifest = steamapps.appendingPathComponent("appmanifest_42.acf")
        try files.createDirectory(at: game.deletingLastPathComponent(), withIntermediateDirectories: true)
        for marker in ["system.reg", ".winlift-ready"] { try Data().write(to: prefix.appendingPathComponent(marker)) }

        var entry = AppEntry(name: "Game", executablePath: steam.appendingPathComponent("steam.exe").path, architecture: .x64)
        entry.steamGame = SteamGame(appID: 42, installationPath: game.path)
        let id = entry.id.uuidString
        let cache = store.cacheDirectory.appendingPathComponent("Rendering/Renamed-\(id)")
        let saves = steam.appendingPathComponent("userdata/1234/42")
        let cacheOfOtherGame = steamapps.appendingPathComponent("shadercache/43")
        let sharedProfile = prefix.appendingPathComponent("drive_c/users/test/AppData/Local/Shared")
        let steamCache = steamapps.appendingPathComponent("shadercache/42")
        let external = temporary.appendingPathComponent("ExternalCache")
        for folder in [cache, saves, cacheOfOtherGame, sharedProfile, steamCache, external] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let link = store.cacheDirectory.appendingPathComponent("Rendering/Linked-\(id)")
        try files.createSymbolicLink(at: link, withDestinationURL: external)
        let performance = store.configurationDirectory.appendingPathComponent("Performance/\(id).json")
        try files.createDirectory(at: performance.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: performance)

        let logGroup: URL
        do {
            let run = try store.startDiagnosticRun(for: entry)
            logGroup = run.directory.deletingLastPathComponent()
            try withExtendedLifetime(run) {
                XCTAssertFalse(try SteamLibrary.recycleUninstalledData(for: entry, store: store) { _ in
                    XCTFail("No files should move while the diagnostic run is active")
                })
            }
        }
        let obsolete = [logGroup, cache, saves, steamCache, performance]
        let obsoletePaths = Set(obsolete.compactMap { store.relativeComponents($0, in: root) })
        XCTAssertEqual(obsoletePaths.count, obsolete.count)
        let recovered = temporary.appendingPathComponent("Recovered")
        try files.createDirectory(at: recovered, withIntermediateDirectories: true)
        var moves: [[String]] = []
        func recycle(_ source: URL) throws {
            let path = try XCTUnwrap(store.relativeComponents(source, in: root))
            try files.moveItem(at: source, to: recovered.appendingPathComponent("\(moves.count)-\(source.lastPathComponent)"))
            moves.append(path)
        }

        try Data().write(to: manifest)
        XCTAssertFalse(try SteamLibrary.recycleUninstalledData(for: entry, store: store, recycle: recycle))
        XCTAssertTrue(moves.isEmpty)
        try files.removeItem(at: manifest)

        XCTAssertThrowsError(try SteamLibrary.recycleUninstalledData(for: entry, store: store) { source in
            guard moves.isEmpty else { throw CocoaError(.fileWriteNoPermission) }
            try recycle(source)
        })
        XCTAssertEqual(moves.count, 1)
        XCTAssertTrue(try SteamLibrary.recycleUninstalledData(for: entry, store: store, recycle: recycle))
        XCTAssertEqual(Set(moves), obsoletePaths)
        for folder in [cacheOfOtherGame, sharedProfile, link, external] {
            XCTAssertTrue(files.fileExists(atPath: folder.path))
        }
    }

    func testCustomSteamLocationAndEpicManifestUseOriginalBottle() throws {
        let files = FileManager.default
        let store = LibraryStore(root: temporary.appendingPathComponent("WinLift"))
        let prefix = store.bottleURL(for: UUID())
        let client = prefix.appendingPathComponent("drive_c/Apps/Steam/steam.exe")
        let manifests = prefix.appendingPathComponent("drive_c/ProgramData/Epic/EpicGamesLauncher/Data/Manifests")
        let drives = prefix.appendingPathComponent("dosdevices")
        let epic = temporary.appendingPathComponent("Library/Game/Binaries/Launch.exe")
        for folder in [client.deletingLastPathComponent(), manifests, drives, epic.deletingLastPathComponent()] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let exe = try fixture()
        try files.copyItem(at: exe, to: client)
        try files.copyItem(at: exe, to: epic)
        try files.createSymbolicLink(atPath: drives.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
        try files.createSymbolicLink(at: drives.appendingPathComponent("d:"), withDestinationURL: temporary.appendingPathComponent("Library"))
        let registry = #"""
        [Software\\Valve\\Steam] 1700000000
        "InstallPath"="C:\\Apps\\Steam"
        """#
        try Data(registry.utf8).write(to: prefix.appendingPathComponent("system.reg"))
        try Data().write(to: prefix.appendingPathComponent(".winlift-ready"))
        let manifest = #"{"DisplayName":"Epic Game","InstallLocation":"D:\\Game","LaunchExecutable":"Binaries\\Launch.exe","bIsIncompleteInstall":false}"#
        try Data(manifest.utf8).write(to: manifests.appendingPathComponent("game.item"))
        let incomplete = manifest.replacingOccurrences(of: "false", with: "true")
        try Data(incomplete.utf8).write(to: manifests.appendingPathComponent("incomplete.item"))

        let found = LibraryDiscovery.scanWorkspace(store: store)
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(found.first(where: \.isSteamClient)?.executablePath, client.resolvingSymlinksInPath().path)
        let entry = try XCTUnwrap(found.first(where: { $0.librarySource == .epic }))
        XCTAssertEqual(entry.name, "Epic Game")
        XCTAssertEqual(entry.libraryPath, epic.resolvingSymlinksInPath().path)
        let plan = try LaunchPlan.make(entry: entry, runtime: fakeRuntime(), bottle: nil, store: store)
        XCTAssertEqual(plan.prefix?.path, prefix.resolvingSymlinksInPath().path)
        XCTAssertNil(plan.preparation)
    }

    func testDiskDiscoveryKeepsHiddenEntriesAndIgnoresInvalidExecutables() throws {
        let files = FileManager.default
        let store = LibraryStore(root: temporary.appendingPathComponent("WinLift"))
        let root = temporary.appendingPathComponent("Games")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let exe = root.appendingPathComponent("Game.EXE")
        try files.copyItem(at: fixture(), to: exe)
        try files.copyItem(at: fixture(name: "helper.dll", dll: true), to: root.appendingPathComponent("NotApp.exe"))
        try Data("plain text".utf8).write(to: root.appendingPathComponent("Fake.exe"))

        let found = LibraryDiscovery.scanDisk([root, root], store: store, known: [])
        XCTAssertEqual(found.map(\.executablePath), [exe.resolvingSymlinksInPath().path])
        var entry = try XCTUnwrap(found.first)
        entry.isHidden = true
        try store.save([entry])
        XCTAssertEqual(try store.load(), [entry])
        XCTAssertTrue(LibraryDiscovery.scanDisk([root], store: store, known: try store.load()).isEmpty)
    }

    func testQuickScanFindsLikelyDownloadsAndInstallLocations() throws {
        let store = LibraryStore(root: temporary.appendingPathComponent("WinLift"))
        let home = temporary.appendingPathComponent("Home")
        let prefix = store.bottleURL(for: UUID())
        let drive = prefix.appendingPathComponent("drive_c")
        let fixture = try fixture()
        let files = FileManager.default
        let locations = [
            home.appendingPathComponent("Downloads/Setup.exe"),
            home.appendingPathComponent("Games/Portable.exe"),
            home.appendingPathComponent("Documents/Project/BuildTool.exe"),
            store.downloadsDirectory.appendingPathComponent("WinLiftSetup.exe"),
            drive.appendingPathComponent("Program Files/Game/Installed.exe"),
            drive.appendingPathComponent("users/user/AppData/Local/Programs/App/PerUser.exe"),
            drive.appendingPathComponent("RootGame.exe"),
            drive.appendingPathComponent("users/user/AppData/Local/Temp/Unrelated.exe")
        ]
        for location in locations {
            try files.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: fixture, to: location)
        }
        try Data().write(to: prefix.appendingPathComponent("system.reg"))
        try Data().write(to: prefix.appendingPathComponent(".winlift-ready"))

        let quick = LibraryDiscovery.scanDisk(LibraryDiscovery.folders(for: .quick, home: home), store: store, known: [])
        XCTAssertEqual(Set(quick.map(\.name)), ["Setup", "Portable"])
        XCTAssertTrue(LibraryDiscovery.scanDisk([home], store: store, known: []).contains { $0.name == "BuildTool" })
        let workspace = LibraryDiscovery.scanWorkspace(store: store, mode: .quick)
        XCTAssertEqual(Set(workspace.map(\.name)), ["WinLiftSetup", "Installed", "PerUser", "RootGame"])
        XCTAssertTrue(LibraryDiscovery.scanWorkspace(store: store, mode: .full).contains { $0.name == "Unrelated" })
        XCTAssertTrue(LibraryDiscovery.scanWorkspace(store: store, mode: .off).isEmpty)
        XCTAssertTrue(LibraryDiscovery.folders(for: .off, home: home).isEmpty)
    }

    func testScanModePersistsAndOldSettingsRemainReadable() throws {
        let store = LibraryStore(root: temporary)
        try FileManager.default.createDirectory(at: store.configurationDirectory, withIntermediateDirectories: true)
        let settingsFile = store.configurationDirectory.appendingPathComponent("settings.json")
        try Data(#"{"runtimeID":"","customPath":"","bottle":"","autoLaunch":false}"#.utf8).write(to: settingsFile)
        var settings = try store.loadSettings()
        XCTAssertNil(settings.libraryScanMode)
        XCTAssertFalse(settings.autoLaunch)
        for mode in LibraryScanMode.allCases {
            settings.libraryScanMode = mode
            try store.saveSettings(settings)
            XCTAssertEqual(try store.loadSettings().libraryScanMode, mode)
        }
    }

    func testAutomaticLibraryScanIntervals() {
        XCTAssertEqual(LibraryScanMode.quick.automaticRefreshInterval, 600)
        XCTAssertEqual(LibraryScanMode.full.automaticRefreshInterval, 1_800)
        XCTAssertNil(LibraryScanMode.off.automaticRefreshInterval)
    }

    func testWorkspaceMigrationPreservesSteamDataAfterMovingMainFolder() throws {
        let legacy = temporary.appendingPathComponent("Legacy")
        let id = UUID()
        let bottle = legacy.appendingPathComponent("Bottles/\(id.uuidString)")
        let steam = bottle.appendingPathComponent("drive_c/Steam/steam.exe")
        let install = bottle.appendingPathComponent("drive_c/Steam/steamapps/common/Game")
        try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture(), to: steam)
        try Data().write(to: bottle.appendingPathComponent("system.reg"))
        try Data().write(to: bottle.appendingPathComponent(".winlift-ready"))
        var entry = try LibraryStore(root: legacy).makeEntry(for: steam)
        entry.steamGame = SteamGame(appID: 42, installationPath: install.path)
        try JSONEncoder().encode([entry]).write(to: legacy.appendingPathComponent("library.json"))

        let store = LibraryStore(root: temporary.appendingPathComponent("WinLift"))
        try store.prepareWorkspace(migratingFrom: legacy)
        let moved = temporary.appendingPathComponent("Moved WinLift")
        try FileManager.default.moveItem(at: store.root, to: moved)
        let portable = LibraryStore(root: moved)
        let reopened = try XCTUnwrap(portable.load().first)
        XCTAssertEqual(reopened.id, entry.id)
        XCTAssertNotNil(portable.initializedBottle(containing: URL(fileURLWithPath: reopened.executablePath)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(reopened.steamGame?.installationPath)))
        XCTAssertTrue(reopened.executablePath.hasPrefix(moved.path + "/"))
    }

    func testLocalizedWorkspaceRemapsDownloadedExecutablesAndPreservesDisplayNames() throws {
        let files = FileManager.default
        let root = temporary.appendingPathComponent("WinLift")
        let oldDownloads = root.appendingPathComponent("下载")
        let oldConfig = root.appendingPathComponent("配置")
        for folder in [oldDownloads, oldConfig] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let name = "游戏安装器"
        let old = oldDownloads.appendingPathComponent("\(name).exe")
        try files.copyItem(at: fixture(), to: old)
        let conflictingName = LibraryStore.safeDownloadName(name, isDirectory: false) + ".exe"
        let prior = Data("existing download".utf8)
        try prior.write(to: oldDownloads.appendingPathComponent(conflictingName))
        let entry = AppEntry(name: name, executablePath: "下载/\(name).exe", architecture: .x64)
        try JSONEncoder().encode([entry]).write(to: oldConfig.appendingPathComponent("library.json"))

        let store = LibraryStore(root: root)
        let legacy = temporary.appendingPathComponent("Legacy")
        try store.prepareWorkspace(migratingFrom: legacy)
        try store.prepareWorkspace(migratingFrom: legacy)
        let migrated = try XCTUnwrap(store.load().first)
        let target = URL(fileURLWithPath: migrated.executablePath)
        XCTAssertEqual(migrated.name, name)
        XCTAssertEqual(migrated.id, entry.id)
        XCTAssertTrue(target.lastPathComponent.utf8.allSatisfy { $0 < 128 })
        XCTAssertNotEqual(target.lastPathComponent, conflictingName)
        XCTAssertEqual(try PEInspector.inspect(target).architecture, .x64)
        XCTAssertEqual(try Data(contentsOf: store.downloadsDirectory.appendingPathComponent(conflictingName)), prior)
        XCTAssertFalse(files.fileExists(atPath: oldDownloads.path))
    }

    func testSteamWindowRequestUsesInstalledPrefixAndPreservesGameLaunch() async throws {
        let store = LibraryStore(root: temporary.appendingPathComponent("data"))
        let prefix = store.bottleURL(for: UUID())
        let exe = prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam/Steam.exe")
        try FileManager.default.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture(architecture: .x86), to: exe)
        var client = try store.makeEntry(for: exe)
        let runtime = try fakeRuntime()

        XCTAssertThrowsError(try LaunchPlan.make(entry: client, runtime: runtime, bottle: nil, store: store,
                                                 showSteamWindow: true))
        try Data().write(to: prefix.appendingPathComponent(".winlift-ready"))
        try Data().write(to: prefix.appendingPathComponent("system.reg"))

        let opening = try LaunchPlan.make(entry: client, runtime: runtime, bottle: nil, store: store)
        XCTAssertEqual(opening.arguments, [client.executablePath, "steam://open/library"])
        XCTAssertEqual(opening.environment["WINEPREFIX"], prefix.resolvingSymlinksInPath().path)
        XCTAssertNil(opening.preparation)

        var settings = GameSettings()
        settings.launchArguments = "-silent"
        client.gameSettings = settings
        let custom = try LaunchPlan.make(entry: client, runtime: runtime, bottle: nil, store: store)
        XCTAssertEqual(custom.arguments, [client.executablePath, "-silent"])
        let showing = try LaunchPlan.make(entry: client, runtime: runtime, bottle: nil, store: store,
                                          showSteamWindow: true)
        XCTAssertEqual(showing.arguments, opening.arguments)
        XCTAssertEqual(showing.environment["WINEPREFIX"], opening.environment["WINEPREFIX"])
        let repaired = try LaunchPlan.make(entry: client, runtime: runtime, bottle: nil, store: store,
                                           steamCompatibilityMode: true)
        XCTAssertEqual(repaired.arguments, [client.executablePath, "-cef-disable-gpu", "-silent"])

        var game = client
        game.gameSettings = nil
        game.steamGame = SteamGame(appID: 12345, installationPath: prefix.path)
        let playing = try LaunchPlan.make(entry: game, runtime: runtime, bottle: nil, store: store)
        XCTAssertEqual(playing.arguments, [client.executablePath, "-applaunch", "12345"])
        XCTAssertThrowsError(try LaunchPlan.make(entry: game, runtime: runtime, bottle: nil, store: store,
                                                 showSteamWindow: true))
        XCTAssertThrowsError(try LaunchPlan.make(entry: game, runtime: runtime, bottle: nil, store: store,
                                                 steamCompatibilityMode: true))
        let failing = try fakeRuntime(script: "#!/bin/sh\nprintf 'test Steam startup failure\\n'\nexit 23\n")
        do {
            try await WineLauncher(root: store.root).showSteamWindow(entry: client, runtime: failing)
            XCTFail("An early Steam window launch failure must be reported")
        } catch let error as WinLiftError {
            guard case .processFailed(_, 23) = error else { return XCTFail("Unexpected launch error: \(error)") }
        }
        let log = try String(contentsOf: store.logURL(for: client.id), encoding: .utf8)
        XCTAssertTrue(log.contains("test Steam startup failure"))
    }

    func testFontPackPreservesExistingFontsAndRetriesIncompleteRegistration() throws {
        let fonts = temporary.appendingPathComponent("pack", isDirectory: true)
        let prefix = temporary.appendingPathComponent("bottle", isDirectory: true)
        let windowsFonts = prefix.appendingPathComponent("drive_c/windows/Fonts", isDirectory: true)
        let drives = prefix.appendingPathComponent("dosdevices", isDirectory: true)
        let files = FileManager.default
        for directory in [fonts, windowsFonts, drives] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(at: drives.appendingPathComponent("c:"),
                                     withDestinationURL: prefix.appendingPathComponent("drive_c", isDirectory: true))
        try Data("revision-1".utf8).write(to: fonts.appendingPathComponent("revision"))
        let rules = #"""
        [FontAliases]
        HKCU,"%Replacements%","Segoe UI",0x2,"Selawik"
        HKCU,"%Replacements%","宋体",0x2,"Noto Serif CJK SC"
        [FontLinks]
        HKLM,"%SystemLink%","Segoe UI",0x10008,"%SansSC%"
        [Strings]
        SansSC="NotoSansCJKsc-Regular.otf,Noto Sans CJK SC"
        """#
        try rules.write(to: fonts.appendingPathComponent("compatibility.inf"), atomically: true, encoding: .utf8)
        let userRegistry = #"""
        WINE REGISTRY Version 2

        [Software\\Wine\\Fonts\\Replacements] 0
        "Segoe UI"="User Interface Font"
        "\x5b8b\x4f53"="Noto Serif CJK SC"

        [Software\\WinLift\\Fonts] 0
        "Compatibility-revision-1"="1"
        """#
        let systemRegistry = #"""
        WINE REGISTRY Version 2

        [Software\\Microsoft\\Windows NT\\CurrentVersion\\FontLink\\SystemLink] 0
        "Segoe UI"=str(7):"Custom.ttf,Custom\0NotoSansCJKsc-Regular.otf,Noto Sans CJK SC\0"

        [Software\\Microsoft\\Windows NT\\CurrentVersion\\Fonts] 0
        "WinLift existing (TrueType)"="existing.ttf"
        "WinLift new (OpenType)"="new.otf"
        """#
        let user = prefix.appendingPathComponent("user.reg")
        let system = prefix.appendingPathComponent("system.reg")
        func installRules(_ arguments: [String]) throws -> Int32 {
            if arguments.first == "rundll32.exe" {
                try userRegistry.write(to: user, atomically: true, encoding: .utf8)
                try systemRegistry.write(to: system, atomically: true, encoding: .utf8)
            }
            return 0
        }
        try Data("bundled font".utf8).write(to: fonts.appendingPathComponent("existing.ttf"))
        try Data("new font".utf8).write(to: fonts.appendingPathComponent("new.otf"))
        let existing = windowsFonts.appendingPathComponent("existing.ttf")
        try Data("user font".utf8).write(to: existing)

        let pack = WineFontPack(directory: fonts)
        try pack.stageFonts(in: prefix)
        XCTAssertTrue(FileManager.default.fileExists(atPath: windowsFonts.appendingPathComponent("new.otf").path))
        XCTAssertThrowsError(try pack.install(in: prefix) { $0.first == "reg.exe" ? 1 : 0 })
        XCTAssertTrue(try pack.install(in: prefix) { arguments in
            if arguments.first == "rundll32.exe" {
                XCTAssertTrue(arguments.last?.hasPrefix(#"C:\windows\WinLiftFontSetup\winlift-fonts-"#) == true)
                let setup = prefix.appendingPathComponent("drive_c/windows/WinLiftFontSetup")
                let file = try XCTUnwrap(files.contentsOfDirectory(at: setup, includingPropertiesForKeys: nil).first)
                let generated = try String(contentsOf: file, encoding: .utf16)
                XCTAssertTrue(generated.contains(#""WinLift new (OpenType)",0x1000,"new.otf""#))
            }
            return try installRules(arguments)
        })
        XCTAssertFalse(try pack.install(in: prefix) { _ in
            XCTFail("The installed revision should skip Wine setup")
            return 1
        })
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "user font")
        try userRegistry.replacingOccurrences(of: #""\x5b8b\x4f53"="Noto Serif CJK SC""#, with: "")
            .write(to: user, atomically: true, encoding: .utf8)
        XCTAssertTrue(try pack.install(in: prefix, run: installRules))
        try systemRegistry.replacingOccurrences(of: #"NotoSansCJKsc-Regular.otf,Noto Sans CJK SC\0"#, with: "")
            .write(to: system, atomically: true, encoding: .utf8)
        XCTAssertTrue(try pack.install(in: prefix, run: installRules))
        try systemRegistry.replacingOccurrences(of: #""WinLift new (OpenType)"="new.otf""#, with: "")
            .write(to: system, atomically: true, encoding: .utf8)
        XCTAssertTrue(try pack.install(in: prefix, run: installRules))
        XCTAssertEqual(try String(contentsOf: user, encoding: .utf8), userRegistry)
        let installed = windowsFonts.appendingPathComponent("new.otf")
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), "new font")
        try files.removeItem(at: installed)
        XCTAssertThrowsError(try pack.install(in: prefix) { $0.first == "reg.exe" ? 1 : 0 })
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), "new font")
        XCTAssertFalse(files.fileExists(atPath: prefix.appendingPathComponent(".winlift-fonts").path))
        XCTAssertTrue(try pack.install(in: prefix, run: installRules))
        try Data().write(to: installed)
        XCTAssertTrue(try pack.install(in: prefix, run: installRules))
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), "new font")
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "user font")
    }

    func testSteamUpdaterExitRequiresRelaunchMessageFromThisRun() throws {
        let logs = temporary.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let path = logs.appendingPathComponent("bootstrap_log.txt")
        let relaunch = Data("[2026-12-26 23:10:50] Update complete, launching Steam...\r\n".utf8)
        try relaunch.write(to: path)
        let currentRun = SteamBootstrapLog(in: temporary)
        XCTAssertFalse(currentRun.isUpdateRestart(exitCode: 42))
        let writer = try FileHandle(forWritingTo: path)
        try writer.seekToEnd()
        try writer.write(contentsOf: relaunch)
        try writer.close()
        XCTAssertTrue(currentRun.isUpdateRestart(exitCode: 42))
        XCTAssertFalse(currentRun.isUpdateRestart(exitCode: 1))

        let chineseRun = SteamBootstrapLog(in: temporary)
        XCTAssertFalse(chineseRun.isUpdateRestart(exitCode: 42))
        let chineseWriter = try FileHandle(forWritingTo: path)
        try chineseWriter.seekToEnd()
        try chineseWriter.write(contentsOf: Data("[2026-12-28 20:56:46] 更新完成，正在启动 Steam...\r\n".utf8))
        try chineseWriter.close()
        XCTAssertTrue(chineseRun.isUpdateRestart(exitCode: 42))
        XCTAssertFalse(chineseRun.isUpdateRestart(exitCode: 1))
    }

    func testManagedEnglishNamesReuseAnExistingRenderingCache() throws {
        let store = LibraryStore(root: temporary.appendingPathComponent("WinLift"))
        let exe = try fixture(name: "龙之信条.exe")
        let entry = try store.makeEntry(for: exe)
        let imported = try store.importExecutable(exe)
        XCTAssertEqual(imported.name, "龙之信条")
        XCTAssertEqual(URL(fileURLWithPath: imported.executablePath).lastPathComponent, "Setup.exe")
        XCTAssertEqual(WorkspacePaths.namedFolder(entry.name, id: entry.id), "App-\(entry.id.uuidString)")

        let runtime = try fakeRuntime()
        let existing = store.cacheDirectory.appendingPathComponent("Rendering/Long Zhi Xin Tiao-\(entry.id.uuidString)")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let cache = WorkspacePaths.renderingCache(for: entry, runtime: runtime, root: store.root)
        XCTAssertEqual(cache.deletingLastPathComponent().standardizedFileURL.path, existing.standardizedFileURL.path)
    }

    func testCrossOverUsesExistingBottleWithoutWinePrefixOrGraphicsOverrides() throws {
        let exe = try fixture()
        let entry = try LibraryStore(root: temporary).makeEntry(for: exe)
        let wine = try fakeRuntime()
        let cx = WineRuntime(name: "CrossOver", executableURL: wine.executableURL, kind: .crossOver)
        let store = LibraryStore(root: temporary)
        let bottle = "Gaming ' $(touch PWNED)"
        let plan = try LaunchPlan.make(entry: entry, runtime: cx, bottle: bottle, store: store, availableBottles: [bottle])
        XCTAssertEqual(plan.arguments, ["--bottle", bottle, "--wait-children", "--workdir", exe.deletingLastPathComponent().path,
                                       "--start", exe.path])
        XCTAssertNil(plan.environment["WINEPREFIX"])
        XCTAssertNil(plan.preparation)
        XCTAssertNil(plan.prefix)
        XCTAssertThrowsError(try LaunchPlan.make(entry: entry, runtime: cx, bottle: nil, store: store))
        XCTAssertThrowsError(try LaunchPlan.make(entry: entry, runtime: cx, bottle: "../invalid", store: store))
        XCTAssertThrowsError(try LaunchPlan.make(entry: entry, runtime: cx, bottle: "Missing Bottle", store: store, availableBottles: []))
    }

    func testWindowsARM64FailsWithUsefulError() throws {
        let entry = try LibraryStore(root: temporary).makeEntry(for: fixture(architecture: .arm64))
        XCTAssertThrowsError(try LaunchPlan.make(entry: entry, runtime: fakeRuntime(), bottle: nil,
                                               store: LibraryStore(root: temporary))) { error in
            XCTAssertEqual(error as? WinLiftError, .unsupportedARMExecutable)
        }
    }

    func testRuntimeDiscoveryPrefersExplicitBinary() throws {
        let runtime = try fakeRuntime()
        let found = RuntimeDiscovery.discover(customPath: runtime.executableURL.path)
        XCTAssertEqual(found.first?.executableURL, runtime.executableURL)
        XCTAssertEqual(found.first?.kind, .wine)
        XCTAssertTrue(RuntimeDiscovery.discover(customPath: "/nonexistent/wine").allSatisfy { $0.executableURL.path != "/nonexistent/wine" })
    }

    func testRuntimeProbeCapturesVersion() async throws {
        let runtime = try fakeRuntime(script: "#!/bin/sh\nprintf 'wine-test-1.0\\n'\n")
        let version = try await RuntimeProbe.check(runtime)
        XCTAssertEqual(version, "wine-test-1.0")
    }

    func testRuntimeProbeDeadlineKillsEngineIgnoringTermination() async throws {
        let runtime = try fakeRuntime(script: "#!/bin/sh\ntrap '' TERM\nwhile :; do :; done\n")
        let start = Date()
        do {
            _ = try await RuntimeProbe.check(runtime, timeout: 0.2)
            XCTFail("The probe must fail on a nonresponsive engine")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(AppLanguage.text("超时", "timed out")))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testActualProcessReceivesLiteralPathAndPreservedWorkingDirectory() throws {
        let exe = try fixture(name: "game '; $(touch PWNED) 中文.exe")
        let store = LibraryStore(root: temporary.appendingPathComponent("data"))
        let entry = try store.makeEntry(for: exe)
        let runtime = try fakeRuntime(script: "#!/bin/sh\nprintf 'ARG:%s\\nPWD:%s\\n' \"$1\" \"$PWD\"\n")
        let boot = runtime.executableURL.deletingLastPathComponent().appendingPathComponent("wineboot")
        try script("#!/bin/sh\ntouch \"$WINEPREFIX/system.reg\"\n", at: boot)
        let launcher = WineLauncher(root: store.root)
        let done = expectation(description: "Launch finishes")
        let transcript = EventTranscript()
        try launcher.launch(entry: entry, runtime: runtime) { event in
            transcript.append(event)
            switch event {
            case .finished:
                XCTAssertFalse(launcher.isRunning(entryID: entry.id), "Terminal callbacks must permit an immediate relaunch")
                done.fulfill()
            case .failed: done.fulfill()
            default: break
            }
        }
        wait(for: [done], timeout: 5)
        XCTAssertTrue(transcript.events.contains(.preparing))
        XCTAssertTrue(transcript.events.contains(.running))
        XCTAssertTrue(transcript.events.contains(.finished(0)))
        let log = try String(contentsOf: store.logURL(for: entry.id))
        XCTAssertTrue(log.contains("ARG:\(exe.path)"), log)
        let workingDirectory = try XCTUnwrap(log.split(whereSeparator: \.isNewline).first { $0.hasPrefix("PWD:") }, log)
        let reportedDirectory = URL(fileURLWithPath: String(workingDirectory.dropFirst("PWD:".count)), isDirectory: true)
        XCTAssertEqual(reportedDirectory.resolvingSymlinksInPath().path, temporary.resolvingSymlinksInPath().path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.appendingPathComponent("PWNED").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.bottleURL(for: entry.id).appendingPathComponent(".winlift-ready").path))
    }

    func testDuplicateLaunchRejectedAndStopCancelsCurrentProcess() throws {
        let entry = try LibraryStore(root: temporary).makeEntry(for: fixture())
        let runtime = try fakeRuntime(script: "#!/bin/sh\nexec sleep 20\n")
        let store = LibraryStore(root: temporary.appendingPathComponent("data"))
        let prefix = store.bottleURL(for: entry.id)
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        try Data().write(to: prefix.appendingPathComponent(".winlift-ready"))
        try Data().write(to: prefix.appendingPathComponent("system.reg"))
        let launcher = WineLauncher(root: store.root)
        let running = expectation(description: "Running")
        let cancelled = expectation(description: "Cancelled")
        try launcher.launch(entry: entry, runtime: runtime) { event in
            if event == .running { running.fulfill() }
            if event == .stopped { cancelled.fulfill() }
        }
        wait(for: [running], timeout: 3)
        XCTAssertTrue(launcher.isRunning(entryID: entry.id))
        XCTAssertThrowsError(try launcher.launch(entry: entry, runtime: runtime) { _ in })
        launcher.stop(entryID: entry.id)
        wait(for: [cancelled], timeout: 3)
    }

    func testDetachedChildOutputDoesNotBlockLauncherCompletion() throws {
        let store = LibraryStore(root: temporary.appendingPathComponent("data"))
        let entry = try store.makeEntry(for: fixture())
        let prefix = store.bottleURL(for: entry.id)
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        try Data().write(to: prefix.appendingPathComponent(".winlift-ready"))
        try Data().write(to: prefix.appendingPathComponent("system.reg"))
        // swift-corelibs Foundation on Linux monitors an inherited socket FD.
        // A detached child closes non-stdio descriptors so that implementation
        // detail cannot delay Process termination; stdout/stderr stay open to
        // exercise the independent output-pump lifetime on every platform.
        let runtime = try fakeRuntime(script: "#!/bin/bash\n(for ((fd=3; fd<256; fd++)); do eval \"exec $fd>&-\"; done; sleep 2; printf 'detached child still alive\\n') &\nprintf 'wrapper exiting\\n'\nexit 0\n")
        let launcher = WineLauncher(root: store.root)
        let done = expectation(description: "Wrapper exits without waiting for child stdout EOF")
        let child = expectation(description: "Detached child keeps a working stdout pipe")
        try launcher.launch(entry: entry, runtime: runtime) { event in
            if event == .finished(0) { done.fulfill() }
            if case .output(let text) = event, text.contains("detached child still alive") { child.fulfill() }
        }
        wait(for: [done], timeout: 1.5)
        wait(for: [child], timeout: 3)
    }

    func testToolkitDiscoveryAndLaunchKeepTheMach9BottleSeparate() throws {
        let root = temporary.appendingPathComponent("Toolkit App")
        let binary = root.appendingPathComponent("bin/wine64")
        let library = root.appendingPathComponent("lib/external/D3DMetal.framework/Versions/A/D3DMetal")
        let files = FileManager.default
        try files.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
        try script("#!/bin/sh\nexit 0\n", at: binary)
        XCTAssertNil(RuntimeDiscovery.toolkitExecutable(in: root))
        try Data().write(to: library)
        XCTAssertEqual(RuntimeDiscovery.toolkitExecutable(in: root)?.path, binary.path)
        let runtime = try XCTUnwrap(RuntimeDiscovery.discover(customPath: binary.path).first)
        XCTAssertEqual(runtime.kind, .gamePortingToolkit)

        let store = LibraryStore(root: temporary.appendingPathComponent("Workspace"))
        let entry = try store.makeEntry(for: fixture())
        let mach9 = try LaunchPlan.make(entry: entry, runtime: fakeRuntime(), bottle: nil, store: store)
        let toolkit = try LaunchPlan.make(entry: entry, runtime: runtime, bottle: nil, store: store)
        XCTAssertNotEqual(toolkit.prefix, mach9.prefix)
        XCTAssertEqual(toolkit.prefix?.deletingLastPathComponent().lastPathComponent, "GPTK")
        XCTAssertEqual(toolkit.environment["WINEPREFIX"], toolkit.prefix?.path)
        XCTAssertEqual(toolkit.preparation?.arguments, ["wineboot", "--init"])
        XCTAssertEqual(toolkit.arguments, [entry.executablePath])
        XCTAssertNotEqual(WorkspacePaths.engineKey(for: runtime), WorkspacePaths.engineKey(for: try fakeRuntime()))
    }

    private func fixture(name: String = "test.exe", architecture: PEArchitecture = .x64, dll: Bool = false) throws -> URL {
        var bytes = Data(repeating: 0, count: 512)
        bytes[0] = 0x4d; bytes[1] = 0x5a; bytes[60] = 64
        bytes[64] = 0x50; bytes[65] = 0x45
        let machine: UInt16 = architecture == .x86 ? 0x014c : architecture == .x64 ? 0x8664 : 0xaa64
        bytes[68] = UInt8(machine & 0xff); bytes[69] = UInt8(machine >> 8)
        bytes[84] = architecture == .x86 ? 224 : 240
        bytes[86] = 0x02; bytes[87] = dll ? 0x20 : 0
        bytes[88] = 0x0b; bytes[89] = architecture == .x86 ? 0x01 : 0x02
        let url = temporary.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    private func fakeRuntime(script text: String = "#!/bin/sh\nexit 0\n") throws -> WineRuntime {
        let bin = temporary.appendingPathComponent("Engine With Spaces", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let url = bin.appendingPathComponent("wine")
        try script(text, at: url)
        return WineRuntime(name: "Test Wine", executableURL: url, kind: .wine)
    }

    private func script(_ text: String, at url: URL) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}

private final class EventTranscript: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [LaunchEvent]()
    var events: [LaunchEvent] { lock.lock(); defer { lock.unlock() }; return values }
    func append(_ event: LaunchEvent) { lock.lock(); defer { lock.unlock() }; values.append(event) }
}
