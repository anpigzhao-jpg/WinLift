import Foundation

struct GraphicsPlan: Equatable, Sendable {
    enum Source: Equatable, Sendable { case manual, launchArguments, steamProfile, imports, engineDefault }

    let backend: GraphicsBackend
    let source: Source

    var summary: String {
        let reason: String
        switch source {
        case .manual: reason = AppLanguage.text("手动设置", "Manual setting")
        case .launchArguments: reason = AppLanguage.text("按启动参数", "From launch arguments")
        case .steamProfile: reason = AppLanguage.text("按已知 Steam 游戏", "From the Steam game profile")
        case .imports: reason = AppLanguage.text("按游戏的图形依赖", "From graphics imports")
        case .engineDefault: return backend.title
        }
        return "\(backend.title) · \(reason)"
    }

    static func resolve(_ entry: AppEntry, enabled: Bool) -> Self {
        let settings = entry.gameSettings ?? GameSettings()
        if settings.backend != .automatic {
            return Self(backend: settings.backend, source: .manual)
        }
        let fallback = Self(backend: .engineDefault, source: .engineDefault)
        guard enabled, !entry.isSteamClient else { return fallback }

        let arguments = Set(settings.arguments.compactMap { launchOptions[$0.lowercased()] })
        if let backend = arguments.first {
            return arguments.count == 1 ? Self(backend: backend, source: .launchArguments) : fallback
        }
        if entry.steamGame?.appID == 367500 {
            return Self(backend: .direct3D9, source: .steamProfile)
        }

        let executables = entry.steamGame.map { gameExecutables(at: URL(fileURLWithPath: $0.installationPath)) }
            ?? [URL(fileURLWithPath: entry.executablePath)]
        var backends = Set<GraphicsBackend>()
        for executable in executables {
            backends.formUnion(PEInspector.importedLibraries(executable).compactMap { graphicsLibraries[$0] })
        }
        if backends.contains(.direct3D11) { backends.remove(.direct3D10) }
        guard backends.count == 1, let backend = backends.first else { return fallback }
        return Self(backend: backend, source: .imports)
    }

    var switches: [String] {
        switch backend {
        case .automatic, .engineDefault, .vulkan: []
        case .direct3D9: ["d3d9=mtld3d"]
        case .direct3D10, .direct3D11:
            source == .manual ? ["dxgi=dxmt", "dll_overrides=d3d12,d3d12core="] : ["dxgi=dxmt"]
        case .direct3D12: ["dxgi=dxmt", "dll_overrides=d3d12,d3d12core=default"]
        case .wineD3D: ["d3d9=wined3d", "dxgi=wined3d"]
        }
    }

    var mayPresentWithVulkan: Bool {
        switch backend {
        case .direct3D9, .direct3D10, .direct3D11: false
        default: true
        }
    }

    private static let launchOptions: [String: GraphicsBackend] = [
        "-dx9": .direct3D9, "-d3d9": .direct3D9, "-force-d3d9": .direct3D9,
        "-dx10": .direct3D10, "-d3d10": .direct3D10, "-force-d3d10": .direct3D10,
        "-dx11": .direct3D11, "-d3d11": .direct3D11, "-force-d3d11": .direct3D11,
        "-dx12": .direct3D12, "-d3d12": .direct3D12, "-force-d3d12": .direct3D12,
        "-vulkan": .vulkan, "-force-vulkan": .vulkan
    ]

    private static let graphicsLibraries: [String: GraphicsBackend] = [
        "d3d9.dll": .direct3D9, "d3d10.dll": .direct3D10, "d3d10_1.dll": .direct3D10,
        "d3d10core.dll": .direct3D10,
        "d3d11.dll": .direct3D11, "d3d12.dll": .direct3D12, "d3d12core.dll": .direct3D12,
        "vulkan-1.dll": .vulkan
    ]

    static func gameExecutables(at root: URL) -> [URL] {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        func children(_ folder: URL) -> [URL] {
            (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        }
        let topLevel = children(root)
        let projects = topLevel.filter {
            guard let values = try? $0.resourceValues(forKeys: keys) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }.prefix(32)
        let binaryFolders = ([root] + Array(projects)).flatMap { folder in
            ["Binaries/Win64", "Binaries/Win32"].map { folder.appendingPathComponent($0, isDirectory: true) }
        }
        let executables = (topLevel + binaryFolders.flatMap(children)).filter { file in
            let name = file.deletingPathExtension().lastPathComponent.lowercased()
            guard file.pathExtension.lowercased() == "exe", name != "steam", !name.hasSuffix("launcher"),
                  !["setup", "unins", "crash", "unitycrash", "vc_redist", "eac", "easyanticheat", "battleye"]
                    .contains(where: { name.hasPrefix($0) }),
                  let values = try? file.resourceValues(forKeys: keys)
            else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
        return executables.count <= 48 ? executables : []
    }
}
