"""Check declared macOS requirements of the active slice of each Mach-O file."""
from pathlib import Path
import struct
import sys

ARM64, X86_64 = 0x100000C, 0x1000007
FAT, MACH64 = bytes.fromhex("cafebabe"), bytes.fromhex("cffaedfe")


def minimum_os(data, cpu):
    if data[:4] == FAT:
        for index in range(struct.unpack_from(">I", data, 4)[0]):
            arch, _, start, size, _ = struct.unpack_from(">IIIII", data, 8 + 20 * index)
            if cpu == arch:
                return minimum_os(data[start:start + size], cpu)
        return None
    if data[:4] != MACH64 or struct.unpack_from("<I", data, 4)[0] != cpu:
        return None
    offset = 32
    for _ in range(struct.unpack_from("<I", data, 16)[0]):
        command, length = struct.unpack_from("<II", data, offset)
        if command in (0x32, 0x24):  # LC_BUILD_VERSION, LC_VERSION_MIN_MACOSX
            start = offset + (12 if command == 0x32 else 8)
            version = struct.unpack_from("<I", data, start)[0]
            return version >> 16, (version >> 8) & 255, version & 255
        offset += length
    raise ValueError("No minimum operating system in Mach-O header")


def audit(directory, cpu, limit):
    count = 0
    for file in directory.rglob("*"):
        if file.is_symlink() or not file.is_file():
            continue
        with file.open("rb") as stream:
            if stream.read(4) not in (FAT, MACH64):
                continue
        version = minimum_os(file.read_bytes(), cpu)
        if version is None:
            continue
        count += 1
        if version > limit:
            raise SystemExit(f"{file} requires {version}, above the expected {limit}")
    if not count:
        raise SystemExit(f"No matching binaries under {directory}")
    print(directory.name, count, "matching binaries within", limit)


if __name__ == "__main__":
    contents = Path(sys.argv[1]) / "Contents"
    audit(contents / "MacOS", ARM64, (11, 0, 0))
    audit(contents / "Frameworks", ARM64, (11, 0, 0))
    audit(contents / "Resources/WineLegacy", X86_64, (11, 0, 0))
    audit(contents / "Resources/Wine26", ARM64, (26, 4, 0))
    audit(contents / "Resources/wine", ARM64, (27, 0, 0))
    audit(contents / "Resources/AdaptiveVulkanLayer", ARM64, (26, 4, 0))
