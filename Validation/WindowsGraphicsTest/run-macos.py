#!/usr/bin/env python3
"""Exercise the installed WinLift runtime in a disposable Wine bottle."""

import argparse
import csv
import datetime as dt
import os
from pathlib import Path
import plistlib
import re
import shutil
import statistics
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
RULES = {
    "dx9": "d3d9=mtld3d",
    "dx10": "dxgi=dxmt;dll_overrides=d3d12,d3d12core=",
    "dx11": "dxgi=dxmt;dll_overrides=d3d12,d3d12core=",
    "dx12": "dxgi=dxmt;dll_overrides=d3d12,d3d12core=default",
    "vulkan": "",
}
GRAPHICS = re.compile(r"^(GRAPHICS|BROWSE)_RESULT api=(\w+) dpi=(\d+) pages=(\d+)/(\d+) status=(\w+)(?: stage=(.*))?$", re.M)
GLYPHS = re.compile(r"^GLYPH_RESULT cells=(\d+) fallback=(\d+) bad_cells=(\d+) missing=(\d+) links=(\d+/\d+)$", re.M)
PAGES = re.compile(r"^PAGE (\d+) ([0-9.]+) ([0-9.]+)$", re.M)
FONTS = re.compile(r"^FONT_RESULT dpi=(\d+) catalogue=(\d+) gdi=(\d+/\d+) directwrite=(\d+/\d+)$", re.M)


def configure_dpi(dpi, prefix, wine, env, logs):
    value = "y" if dpi == 192 else "n"
    path = prefix.parent / "display.reg"
    path.write_text(
        "Windows Registry Editor Version 5.00\r\n\r\n"
        "[HKEY_CURRENT_USER\\Control Panel\\Desktop]\r\n"
        f'"LogPixels"=dword:{dpi:08x}\r\n\r\n'
        "[HKEY_CURRENT_USER\\Software\\Wine\\Mac Driver]\r\n"
        f'"RetinaMode"="{value}"\r\n', encoding="utf-16",
    )
    run_logged([wine, "reg.exe", "import", path], env, logs / f"dpi-{dpi}-setup.log", 25)
    subprocess.run([wine.with_name("wineserver"), "-w"], env=env, timeout=25, check=True)


def run_logged(command, env, log, timeout, check=True):
    # Wine and vkd3d write diagnostics from other threads. A shared handle
    # can splice a driver message into the middle of a numeric timing row.
    with log.open("wb") as output, tempfile.TemporaryFile() as diagnostics:
        try:
            result = subprocess.run(command, env=env, stdout=output, stderr=diagnostics,
                                    timeout=timeout, check=check)
            code = result.returncode
        except subprocess.TimeoutExpired:
            if check:
                raise
            code = 124
        finally:
            if diagnostics.tell():
                output.write(b"\n--- Diagnostics ---\n")
                diagnostics.seek(0)
                shutil.copyfileobj(diagnostics, output)
    return code, log.read_text(encoding="utf-8", errors="replace")


def initialize(scratch, prefix, wine, font_pack, env, logs):
    helper = scratch / "font-setup"
    modules = scratch / "SwiftModules"
    modules.mkdir(exist_ok=True)
    sources = sorted((ROOT / "Sources/WinLiftCore").glob("*.swift"))
    swift_env = dict(env, CLANG_MODULE_CACHE_PATH=str(modules))
    run_logged(["xcrun", "swiftc", "-O", *sources, HERE / "FontSetup.swift", "-o", helper],
               swift_env, logs / "compile-font-setup.log", 180)
    run_logged([helper, prefix, wine, font_pack, "stage"], env, logs / "font-stage.log", 30)
    run_logged([wine, "wineboot.exe", "--init"], env, logs / "wineboot.log", 90)
    run_logged([helper, prefix, wine, font_pack, "install"], env, logs / "font-register.log", 90)
    subprocess.run([wine.with_name("wineserver"), "-w"], env=env, timeout=25, check=True)


