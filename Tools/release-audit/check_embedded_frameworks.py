#!/usr/bin/env python3
"""Fail when an archived app or one of its extensions links a library the bundle doesn't ship.

The widget and Live Activity crash of December 2026 (Sentry ICUBE-X0, PROVENANCE-2A3) was an
extension that linked @rpath/PVWidgetsLayout.framework while no copy of it was in the app.
dyld refuses to start such a process, so it never reaches Sentry's own crash handler and
shows up days later as a MetricKit report. This check reads the Mach-O load commands of every
executable in the bundle and resolves each @rpath, @executable_path and @loader_path library
the way dyld does, separately for the app and for each extension process.

It also fails a strong link to an OS framework younger than the app's minimum OS
(LATE_OS_FRAMEWORKS): dyld refuses to start the process on an older OS just the same. The case
that matters is MetalFX in the tvOS core, which Apple TVs before tvOS 27 don't have.

    python3 check_embedded_frameworks.py path/to/App.app      (or path/to/App.xcarchive)

Pure Python, so it runs on any machine and needs neither otool nor Xcode.
"""
from __future__ import annotations

import argparse
import plistlib
import struct
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Tuple

LC_REQ_DYLD = 0x80000000
LC_LOAD_DYLIB = 0xC
LC_LOAD_WEAK_DYLIB = 0x18 | LC_REQ_DYLD
LC_REEXPORT_DYLIB = 0x1F | LC_REQ_DYLD
LC_LAZY_LOAD_DYLIB = 0x20
LC_LOAD_UPWARD_DYLIB = 0x23 | LC_REQ_DYLD
LC_RPATH = 0x1C | LC_REQ_DYLD
DYLIB_COMMANDS = {LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB,
                  LC_LAZY_LOAD_DYLIB, LC_LOAD_UPWARD_DYLIB}

MH_MAGIC, MH_MAGIC_64 = 0xFEEDFACE, 0xFEEDFACF
FAT_MAGIC, FAT_MAGIC_64 = 0xCAFEBABE, 0xCAFEBABF


LC_BUILD_VERSION = 0x32
# Pre-LC_BUILD_VERSION binaries name their platform with a version-min command instead.
LEGACY_PLATFORMS = {0x24: 1, 0x25: 2, 0x2F: 3, 0x30: 4}  # macOS, iOS, tvOS, watchOS
LEGACY_SIMULATORS = {2: 7, 3: 8, 4: 9}  # the same OS built for an Intel simulator
CPU_TYPE_X86 = 7
CPU_SUBTYPE_MASK = 0xFF000000  # capability bits (e.g. arm64e pointer auth ABI) in the subtype
MH_EXECUTE, MH_DYLIB = 2, 6

Arch = Tuple[int, int]  # (cputype, cpusubtype without capability bits)
SUBTYPE_FALLBACK: dict[Arch, Arch] = {(0x0100000C, 2): (0x0100000C, 0),   # arm64e -> arm64
                                      (0x01000007, 8): (0x01000007, 3)}   # x86_64h -> x86_64


@dataclass
class Image:
    """What one Mach-O slice asks dyld for."""
    filetype: int = 0
    dylibs: list[tuple[str, bool]] = field(default_factory=list)  # (install name, weak)
    rpaths: list[str] = field(default_factory=list)
    # Every platform the slice declares (a zippered library declares macOS and Catalyst).
    platforms: frozenset[int] = frozenset()
    # Its minimum OS per declared platform, as (major, minor).
    min_os: dict[int, tuple[int, int]] = field(default_factory=dict)


def _version(packed: int) -> tuple[int, int]:
    """A Mach-O xxxx.yy.zz version as (major, minor)."""
    return packed >> 16, (packed >> 8) & 0xFF


def _cstring(data: bytes, start: int, end: int) -> str:
    if not start < end:
        raise ValueError("string offset outside its load command")
    raw = data[start:end]
    return raw.split(b"\0", 1)[0].decode("utf-8", "replace")


