# WinLift runtime checks

Build both Windows workloads with MinGW-w64 using `bash Validation/RuntimePerformance/build.sh` at the repository root. The executables go in `Cache/Engine26`. They use Windows APIs directly and have no runtime-specific code paths.

Run each executable in a disposable bottle set to 192 DPI. The default run exercises integer simulation, 128 worker round trips per sample, multilingual GDI scrolling at two pixel sizes and 512 D3D9 triangle submissions per frame. Supplying an argument skips D3D9. The 96 and 192 document cases use different pixel dimensions within the same session. Verify the actual desktop setting in the first line. Each case discards three warm-up samples. Times include presentation call return for D3D9. They cannot establish physical display latency.

For an independent CPU comparison, run the original Windows 7-Zip console executable for each architecture with `7za.exe b 1 -mmt1 -md20`. Use the same binaries in both bottles. Alternate engine order, discard the first run, report the median of three subsequent runs and record any errors.

To time WinLift's own log collection and frame parser on macOS, build and run this helper with each version of the core.

```sh
mkdir -p Cache/Engine26
xcrun swiftc -O Sources/WinLiftCore/*.swift Validation/RuntimePerformance/LauncherBench.swift -o Cache/Engine26/launcher-bench
Cache/Engine26/launcher-bench
```

The helper measures six batches through the real pipe and log archive. Every output byte is checked after timing. Supply an optional pair of arguments for 50 repeated font checks, the WindowsFonts directory and an initialized **disposable** prefix with the matching pack. The first run includes validation of the registry.

# 复测说明

使用同一份 32 位和 64 位程序对照测试，分别记录运算、线程同步、中英文绘制及 DX9 提交耗时。文档测试在同一个会话内使用两种画布尺寸。实际桌面 DPI 由程序首行报告。另用未修改的 Windows 版 7-Zip 独立复测，交替运行两个引擎，预热一次后取三轮中位数。日志测试会逐字节校验归档内容。字体校验请使用装好对应字体的临时环境。