def graphics_case(wine, exe, api, arch, dpi, env, logs, browse=False, immediate=False):
    rules = RULES[api]
    routed = dict(env)
    if rules:
        routed["WINE_COMPATDB"] = f"exe={exe.name};{rules}"
    if immediate:
        assert api == "dx12"
        routed["WINE_COMPATDB"] += f"\nexe={exe.name};env=VKD3D_SWAPCHAIN_PRESENT_MODE=IMMEDIATE"
    mode = "browse" if browse else "graphics"
    variant = "-immediate" if immediate else ""
    name = f"{mode}-{arch}-{dpi}-{api}{variant}.log"
    code, output = run_logged([wine, exe, "--backend", api, "--browse-benchmark" if browse else "--batch"], routed, logs / name, 70, check=False)
    result = GRAPHICS.search(output)
    if result:
        method, actual_api, actual, done, total, status, reason = result.groups()
        if method.lower() != mode or actual_api != api or int(total) == 0 or done != total:
            status, reason = "FAIL", "unexpected mode, API or page count"
        elif actual != str(dpi):
            status, reason = "FAIL", f"expected {dpi} DPI, observed {actual}"
        elif code and status == "PASS":
            status, reason = "FAIL", f"renderer exited with code {code} after presenting"
    else:
        done, total, status = "0", "?", "TIMEOUT" if code == 124 else "FAIL"
        reason = f"no graphics result (exit {code})"
    timings = PAGES.findall(output)
    if status == "PASS" and [int(row[0]) for row in timings] != list(range(1, int(total) + 1)):
        status, reason = "FAIL", "page timings incomplete"
    if status == "PASS" and immediate and "Overriding swapchain present mode to IMMEDIATE" not in output:
        status, reason = "FAIL", "driver did not confirm immediate presentation"
    if status == "PASS" and api == "dx12" and env.get("WINLIFT_TEST_DX12_TIMINGS"):
        if len(re.findall(r"^DX12_TIMING ", output, re.M)) < int(total):
            status, reason = "FAIL", "incomplete DX12 timing samples"
    times = sorted(float(row[2]) for row in timings[1:])
    stats = [round(statistics.median(times), 3), times[(95 * len(times) - 1) // 100],
             times[-1], sum(t > 40 for t in times)] if times else [""] * 4
    print(f"{arch:>3}  {dpi:>3} DPI  {mode+variant:<18} {api:<6} {status:<7} {done}/{total} pages   {reason or ''}", flush=True)
    return [arch, dpi, api, status, f"{done}/{total}", reason or "", name, mode, *stats, "immediate" if immediate else "default"]


def font_case(wine, exe, arch, dpi, env, logs):
    name = f"fonts-{arch}-{dpi}.log"
    code, output = run_logged([wine, exe, "--fonts-only"], env, logs / name, 100, check=False)
    result = FONTS.search(output)
    glyphs = GLYPHS.search(output)
    inventory = [line.split("\t", 1)[1] for line in output.splitlines() if line.startswith("FONT\t")]
    if inventory:
        heading = "Family\tSources (1=GDI, 2=DirectWrite, 4=Wine alias)\tEnglish missing\tSimplified Chinese missing\tTraditional Chinese missing\tFallback (1=EN 2=SC 4=TC)\tGDI EN errors\tGDI SC errors\tGDI TC errors\n"
        (logs / f"font-catalogue-{arch}-{dpi}.tsv").write_text(heading + "\n".join(inventory) + "\n", encoding="utf-8-sig")
    if result and glyphs:
        actual, families, gdi, dwrite = result.groups()
        cells, fallback, bad, missing, links = glyphs.groups()
        good = (code == 0 and actual == str(dpi) and int(families) == len(inventory) > 0
                and int(cells) == len(inventory) * 3 and bad == missing == "0" and links == "6/6")
        print(f"{arch:>3}  {dpi:>3} DPI  fonts  {'PASS' if good else 'FAIL'}  {families} families, GDI {gdi}, DirectWrite {dwrite}, bad cells {bad}/{cells}, links {links}", flush=True)
        return [arch, dpi, "PASS" if good else "FAIL", families, gdi, dwrite, name, *glyphs.groups()]
    print(f"{arch:>3}  {dpi:>3} DPI  fonts  FAIL   no font result (exit {code})", flush=True)
    return [arch, dpi, "FAIL", "?", "?", "?", name, *(["?"] * 5)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=Path("/Applications/WinLift/WinLift.app"))
    parser.add_argument("--output", type=Path, default=ROOT / "dist/GraphicsFontTest")
    parser.add_argument("--arch", nargs="+", choices=["x64", "x86"], default=["x64", "x86"])
    parser.add_argument("--dpi", type=int, nargs="+", choices=[96, 192], default=[96, 192])
    parser.add_argument("--api", nargs="+", choices=RULES, default=list(RULES))
    parser.add_argument("--browse", action="store_true", help="Also time the interactive path without GPU readback")
    parser.add_argument("--dx12-timings", action="store_true", help="Log DX12 fence, submission, verification and present times")
    parser.add_argument("--compare-dx12", action="store_true", help="Also test immediate presentation for DX12")
    args = parser.parse_args()
    bundle = args.app.resolve(strict=True) / "Contents"
    with (bundle / "Info.plist").open("rb") as file:
        info = plistlib.load(file)
    wine = bundle / "Resources/wine/bin/wine"
    fonts = bundle / "Resources/WindowsFonts"
    output = args.output.resolve()
    executables = {arch: output / f"WinLiftGraphicsTest-{arch}.exe" for arch in args.arch}
    for path in [wine, fonts / "revision", *executables.values()]:
        if not path.is_file():
            parser.error(f"Missing {path}. Build the test and select a WinLift app with bundled Mach9.")
    logs = output / ("Results-" + dt.datetime.now().strftime("%Y%m%d-%H%M%S"))
    logs.mkdir()
    revision = (fonts / "revision").read_text().strip()
    (logs / "version.txt").write_text(
        f"WinLift {info['CFBundleShortVersionString']} ({info['CFBundleVersion']})\n"
        f"Engine {info.get('WinLiftEngineRevision', 'bundled Mach9')}\nFont pack {revision}\n", encoding="utf-8",
    )
    print(f"Reports: {logs}", flush=True)
    with tempfile.TemporaryDirectory(prefix="winlift-graphics-") as temporary:
        scratch = Path(temporary)
        prefix = scratch / "TestBottle"
        staged_executables = {arch: Path(shutil.copy2(exe, scratch / exe.name)) for arch, exe in executables.items()}
        env = dict(os.environ, WINEPREFIX=str(prefix), WINEDEBUG="-all", WINESERVER=str(wine.with_name("wineserver")))
        if args.compare_dx12:
            env.pop("VKD3D_SWAPCHAIN_PRESENT_MODE", None)
            env.pop("VKD3D_SWAPCHAIN_LATENCY_FRAMES", None)
        if args.dx12_timings:
            env["WINLIFT_TEST_DX12_TIMINGS"] = "1"
        for key in ("WINEARCH", "WINE_COMPATDB", "WINE_COMPATDB_FILE", "WINEDLLOVERRIDES",
                    "VK_INSTANCE_LAYERS", "VK_LAYER_PATH", "VK_ADD_LAYER_PATH", "FREETYPE_PROPERTIES"):
            env.pop(key, None)
        try:
            initialize(scratch, prefix, wine, fonts, env, logs)
            with (logs / "graphics.tsv").open("w", encoding="utf-8", newline="") as gpu, \
                 (logs / "fonts.tsv").open("w", encoding="utf-8", newline="") as checks:
                gpu_writer = csv.writer(gpu, delimiter="\t")
                font_writer = csv.writer(checks, delimiter="\t")
                gpu_writer.writerow(["Architecture", "DPI", "API", "Status", "Pages", "Detail", "Log", "Mode", "Median ms", "P95 ms",
                                     "Max ms", "Frames over 40 ms", "Presentation"])
                font_writer.writerow(["Architecture", "DPI", "Status", "Families and aliases", "GDI", "DirectWrite", "Log", "Cells", "Fallback", "Bad cells", "Missing", "GDI links"])
                failures = 0
                for dpi in args.dpi:
                    configure_dpi(dpi, prefix, wine, env, logs)
                    for arch, exe in staged_executables.items():
                        result = font_case(wine, exe, arch, dpi, env, logs)
                        font_writer.writerow(result)
                        checks.flush()
                        failures += result[2] != "PASS"
                        for api in args.api:
                            for browse in ([False, True] if args.browse else [False]):
                                modes = [False, True] if api == "dx12" and args.compare_dx12 else [False]
                                for immediate in modes:
                                    result = graphics_case(wine, exe, api, arch, dpi, env, logs, browse, immediate)
                                    gpu_writer.writerow(result)
                                    gpu.flush()
                                    failures += result[3] != "PASS"
        finally:
            if prefix.is_dir():
                # Only the disposable server belonging to this test prefix is stopped.
                subprocess.run([wine.with_name("wineserver"), "-k"], env=env, timeout=10, check=False)
    return int(failures > 0)


if __name__ == "__main__":
    raise SystemExit(main())