def _parse_thin(data: bytes, offset: int, size: int) -> tuple[Arch, Image] | None:
    """One slice occupying data[offset:offset + size]; ValueError if it is malformed."""
    end = offset + size
    if size < 28 or end > len(data):
        raise ValueError("slice outside the file")
    magic_le = struct.unpack_from("<I", data, offset)[0]
    if magic_le not in (MH_MAGIC, MH_MAGIC_64):
        return None  # big-endian slices are PowerPC-era; nothing here ships them
    is64 = magic_le == MH_MAGIC_64
    cputype, cpusubtype, filetype, ncmds, sizeofcmds = struct.unpack_from("<iIIII", data, offset + 4)
    cursor = offset + (32 if is64 else 28)
    if cursor + sizeofcmds > end:
        raise ValueError("load commands run past the slice")
    commands_end = cursor + sizeofcmds
    image = Image(filetype=filetype)
    platforms: set[int] = set()
    legacy: set[int] = set()
    for _ in range(ncmds):
        if cursor + 8 > commands_end:
            raise ValueError("truncated load command")
        cmd, cmdsize = struct.unpack_from("<II", data, cursor)
        if cmdsize < 8 or cursor + cmdsize > commands_end:
            raise ValueError("corrupt load command")
        command_end = cursor + cmdsize
        if cmd in DYLIB_COMMANDS or cmd == LC_RPATH:
            if cmdsize < 12:
                raise ValueError("corrupt load command")
            text = _cstring(data, cursor + struct.unpack_from("<I", data, cursor + 8)[0], command_end)
            if cmd == LC_RPATH:
                image.rpaths.append(text)
            else:
                image.dylibs.append((text, cmd == LC_LOAD_WEAK_DYLIB))
        elif cmd == LC_BUILD_VERSION:
            if cmdsize < 24:
                raise ValueError("corrupt LC_BUILD_VERSION")
            platform, minos, _, ntools = struct.unpack_from("<IIII", data, cursor + 8)
            if 24 + 8 * ntools > cmdsize:
                raise ValueError("LC_BUILD_VERSION tools run past the command")
            platforms.add(platform)
            image.min_os[platform] = _version(minos)
        elif cmd in LEGACY_PLATFORMS:
            if cmdsize != 16:
                raise ValueError("corrupt version-min command")
            platform = LEGACY_PLATFORMS[cmd]
            if cputype & 0xFFFFFF == CPU_TYPE_X86:
                platform = LEGACY_SIMULATORS.get(platform, platform)
            legacy.add(platform)
            image.min_os.setdefault(platform, _version(struct.unpack_from("<I", data, cursor + 8)[0]))
        cursor = command_end
    image.platforms = frozenset(platforms or legacy)
    return (cputype, cpusubtype & ~CPU_SUBTYPE_MASK & 0xFFFFFFFF), image


def parse_macho(path: Path) -> dict[Arch, Image] | None:
    """Every slice of a (possibly universal) Mach-O, by architecture. None if it isn't a valid one."""
    try:
        data = path.read_bytes()
        if len(data) < 32:
            return None
        magic_be = struct.unpack_from(">I", data, 0)[0]
        if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
            nfat = struct.unpack_from(">I", data, 4)[0]
            slices: dict[Arch, Image] = {}
            entry = 20 if magic_be == FAT_MAGIC else 32
            for index in range(nfat):
                base = 8 + index * entry
                fat_cputype, fat_subtype = struct.unpack_from(">iI", data, base)
                if magic_be == FAT_MAGIC:
                    slice_offset, slice_size = struct.unpack_from(">II", data, base + 8)
                else:
                    slice_offset, slice_size = struct.unpack_from(">QQ", data, base + 8)
                parsed = _parse_thin(data, slice_offset, slice_size)
                fat_arch = (fat_cputype, fat_subtype & ~CPU_SUBTYPE_MASK & 0xFFFFFFFF)
                if parsed is None or parsed[0] != fat_arch or parsed[0] in slices:
                    return None  # unreadable, mislabelled or duplicate slice: don't audit only the rest
                slices[parsed[0]] = parsed[1]
            return slices or None
        parsed = _parse_thin(data, 0, len(data))
        return {parsed[0]: parsed[1]} if parsed else None
    except (OSError, struct.error, ValueError):
        return None


def _platforms_compatible(process: frozenset[int], library: frozenset[int]) -> bool:
    # A slice that declares nothing can't be judged; otherwise it must declare the process's platform.
    return not process or not library or bool(process & library)


def select_slice(slices: dict[Arch, Image] | None, arch: Arch, platforms: frozenset[int],
                 filetype: int = MH_DYLIB) -> Image | None:
    """The slice of a library that a process of `arch` and `platforms` would load, if any."""
    if not slices:
        return None
    # dyld picks one slice, exact subtype first, and only then checks it: an arm64e process
    # falls back to a plain arm64 slice (x86_64h to x86_64) only when there is no exact one.
    image = slices.get(arch) or slices.get(SUBTYPE_FALLBACK.get(arch))
    if image and image.filetype == filetype and _platforms_compatible(platforms, image.platforms):
        return image
    return None


def bundle_executable(bundle: Path) -> Path:
    """The main executable of an .app or .appex, flat (iOS/tvOS) or Contents/ (macOS)."""
    for plist, exe_dir in ((bundle / "Info.plist", bundle),
                           (bundle / "Contents" / "Info.plist", bundle / "Contents" / "MacOS")):
        if plist.is_file():
            with plist.open("rb") as handle:
                return exe_dir / plistlib.load(handle)["CFBundleExecutable"]
    raise FileNotFoundError(f"no Info.plist in {bundle}")


