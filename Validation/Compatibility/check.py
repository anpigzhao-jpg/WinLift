"""Exercise the launcher in a fresh workspace per engine on a compatible host."""
import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument("app", type=Path)
parser.add_argument("x86", type=Path, help="Trusted standalone 32-bit Windows 7za.exe")
parser.add_argument("x64", type=Path, help="Trusted standalone 64-bit Windows 7za.exe")
parser.add_argument("--output", type=Path, default=Path("Cache/Compatibility"))
parser.add_argument("--engines", nargs="+", choices=["wine", "Wine26", "WineLegacy"],
                    default=["WineLegacy", "Wine26", "wine"])
args = parser.parse_args()
here = Path(__file__).resolve().parent
app = args.app.resolve() / "Contents"
output = args.output.resolve()
output.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="WinLift Test ") as folder:
    temp = Path(folder)
    sources = sorted((here.parents[1] / "Sources/WinLiftCore").glob("*.swift"))
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-module-name", "WinLiftCore",
                    "-emit-module", "-static", "-emit-library", *sources,
                    "-o", temp / "libWinLiftCore.a"], check=True)
    binary = temp / "LaunchCheck"
    subprocess.run(["xcrun", "swiftc", "-I", temp, "-L", temp, "-lWinLiftCore",
                    here / "LaunchCheck.swift", "-o", binary], check=True)
    errors = []
    for engine in args.engines:
        # Omit other engines in our test fixture. Never change the target app.
        workspace = temp / ("独立 测试 " + engine)
        fixture = workspace / "Check.app/Contents"
        resources = fixture / "Resources"
        resources.mkdir(parents=True)
        for name in (engine, "WindowsFonts"):
            subprocess.run(["/usr/bin/ditto", app / "Resources" / name, resources / name], check=True)
        info = plistlib.loads((app / "Info.plist").read_bytes())
        info.update(CFBundleExecutable="Check", CFBundleIdentifier="local.winlift.launchcheck")
        (fixture / "Info.plist").write_bytes(plistlib.dumps(info))
        executable = fixture / "MacOS/Check"
        executable.parent.mkdir()
        shutil.copy2(binary, executable)
        tools = [shutil.copy2(path, workspace / name) for path, name in
                 [(args.x86, "x86.exe"), (args.x64, "x64.exe")]]
        log = output / (engine + ".log")
        with log.open("wb") as out:
            result = subprocess.run([executable, workspace, engine, *tools], cwd=workspace,
                                    stdout=out, stderr=out, timeout=340)
        report = log.read_text(errors="replace")
        if result.returncode or any(f"PASS {engine} {bits}" not in report for bits in ("x86", "x64")):
            errors.append(engine)
            print(engine, "failed", result.returncode, log, flush=True)
        else:
            print(engine, "x86 and x64 passed, font registration present", flush=True)
    if errors:
        raise SystemExit("Failed engines " + ", ".join(errors))
