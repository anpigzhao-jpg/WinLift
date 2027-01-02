# WinLift compatibility validation

The distribution build targets macOS 11 on Apple silicon. A successful build verifies the requested deployment target. Only a run on a specific Mac and OS can verify its behavior.

## Verify a complete package

Run the following from the repository root on a Mac with Xcode and Python 3.

```sh
bash Validation/Compatibility/verify-package.sh dist/Build28/WinLift-macos-arm64.zip
```

The check extracts the ZIP into an isolated folder with spaces and Chinese characters. It checks the application signature, deployment target, Swift concurrency back-deployment library, font pack, executable permissions, architecture and engine revisions. The audit reads the macOS minimum version declared by each matching Mach-O slice. It cannot detect every runtime dependency or hardware requirement.

## Exercise the launch path

Supply trusted 32-bit and 64-bit Windows 7-Zip console binaries. On macOS 27 with Rosetta installed, all three engines can be tested. On other Macs select only engines that can actually run on that OS. The test never changes the packaged application or opens the user's library.

```sh
python3 Validation/Compatibility/check.py dist/Build28/WinLift/WinLift.app /path/x86/7za.exe /path/x64/7za.exe --engines WineLegacy Wine26 wine
```

Each engine gets a fresh workspace and an isolated copy of its files. The test launches x86, immediately starts x64 in the same bottle, waits for that bottle's server to finish writing, then launches x86 again. It requires successful exits, one initialization, a verified font installation marker, and an unchanged marker on both reopens. This tests the launcher's Swift core. It does not test Finder, the graphical interface, a game, or hardware input latency.

## Release checks on physical Macs

| Platform | First choice | Important checks |
|---|---|---|
| macOS 11–12 | WineLegacy | Big Sur concurrency library, legacy window handling, Rosetta, fonts |
| macOS 13–15 and 26.0–26.3 | WineLegacy | Finder launch, Rosetta, file import, fonts, reopening |
| macOS 26.4 or newer in the 26 series | Wine26 | Mach9 profiles, graphics, previous bottles |
| macOS 27 | wine | Mach9 profiles, graphics, previous bottles, Intel Wine fallback |

Test only combinations supported by the hardware. Record the chip, OS build, engine, executable architecture and version. Check fresh installations and upgrades separately. Before upgrading a real workspace, quit all Windows processes and back up the workspace. Replace only the application bundle. Do not include a user's library or private logs in shared reports.