PLATFORM_NAMES = {1: "macOS", 2: "iOS", 3: "tvOS", 6: "Mac Catalyst"}
# OS frameworks younger than some OS the app still supports: platform -> install name -> the first
# OS version with it. A strong link to one makes dyld refuse to start the process on an older OS,
# before any @available check runs, so it must be LC_LOAD_WEAK_DYLIB there. MetalFX on tvOS is the
# case that matters: the tvOS core weak-links it (Source/Core/VideoBackends/Metal/CMakeLists.txt)
# for Apple TVs on tvOS 26 and older. Its tvOS version follows the core's @available(tvOS 27.1).
LATE_OS_FRAMEWORKS: dict[int, dict[str, tuple[int, int]]] = {
    2: {"/System/Library/Frameworks/MetalFX.framework/MetalFX": (16, 0)},
    3: {"/System/Library/Frameworks/MetalFX.framework/MetalFX": (27, 1)},
}


def strong_late_os_framework(name: str, process: Image) -> str | None:
    """Why a strong link to the OS library `name` stops `process` launching on an OS it supports."""
    for platform in sorted(process.platforms):
        first = LATE_OS_FRAMEWORKS.get(platform, {}).get(name)
        floor = process.min_os.get(platform)
        if first and floor and floor < first:
            os_name = PLATFORM_NAMES.get(platform, f"platform {platform}")
            return (f"{os_name} {first[0]}.{first[1]} first ships it, but the app supports "
                    f"{os_name} {floor[0]}.{floor[1]}: weak-link it (-weak_framework)")
    return None


def is_os_library(install_name: str) -> bool:
    """Libraries the OS provides, which a bundle must not and need not carry."""
    return install_name.startswith(("/usr/lib/", "/System/"))


def is_os_swift_library(install_name: str) -> bool:
    """Swift's runtime and overlays, linked as @rpath/libswift*.dylib with no subdirectory.

    Every OS this app supports (iOS/tvOS 17, macOS 14) ships them in /usr/lib/swift, which the
    toolchain adds as an rpath. Only consulted when the bundle has no copy of its own, and a
    name under a subdirectory (a vendor's own libswiftFoo.dylib) never qualifies.
    """
    leaf = install_name[len("@rpath/"):] if install_name.startswith("@rpath/") else ""
    return "/" not in leaf and leaf.startswith("libswift") and leaf.endswith(".dylib")


