# WinLift Windows 渲染与字体测试 / Windows Graphics and Fonts Test

将 x64 或 x86 EXE 拖进 WinLift 应用库，或直接在 Windows 上打开。窗口展示当前系统通过 GDI、DirectWrite 和 Wine 字体替换表提供的字体家族。按 **1–5** 分别切换 DX9、DX10、DX11、DX12 和 Vulkan。用滚轮或 **Page Up / Page Down** 翻页，按 **Esc** 退出。

Open the x64 or x86 EXE in Windows or add it to WinLift. The catalogue lists the font families exposed by GDI, DirectWrite and Wine's font replacements. Press **1–5** to select DX9, DX10, DX11, DX12 or Vulkan. Use the mouse wheel or **Page Up / Page Down** to browse.

字体名下面的 Fallback 标出哪些列使用了备用字体。EN、SC、TC 分别表示英文、简体中文和繁体中文。符号字体保留在目录里，文字样本改用可读的字形。图册在后台线程绘制并最多缓存三页，暂停滚动后会预读一页。快速翻页时会在行与行之间取消过期请求。浏览时不从显卡读回整张图。

The Fallback label identifies the English (EN), Simplified Chinese (SC) or Traditional Chinese (TC) columns that use another typeface. The list retains symbol fonts while showing readable text in their sample columns. The viewer caches up to three pages. A worker draws each page and prepares one adjacent page after a pause. It can cancel an obsolete page between rows. Interactive browsing skips GPU readback.

## 自动验证 / Automated verification

用 `--api dx12 --browse --dx12-timings --compare-dx12` 分别查看上一帧等待、提交、同步回读校验及呈现调用的耗时。对比默认模式和立即呈现时，会检查驱动是否确认使用了立即呈现。主表另列最大耗时及超过 40 毫秒的帧数。批量校验使用同步呈现，连续浏览使用非同步呈现，两组结果不能直接归因于回读。

Use `--api dx12 --browse --dx12-timings --compare-dx12` to log the previous fence wait, submission, verification and Present call separately. The comparison checks the driver log for confirmation of immediate presentation. The summary includes the worst time and number of frames above 40 ms. Batch verification uses sync interval 1 while browsing uses interval 0, so the comparison changes both readback and sync interval.

Run from the WinLift repository on an Apple silicon Mac with Xcode, Python 3, both MinGW-w64 compilers and Vulkan-Headers.

```sh
Validation/WindowsGraphicsTest/build.sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  python3 Validation/WindowsGraphicsTest/run-macos.py --browse
```

The runner uses the Mach9 runtime and redistributable font pack in the installed WinLift app. It creates an isolated Wine bottle and tests both architectures at 96 and 192 DPI. It writes tab-separated summaries, a per-family DirectWrite glyph inventory and raw logs to a dated results folder. Use `--app` to select another WinLift build or `--arch`, `--dpi` and `--api` to run a subset.

A graphics pass requires a hardware device, a GPU clear, uploading each font catalogue page, reading the frame back with the expected RGB pixels, then successful presentation. The batch uses a fixed-size render target. These checks cover the presentation path and texture transfers. Shader, game compatibility and frame rate require separate workloads.

The GDI smoke test compares rendered glyphs for 19 common Windows font names. The DirectWrite test checks 48 selected combinations of font and locale, then checks English, Simplified Chinese and Traditional Chinese for each catalogue entry. Per-family counts can include writing systems the original design does not support. The EXEs enumerate fonts from the system where they run and include no commercial Windows font files.

The automated font audit also checks the GDI glyph IDs used by the viewer. It renders each non-space glyph into a separate cell and flags blank glyphs or repeated Chinese glyph images. Six direct GDI probes exercise Wine font linking without the viewer's fallback. The catalogue TSV includes a fallback bitmask and the three per-column raster error counts. A missing glyph or an incomplete catalogue fails the audit.

Run the EXE with `--batch` for per-page GPU readback, `--fonts-only` for font coverage, or `--browse-benchmark` to advance through the same pages using the viewer's presentation path. `--browse` adds the third mode to the macOS runner. Each PAGE row records the page number, CPU page preparation time and elapsed time through the return of the presentation call, in milliseconds. Summary statistics exclude the first page. The automatic sweep bypasses speculative prefetch. These figures do not measure physical display latency or game FPS.

自动检查还会逐字验证 GDI 实际画出的样本，检测空白和重复的中文占位符。另有六项检查直接使用 Wine 字体链接，不经过图册的备用字体。运行 `--batch` 逐页回读显卡画面，`--fonts-only` 检查字形，`--browse-benchmark` 测试不预读时的连续翻页。汇总统计去掉第一页，单位为毫秒，计时截止到提交画面返回。实际屏幕延迟和游戏帧率需要另外测量。
