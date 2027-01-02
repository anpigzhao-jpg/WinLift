# WinLift · 轻启

[English](#english) · [简体中文](#简体中文)

## English

**WinLift is a native launcher for Windows programs on Apple silicon Macs.** Add Windows executables and installed Steam games to one library, then configure graphics, latency, and benchmarks per game. On supported Macs, Mach9 runs x86 and x64 Windows programs through Wine and FEX without requiring Rosetta.

### Features

- **Choose where WinLift looks for Windows apps and games.** Quick Scan checks Downloads, common game and installation folders, and folders you add every 10 minutes. Full Disk Scan checks readable locations on local and mounted external disks every 30 minutes. Automatic scans pause when WinLift moves to the background or starts a game. Use the scan menu or Run Settings to set a mode or scan on demand.
- **Clean up after Steam uninstalls.** When automatic scanning is enabled, WinLift checks its known Steam games when you return to the window. After Steam removes the installation, WinLift removes the card and moves the game's WinLift logs, caches, and local Steam data identified by App ID to the macOS Trash. Shared Windows folders and save locations without an App ID are kept.
- **Configure each game.** Choose a Direct3D backend, mouse input path, DX12 frame queue, and Metal HUD settings. DXMT spatial upscaling and experimental FEX JIT caching are available for compatible games.
- **Record and compare performance.** On macOS with `metalperftrace`, record presented FPS, GPU time, CPU path time, and the interval from GPU completion to presentation. Vulkan frame recording adds P95 and P99 submission intervals. Each benchmark can also store input-to-display latency measured from video.
- **Tune Vulkan frame pacing.** WinLift can test a frame cap for Vulkan and DX12 games that present through Vulkan, then revert a cap if performance regresses. Low-input-latency mode disables WinLift's wait before presentation.

### Requirements

| Feature | Requirements |
| --- | --- |
| WinLift launcher | Targets macOS 11 and later on Apple silicon. Hardware must support the installed OS. |
| Bundled Mach9 | Apple silicon and signed Mach9 Wine. Mach9 0.4.0 requires macOS 26.4 or later. The 0.8.0 build requires macOS 27 or later. |
| Compatibility Wine | The multi-engine package includes Wine Stable for macOS 11–15 and 26.0–26.3. [Rosetta](https://support.apple.com/en-us/102527) is required. Mach9 graphics profiles are unavailable in this mode. |
| Vulkan frame pacing and recording | Build with Mach9 and Vulkan-Headers. |
| Metal benchmarks | `/usr/bin/metalperftrace` is present on the system. |
| External Wine or CrossOver | Select an installed engine in Run Settings. Per-game Mach9 profiles and Steam import use the bundled engine. |

Mach9 routes DX9 through mtld3d, DX10/11 through DXMT, and DX12 through vkd3d-proton and KosmicKrisp. KosmicKrisp also translates Windows Vulkan to Metal. Games must support the selected graphics API. Compatibility varies with the game, anti-cheat, DRM, engine, and macOS version. [Mach9 internals](https://github.com/athei/mach9/blob/v0.4.0/docs/internals.md)

### Install on a Mac

The multi-engine arm64 build selects a compatible runtime on the target Mac. Use the same engine family when reopening an existing Wine bottle. WinLift checks the bottle before switching between Mach9 and Intel Wine.

1. Open `WinLift-v<version>-macos-arm64.dmg` in Finder.
2. Drag the entire **WinLift** folder to **Applications** in the disk image window.
3. Eject the disk image and open `WinLift.app` inside the copied folder. Drop a trusted standalone EXE into the window. WinLift selects bundled Mach9 and prepares the Wine environment on first launch.

The arm64 ZIP on the release page also includes Mach9. Unzip it and move the entire `WinLift` folder to Applications. The universal ZIP from GitHub Actions requires an installed Wine engine selected in Run Settings. [GitHub Releases](https://github.com/anpigzhao-jpg/WinLift/releases)

To upgrade an existing unified installation, quit WinLift and all Windows programs. Copy only the new `WinLift.app` into your existing `WinLift` folder so that your installed games, saves, and settings stay in place. When upgrading from v0.2.1 or earlier, quit the old app and install the whole folder. WinLift moves the old library and containers on first launch.

Locally built disk images use ad hoc app signing by default. For distribution, use Developer ID signing and Apple notarization. [Apple packaging guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

### Windows fonts

The Mach9 build includes Simplified and Traditional Chinese sans-serif and serif fonts, Kai and FangSong fonts, Latin fonts compatible with Segoe UI, Arial, Times New Roman, Courier New, Calibri and Cambria, and Japanese and Korean fallback fonts. When a Windows program starts, WinLift checks its Wine bottle and repairs missing font files, registrations and fallback rules for GDI and DirectWrite. GDI can fall back to Chinese text for missing characters in symbol families including Marlett, Symbol, Webdings and Wingdings. Existing icons keep their original glyphs. Relaunch a program to pick up the new fonts. [Graphics and font tests](Validation/WindowsGraphicsTest/README.md)

The included fonts are redistributable alternatives. Wine can use an original font already present in a bottle's `drive_c/windows/Fonts` directory. The bundled font license files are in `WinLift.app/Contents/Resources/WindowsFonts`, and the build pins the [upstream files and checksums](Resources/WindowsFonts/sources.tsv).

### Build from source

Install the macOS Command Line Tools with Swift 5.9 or later. Run the command below, or double-click `Build.command` to build and reveal the result in Finder under `dist/Local`.

```sh
./scripts/build-macos.sh --arch native
```

A clean checkout builds the launcher. To bundle Mach9 and the Vulkan pacing layer, download and extract `wine-v0.4.0-macos-arm64.tar.xz` and Vulkan-Headers v1.4.321, then pass the `wine` and `include` directories to the build script. [Mach9 v0.4.0](https://github.com/athei/mach9/releases/tag/v0.4.0) · [Vulkan-Headers v1.4.321](https://github.com/KhronosGroup/Vulkan-Headers/releases/tag/v1.4.321)

```sh
./scripts/build-macos.sh --arch arm64 --dmg \
  --wine-runtime "/path/to/wine" \
  --vulkan-headers "/path/to/Vulkan-Headers/include"
```

For the multi-engine build, place Mach9 under `BuildInputs/winlift-mach9-v0.4.0/wine` and `BuildInputs/winlift-mach9-v0.8.0/wine`. Put Vulkan-Headers in `BuildInputs/Vulkan-Headers-1.4.321/include`. Run `bash scripts/fetch-compatibility-wine.sh` to download and verify [Wine Stable 11.0_1](https://github.com/Gcenx/macOS_Wine_builds/releases/tag/11.0_1), then run `bash scripts/build-macos.sh --arch arm64`. The script includes the available engines regardless of the build host. Passing `--wine-runtime` selects a single Mach9 tree. Check the included engines in the build log. Add `--dmg` for a disk image and `--output-dir` for a separate output folder. [Mach9 0.8.0](https://github.com/athei/mach9/releases/tag/v0.8.0)

### First run

Choose **Language** in the menu bar or **Interface Language** in Run Settings to switch between Simplified Chinese and English. WinLift remembers the selection.

1. Open WinLift and choose bundled Mach9 or an installed engine in Run Settings.
2. Windows EXEs appear as the scan finds them. Use **Scan Apps → Add Scan Folder** for another location, or drop a trusted EXE to add it manually. Right-click an installer or other card to hide it. The **Hidden** filter lets you restore it.
3. Run the Windows `SteamSetup.exe` in WinLift and finish the Steam installation. The Steam client and installed games appear when automatic search is on. **Import Steam Games** is available in every scan mode.
4. Open Performance on a game card and save a profile. Restart Steam through WinLift once after an upgrade to pick up the rule file. Later changes apply the next time the game starts.
5. For a baseline, choose the profile without automatic frame pacing, save it, and relaunch the game. Use the same route, quality settings, resolution, and refresh rate. Record three runs per profile and compare cold and warm caches separately.

With Vulkan Adaptive Pacing enabled, choose a Minimum FPS Target and Pacing Intensity in the game's Performance settings. WinLift keeps its caps at or above the target, releases its cap during sustained dips, and resumes testing after recovery. Low intensity samples and tests less often. The target guides WinLift's frame pacing. The frame rate the game can reach still depends on the hardware and in-game settings.

With bundled Mach9, **Run Settings → Apple Silicon Graphics** can auto-select a backend for each game. WinLift checks the launch arguments entered in WinLift and then the Windows executable's graphics imports. Games with unclear or conflicting information use the engine defaults. A game's manual setting in **Performance** takes priority. Diagnostics records the selected profile and the information used on launch.

For lower queue latency with bundled DX12, select **Up to 1 Frame** under **DX12 Presentation**. **Up to 2 Frames** gives the GPU more room when a scene is busy. Vulkan telemetry runs on a background queue, including when recording raw frame timings.

If DX12 playback stalls with VSync, try **Immediate Presentation** and relaunch the app. This overrides vertical sync and may cause tearing or increase power consumption. Switch back to **Automatic** to restore the default. The short translation block option for standalone 32-bit executables is experimental and off by default. It can speed up short jobs and slow sustained computation. Metal benchmark recordings require active rendering for at least 80% of the collected interval.

### Compare Apple Game Porting Toolkit with Mach9

In **Run Settings → Choose GPTK**, select a separately installed `Game Porting Toolkit.app`, Wine folder, or `wine64` with D3DMetal configured. WinLift also detects a toolkit placed in the workspace's `Engines` folder or installed in Applications. Follow Apple's instructions for the runtime and any Rosetta requirement. [Apple Game Porting Toolkit](https://developer.apple.com/games/game-porting-toolkit/)

For a standalone 64-bit Windows program, launch the same card once per engine. The GPTK runtime uses a separate bottle in `GameData/GPTK`. With Mach9, use **Use Baseline Without Adaptive Pacing** and keep the other engine options at their defaults. Keep the scene label, duration, cache condition, resolution and graphics settings the same across engines, and record at least three runs per engine. **Performance** shows the median for each engine and GPTK's FPS as a percentage of Mach9 when the records match.

### Files and caches

| Location | Contents |
| --- | --- |
| `WinLift/WinLift.app` | Launcher and bundled Wine engine |
| `WinLift/Config/` | Settings, library, benchmark history, and per-game profiles |
| `WinLift/Downloads/` | Imported installers, standalone EXEs, and portable game folders |
| `WinLift/GameData/` | Wine bottles named by app and ID, including installed files and saves |
| `WinLift/Cache/` | Per-app rendering caches and Windows temporary files |
| `WinLift/Logs/` | Per-launch output, captured performance data, and benchmark history |

Use **Diagnostics → Open Logs Folder** to browse the archives. The live view shows the last 400 lines. WinLift checks for expired diagnostics at startup and hourly while open, removing records older than 30 days once they are no longer in use.

Open **WinLift Folder** from the sidebar. Use **File → Add Game Folder** to bring in a portable game together with its DLLs and assets. Close Windows apps before moving the entire WinLift folder or clearing caches. Steam games use their shared Steam bottle. Existing custom Windows folder mappings retain their original targets.

WinLift uses English folder names and ASCII file names for new managed files. An imported EXE can still display its original name in the library. Files inside portable game folders keep their original names. When upgrading a workspace with localized folder names, quit Steam and any other Windows programs before opening the new version so WinLift can migrate the folder names and keep the Windows Downloads and Temp links working.

The main window opens while WinLift reads the library in the background. On the first Windows launch in a new bottle, bundled Wine initializes the environment and registers its font substitutions. Later launches reuse the prepared bottle and its rendering cache. Games can still compile new shaders as you reach new scenes.

If the Steam window fails to open, quit Steam and right-click its card in WinLift to choose **Launch Steam in Compatibility Mode**. This uses software rendering for the Steam interface. Open **Diagnostics** to inspect the launch log.

### Validation and license

GitHub Actions runs the core tests on macOS and uploads a universal launcher ZIP as a workflow artifact. The ZIP contains the launcher. Local validation covers Steam game import, DX11 Metal metrics, the DX12 two-frame queue, and Vulkan frame statistics. On an M1 Pro, the DX11 startup screen of *Scritchy Scratchy* at 1920×1200 recorded a median of about 86 FPS across three runs. Use it as a baseline for the same machine and scene.

WinLift source is available under the [MIT License](LICENSE). Mach9, Wine, and other third-party engines have their own licenses. Obtain the signed Mach9 runtime from its upstream release.

---

## 简体中文

**WinLift 是面向 Apple 芯片 Mac 的原生 Windows 程序启动器。** 它把 EXE 和已安装的 Steam 游戏放进同一个启动栏，并提供逐游戏的图形后端、低延迟和性能基准设置。搭配 Mach9，在支持的 Mac 上可通过 Wine 和 FEX 运行 Windows x86、x64 程序，无需 Rosetta。

### 能做什么

- **选择自动搜索范围。** 快速扫描每 10 分钟检查「下载」、常用游戏和安装位置，以及你添加的文件夹。全盘扫描每 30 分钟检查本机和外接磁盘上的可读位置。WinLift 退到后台或开始启动游戏时会暂停自动扫描。可在扫描菜单或「运行设置」切换模式，扫描菜单也可立即手动扫描。
- **自动清理 Steam 卸载残留。** 开启自动扫描后，切回 WinLift 时会检查库里已有的 Steam 游戏。确认 Steam 已卸载后，WinLift 会移除游戏卡片，把专属日志、缓存和按 Steam App ID 存放的本机数据移到废纸篓。共享的 Windows 目录和无法确认归属的存档会保留。
- **为每款游戏配置运行方式。** 可选 Direct3D 后端、鼠标输入路径、DX12 帧队列和 Metal HUD。具备相应后端时，还可尝试 DXMT 空间升频与 FEX JIT 缓存。
- **记录和对比性能。** 在支持 `metalperftrace` 的 macOS 上，记录实际呈现的 FPS、GPU 时间、CPU 路径时间和 GPU 完成后的呈现时间。Vulkan 逐帧记录可额外计算提交间隔的 P95/P99。可随基准记录录像实测的鼠标到画面延迟。
- **自动试调 Vulkan 帧间隔。** 对兼容的 Vulkan 和经 Vulkan 呈现的 DX12 游戏，WinLift 会在开启自动调度时试用帧率上限，并在效果退步时撤回。低输入延迟模式会关闭 WinLift 在呈现前加入的限帧等待。

### 系统和引擎

| 功能 | 要求 |
| --- | --- |
| WinLift 启动器 | 目标为 macOS 11 或更新版本的 Apple 芯片 Mac。每款 Mac 都需要使用硬件本身支持的系统。 |
| 内置 Mach9 | Apple 芯片和经过签名的 Mach9 Wine。0.4.0 需要 macOS 26.4 或更高版本，0.8.0 需要 macOS 27 或更高版本。 |
| 兼容版 Wine | 多引擎包为 macOS 11 至 15 和 26.0 至 26.3 提供 Wine Stable。需要 [Rosetta](https://support.apple.com/zh-cn/102527)，此模式不支持 Mach9 图形调度。 |
| Vulkan 自动调度和逐帧记录 | 构建时加入 Mach9 和 Vulkan-Headers。 |
| Metal 性能基准 | 系统提供 `/usr/bin/metalperftrace`。 |
| 外部引擎 | 可在「运行设置」选择已安装的 Wine 或 CrossOver。按游戏的 Mach9 配置和 Steam 导入流程适用于内置引擎。 |

在 Mach9 中，DX9 由 mtld3d 转为 Metal，DX10/11 由 DXMT 转为 Metal，DX12 经 vkd3d-proton 和 KosmicKrisp 呈现，Windows Vulkan 由 KosmicKrisp 转为 Metal。游戏本身需要支持所选 API。兼容性视游戏、反作弊、DRM、引擎和 macOS 版本而定。 [Mach9 引擎文档](https://github.com/athei/mach9/blob/v0.4.0/docs/internals.md)

### 在 Mac 上安装

多引擎 arm64 版本会在目标 Mac 上选择可用引擎。已有的游戏环境请继续使用原引擎。WinLift 会在 Mach9 和 Intel Wine 之间切换前检查环境类型。

1. 在访达里双击 `WinLift-v<版本>-macos-arm64.dmg`。
2. 在磁盘映像窗口里，把整个 **WinLift 文件夹**拖到 **应用程序**。
3. 推出磁盘映像，再打开已复制文件夹里的 `WinLift.app`。把信任的独立 EXE 拖进窗口，WinLift 会自动使用内置 Mach9，并在第一次运行时准备 Wine 环境。

GitHub Release 的 arm64 ZIP 也内置 Mach9。解压后把整个 `WinLift` 文件夹移到「应用程序」。GitHub Actions 提供的 universal ZIP 需要在「运行设置」中选择已安装的 Wine 引擎。 [GitHub Releases](https://github.com/anpigzhao-jpg/WinLift/releases)

已经在使用统一文件夹的版本时，先退出 WinLift 和所有 Windows 程序，再把新的 `WinLift.app` 复制到现有文件夹里，以保留游戏、存档和设置。从 v0.2.1 或更早版本升级时，退出旧版后安装整个文件夹，首次打开会迁移旧版应用库和容器。

本机构建的 DMG 默认包含临时签名的应用。面向其他电脑发布时，可用 Developer ID 签名并做 Apple 公证。 [Apple 打包指南](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

### Windows 字体

内置 Mach9 的构建包含简繁中文黑体、宋体、楷体、仿宋，兼容 Segoe UI、Arial、Times New Roman、Courier New、Calibri、Cambria 等名称的英文字体，以及日文和韩文回退字体。WinLift 启动 Windows 程序时会检查对应容器，补齐 GDI 和 DirectWrite 所需的字体文件、注册和回退规则。Marlett、Symbol、Webdings 和 Wingdings 等符号字体缺失的中文字符可以通过 GDI 使用备用字体，已有图标仍使用原字形。正在运行的程序重开后会读到新字体。[图形与字体测试](Validation/WindowsGraphicsTest/README.md)

内置字体为可分发的兼容字体。容器 `drive_c/windows/Fonts` 里已有的原版字体仍可使用。字体授权随包放在 `WinLift.app/Contents/Resources/WindowsFonts`，构建时按[上游文件和校验值](Resources/WindowsFonts/sources.tsv)打包。

### 从源码构建

安装 macOS Command Line Tools（Swift 5.9 或更新版本），在项目目录运行以下命令。也可以双击 `Build.command`，在 Finder 中打开 `dist/Local` 的构建结果。

```sh
./scripts/build-macos.sh --arch native
```

上面的命令在干净的源码检出中生成启动器。要构建带 Mach9 和 Vulkan 调度模块的版本，从上游下载 `wine-v0.4.0-macos-arm64.tar.xz` 和 Vulkan-Headers v1.4.321，解压后提供 `wine` 目录和头文件的 `include` 目录。 [Mach9 v0.4.0](https://github.com/athei/mach9/releases/tag/v0.4.0) · [Vulkan-Headers v1.4.321](https://github.com/KhronosGroup/Vulkan-Headers/releases/tag/v1.4.321)

```sh
./scripts/build-macos.sh --arch arm64 --dmg \
  --wine-runtime "/path/to/wine" \
  --vulkan-headers "/path/to/Vulkan-Headers/include"
```

多引擎构建会读取 `BuildInputs/winlift-mach9-v0.4.0/wine`、`BuildInputs/winlift-mach9-v0.8.0/wine` 和 `BuildInputs/Vulkan-Headers-1.4.321/include`。运行 `bash scripts/fetch-compatibility-wine.sh` 下载并校验 [Wine Stable 11.0_1](https://github.com/Gcenx/macOS_Wine_builds/releases/tag/11.0_1)，再执行 `bash scripts/build-macos.sh --arch arm64`。打包时会包含本地可用的引擎，运行时根据目标系统选择。指定 `--wine-runtime` 时仅打包所选 Mach9。请核对构建日志中的引擎清单。可用 `--output-dir` 指定输出目录，加上 `--dmg` 可生成拖拽安装包。 [Mach9 0.8.0](https://github.com/athei/mach9/releases/tag/v0.8.0)

### 第一次使用

在菜单栏的「语言」或运行设置的「界面语言」里切换简体中文和英文。WinLift 会记住你的选择。

1. 打开 WinLift，在「运行设置」选择内置 Mach9 或本机安装的引擎。
2. Windows EXE 会随着扫描结果陆续出现在应用库。可以通过扫描菜单添加指定文件夹，也可以手动拖入信任的 EXE。右键可隐藏安装器等卡片，之后可在「已隐藏」恢复。
3. 在 WinLift 启动 Windows 版 `SteamSetup.exe` 并完成安装。启用自动搜索时，Steam 客户端和已安装的游戏会自动出现。所有扫描模式下都可以手动点「导入 Steam 游戏」。
4. 打开游戏卡片上的「性能」，保存所需配置。升级后首次使用 Steam 游戏规则时，从 WinLift 重启 Steam。规则随后在游戏下次启动时生效。
5. 要对比设置，先用「设为无调度基线」，保存并重新启动游戏。固定相同路线、画质、分辨率和刷新率，每套配置录三轮，冷缓存与热缓存分别比较。

开启「Vulkan 自动调度」后，可以在各游戏的「性能」里设置最低目标帧率和调度强度。WinLift 的限帧上限会至少达到设定值，持续低于目标时会撤掉限帧，恢复后再继续试调。低强度减少采样和试调频率。游戏实际能达到的帧率仍取决于硬件和游戏内设置。

使用内置 Mach9 时，可在「运行设置 → Apple 芯片图形方案」启用按游戏自动选择。WinLift 先检查在软件里填写的启动参数，再看 Windows 程序的图形依赖。信息不明确或有冲突时沿用引擎默认。「性能」里为单款游戏选择的后端优先。每次启动都会在「诊断」记录使用的方案和依据。

使用内置引擎运行 DX12 游戏时，可在「DX12 呈现」选择「最多 1 帧」来减少排队。重负载场景可切回「最多 2 帧」。Vulkan 的调度日志和逐帧记录由后台队列写入。

如果 DX12 开启垂直同步时出现卡顿，可尝试「立即呈现」并重启该程序。这个选项会覆盖垂直同步，可能引起画面撕裂或增加耗电。选「自动」即可恢复。独立 32 位程序可试用「32 位短代码块」，默认关闭。短任务可能更快，持续计算可能变慢。Metal 性能测试要求有效画面覆盖至少 80% 的采集时段。

### 对比 Apple Game Porting Toolkit 和 Mach9

在「运行设置 → 选择 GPTK」选取已配置 D3DMetal 的 `Game Porting Toolkit.app`、Wine 目录或 `wine64`。WinLift 也会识别工作区 `Engines` 文件夹和「应用程序」里的 GPTK。请按照苹果的说明准备运行环境，必要时安装 Rosetta。 [苹果 Game Porting Toolkit](https://developer.apple.com/games/game-porting-toolkit/)

对独立的 64 位 Windows 程序，在同一张游戏卡片上分别用两个引擎启动。GPTK 会使用 `GameData/GPTK` 里的独立容器。用 Mach9 测试时先选择「设为无调度基线」，其他引擎选项使用默认值。两边使用相同的场景标签、时长、缓存条件、分辨率和画质，每个引擎至少录三轮。记录匹配时，「性能」会显示两个引擎的帧率中位数，以及 GPTK 相对 Mach9 的帧率百分比。

#### 文件和缓存

| 位置 | 内容 |
| --- | --- |
| `WinLift/WinLift.app` | 启动器和内置 Wine 引擎 |
| `WinLift/Config/` | 设置、启动栏、游戏配置和基准历史 |
| `WinLift/Downloads/` | 导入的安装器、独立 EXE 和免安装游戏文件夹 |
| `WinLift/GameData/` | 按程序名和编号存放的 Wine 容器、安装文件和存档 |
| `WinLift/Cache/` | 按程序存放的渲染缓存和 Windows 临时文件 |
| `WinLift/Logs/` | 每次运行的完整输出、采集的性能数据和基准历史 |

从「诊断 → 打开日志文件夹」可查看归档。页面预览最近 400 行。WinLift 启动时及运行中每小时检查一次，清理已经闲置且超过 30 天的诊断记录。

从侧栏可打开「WinLift 主文件夹」。带 DLL 和资源的免安装游戏用「文件 → 添加游戏文件夹」导入。关闭 Windows 程序后，可以移动整个 WinLift 文件夹或清理缓存。Steam 游戏使用同一个 Steam 容器。已有的自定义 Windows 文件夹映射保留原指向。

WinLift 工作目录使用英文命名，新生成的受管理文件使用 ASCII 文件名。导入的 EXE 可以在卡片上保留原名，便携游戏文件夹里的文件也保留原名。升级带中文工作目录的旧版时，先退出 Steam 和 Windows 程序，再打开新版迁移目录及 Windows 的 Downloads 和 Temp 链接。

主窗口打开后，WinLift 会在后台读取应用库。新容器首次运行 Windows 程序时，内置 Wine 会初始化环境并注册字体替换。之后启动会复用容器和渲染缓存。游戏进入新场景时仍可能需要编译新的着色器。

Steam 窗口打不开时，可以先退出 Steam，再右键 WinLift 里的 Steam 卡片，选择「兼容启动 Steam」。这个模式让 Steam 客户端界面使用软件渲染。启动记录可在「诊断」里查看。

### 验证与许可证

GitHub Actions 在 macOS 上执行核心测试，构建无内置引擎的 universal 启动器，并将 ZIP 保存为该次运行的产物。已有本机验证覆盖 Steam 游戏导入、DX11 Metal 指标、DX12 2 帧队列和 Vulkan 逐帧统计。M1 Pro 上《Scritchy Scratchy》的 DX11 启动画面在 1920×1200 下三轮中位数为约 86 FPS，供同机、同场景对比使用。

WinLift 源码使用 [MIT 许可证](LICENSE)。Mach9、Wine 和其他第三方引擎分别适用各自的许可证。此仓库提供 WinLift 源码与构建脚本，Mach9 运行时来自上游发行包。