class Resolver:
    def __init__(self, app: Path):
        self.app = app.resolve()
        self._slices: dict[Path, dict[Arch, Image] | None] = {}

    def slices(self, path: Path) -> dict[Arch, Image] | None:
        if path not in self._slices:
            self._slices[path] = parse_macho(path) if path.is_file() else None
        return self._slices[path]

    def _expand(self, path: str, executable: Path, loader: Path) -> Path | None:
        for token, directory in (("@executable_path", executable.parent), ("@loader_path", loader.parent)):
            if path == token:
                return directory
            if path.startswith(token + "/"):
                return directory / path[len(token) + 1:]
        return None  # an absolute rpath can only reach the OS, never the bundle

    def _loadable(self, path: Path, arch: Arch, platform: frozenset[int]) -> Image | None:
        return select_slice(self.slices(path), arch, platform) if path.is_file() else None

    def resolve(self, name: str, executable: Path, chain: list[tuple[Path, Image]],
                arch: Arch, platform: frozenset[int]) -> tuple[Path | None, list[Path]]:
        """Where dyld finds `name` for the image at chain[-1], plus files it rejected on the way."""
        rejected: list[Path] = []
        if name.startswith("@rpath/"):
            leaf = name[len("@rpath/"):]
            candidates = []
            # dyld tries the loader's rpaths, then each image that loaded it, up to the executable,
            # using only the load commands of the slice that is actually running.
            for owner, owner_image in reversed(chain):
                for rpath in owner_image.rpaths:
                    base = self._expand(rpath, executable, owner)
                    if base is not None:
                        candidates.append(base / leaf)
        else:
            target = self._expand(name, executable, chain[-1][0])
            candidates = [target] if target is not None else []
        for candidate in candidates:
            if not candidate.is_file():
                continue
            if self.app not in candidate.resolve().parents:
                return candidate.resolve(), rejected  # reported as outside the app; never opened
            if self._loadable(candidate, arch, platform) is not None:
                return candidate.resolve(), rejected
            rejected.append(candidate)  # dyld skips a file with no usable slice and keeps looking
        return None, rejected

    def check_process(self, executable: Path) -> list[str]:
        """Walk everything one process loads at launch, per architecture; describe what's missing."""
        executable = executable.resolve()
        slices = self.slices(executable)
        if not slices:
            state = "is not a Mach-O executable" if executable.is_file() else "is missing"
            return [f"{self._rel(executable)} {state}"]
        problems: list[str] = []
        if any(root.filetype != MH_EXECUTE for root in slices.values()):
            return [f"{self._rel(executable)} is not a Mach-O executable"]
        for arch, root in slices.items():
            problems += self._check_slice(executable, arch, root)
        return problems

    def _check_slice(self, executable: Path, arch: Arch, root: Image) -> list[str]:
        platform = root.platforms
        problems: list[str] = []
        seen: set[Path] = set()
        # dyld loads each @rpath install name once; a later reference reuses the image already
        # loaded, whichever chain found it first. Walk depth-first in load-command order, as dyld
        # does. @loader_path and @executable_path names resolve per loader, so they aren't shared.
        loaded: dict[str, Path] = {}
        stack = [[(executable, root)]]
        while stack:
            chain = stack.pop()
            current, image = chain[-1]
            if current in seen:
                continue
            seen.add(current)
            children: list[list[tuple[Path, Image]]] = []
            for name, weak in image.dylibs:
                if is_os_library(name):
                    late = None if weak else strong_late_os_framework(name, root)
                    if late:
                        problems.append(f"{self._rel(current)} ({arch_name(arch)}) links {name} strongly; {late}")
                    continue
                shared = name.startswith("@rpath/")
                if shared and name in loaded:
                    found, rejected = loaded[name], []
                else:
                    found, rejected = self.resolve(name, executable, chain, arch, platform)
                if found is None:
                    if weak or not name.startswith("@"):
                        continue  # absolute non-OS paths are not ours to judge
                    if not rejected and is_os_swift_library(name):
                        continue  # the OS's Swift runtime, and the bundle has no copy of its own
                    where = f"{self._rel(current)} ({arch_name(arch)})"
                    if rejected:
                        files = ", ".join(self._rel(path) for path in rejected)
                        problems.append(f"{where} links {name}, but {files} has no loadable slice for it")
                    else:
                        problems.append(f"{where} links {name}, which isn't in the bundle")
                    continue
                if self.app not in found.parents:
                    problems.append(f"{self._rel(current)} loads {name} from outside the app: {found}")
                    continue
                if shared:
                    loaded.setdefault(name, found)
                children.append(chain + [(found, self._loadable(found, arch, platform))])
            stack.extend(reversed(children))
        return problems

    def _rel(self, path: Path) -> str:
        try:
            return str(path.relative_to(self.app.parent))
        except ValueError:
            return str(path)


CPU_NAMES = {(0x0100000C, 0): "arm64", (0x0100000C, 2): "arm64e", (0x01000007, 3): "x86_64",
             (0x01000007, 8): "x86_64h", (12, 9): "armv7"}


def arch_name(arch: Arch) -> str:
    return CPU_NAMES.get(arch, f"cpu {arch[0]:#x}/{arch[1]}")


def extension_bundles(app: Path) -> list[Path]:
    roots = [app / "PlugIns", app / "Extensions",
             app / "Contents" / "PlugIns", app / "Contents" / "Extensions"]
    return sorted(appex for root in roots if root.is_dir() for appex in root.glob("*.appex"))


def check_app(app: Path) -> list[str]:
    resolver = Resolver(app)
    problems = resolver.check_process(bundle_executable(app))
    for appex in extension_bundles(app):
        problems += resolver.check_process(bundle_executable(appex))
    # The same framework can be missing for several processes; report it once per loader.
    return list(dict.fromkeys(problems))


def applications(path: Path) -> list[Path]:
    """An .app as given, or every app inside an .xcarchive."""
    if path.suffix == ".xcarchive":
        apps = sorted((path / "Products" / "Applications").glob("*.app"))
        if not apps:
            raise SystemExit(f"FAIL: no app in {path}/Products/Applications")
        return apps
    return [path]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("paths", nargs="+", type=Path, help="Archived .app bundles or .xcarchive folders")
    args = parser.parse_args(argv)
    failed = False
    for app in (app for path in args.paths for app in applications(path)):
        problems = check_app(app)
        if problems:
            failed = True
            print(f"FAIL: {app.name} would not launch every process it contains:", file=sys.stderr)
            for problem in problems:
                print(f"  {problem}", file=sys.stderr)
        else:
            count = 1 + len(extension_bundles(app))
            print(f"PASS: {app.name}: every library its {count} process(es) link is in the bundle")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
