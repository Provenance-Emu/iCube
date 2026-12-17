import os
import plistlib
import struct
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import check_embedded_frameworks as cef  # noqa: E402


def _pad(raw: bytes) -> bytes:
    raw += b"\0"
    return raw + b"\0" * (-len(raw) % 8)


ARM64 = (0x0100000C, 0)
ARM64E = (0x0100000C, 2)
X86_64 = (0x01000007, 3)
PLATFORM_MACOS, PLATFORM_IOS, PLATFORM_CATALYST, PLATFORM_IOS_SIMULATOR = 1, 2, 6, 7
PLATFORM_TVOS = 3


def macho(dylibs=(), weak=(), rpaths=(), arch=ARM64, platform=None, filetype=cef.MH_DYLIB,
          platforms=(), legacy=(), minos=0x110000) -> bytes:
    commands = []
    for value in ([platform] if platform is not None else []) + list(platforms):
        commands.append(struct.pack("<IIIIII", cef.LC_BUILD_VERSION, 24, value, minos, 0x110000, 0))
    for cmd in legacy:
        commands.append(struct.pack("<IIII", cmd, 16, 0x0C0000, 0x0C0000))
    for name, cmd in [(d, cef.LC_LOAD_DYLIB) for d in dylibs] + [(d, cef.LC_LOAD_WEAK_DYLIB) for d in weak]:
        body = _pad(name.encode())
        commands.append(struct.pack("<IIIIII", cmd, 24 + len(body), 24, 2, 0x10000, 0x10000) + body)
    for path in rpaths:
        body = _pad(path.encode())
        commands.append(struct.pack("<III", cef.LC_RPATH, 12 + len(body), 12) + body)
    blob = b"".join(commands)
    header = struct.pack("<IiIIIIII", cef.MH_MAGIC_64, arch[0], arch[1], filetype, len(commands), len(blob), 0, 0)
    return header + blob


def as_executable(binary: bytes) -> bytes:
    """The same Mach-O (thin or every fat slice) marked MH_EXECUTE, as an app's main binary is."""
    data = bytearray(binary)
    if struct.unpack_from(">I", data, 0)[0] == cef.FAT_MAGIC:
        offsets = [struct.unpack_from(">I", data, 8 + i * 20 + 8)[0]
                   for i in range(struct.unpack_from(">I", data, 4)[0])]
    else:
        offsets = [0]
    for offset in offsets:
        if offset + 16 <= len(data) and struct.unpack_from("<I", data, offset)[0] == cef.MH_MAGIC_64:
            struct.pack_into("<I", data, offset + 12, cef.MH_EXECUTE)
    return bytes(data)


def fat(*slices: bytes) -> bytes:
    offset = 0x4000
    header = struct.pack(">II", cef.FAT_MAGIC, len(slices))
    body = b""
    for data in slices:
        cputype, cpusubtype = struct.unpack_from("<iI", data, 4)
        header += struct.pack(">iIIII", cputype, cpusubtype, offset + len(body), len(data), 14)
        body += data + b"\0" * (-len(data) % 0x4000)
    return header + b"\0" * (offset - len(header)) + body


SWIFT = "@rpath/libswiftCore.dylib"
METALFX = "/System/Library/Frameworks/MetalFX.framework/MetalFX"
CORE = "@rpath/PVlibDolphin-tvos.framework/PVlibDolphin-tvos"
SYSTEM = "/System/Library/Frameworks/WidgetKit.framework/WidgetKit"
LAYOUT = "@rpath/PVWidgetsLayout.framework/PVWidgetsLayout"
UI = "@rpath/PVWidgetsUI.framework/PVWidgetsUI"
APPEX_RPATHS = ("@executable_path/Frameworks", "@executable_path/../../Frameworks")


class BundleBuilder:
    def __init__(self, root: Path, mac=False):
        self.mac = mac
        self.app = root / "Demo.app"

    def _bundle(self, bundle: Path, name: str, binary: bytes) -> None:
        contents = bundle / "Contents" if self.mac else bundle
        exe_dir = contents / "MacOS" if self.mac else contents
        exe_dir.mkdir(parents=True, exist_ok=True)
        with (contents / "Info.plist").open("wb") as handle:
            plistlib.dump({"CFBundleExecutable": name}, handle)
        (exe_dir / name).write_bytes(as_executable(binary))

    def frameworks_dir(self, base: Path) -> Path:
        return base / "Contents" / "Frameworks" if self.mac else base / "Frameworks"

    def plugins_dir(self) -> Path:
        return self.app / "Contents" / "PlugIns" if self.mac else self.app / "PlugIns"

    def main(self, binary: bytes):
        self._bundle(self.app, "Demo", binary)

    def appex(self, name: str, binary: bytes) -> Path:
        bundle = self.plugins_dir() / f"{name}.appex"
        self._bundle(bundle, name, binary)
        return bundle

    def framework(self, where: Path, name: str, binary: bytes = None):
        directory = where / f"{name}.framework"
        directory.mkdir(parents=True, exist_ok=True)
        (directory / name).write_bytes(binary if binary is not None else macho(dylibs=[SWIFT]))


class CheckEmbeddedFrameworksTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def widget_app(self, embed_layout: bool, mac=False) -> BundleBuilder:
        b = BundleBuilder(self.root, mac=mac)
        b.main(macho(dylibs=[SWIFT, UI], rpaths=["@executable_path/Frameworks"] if not mac
                     else ["@executable_path/../Frameworks"]))
        frameworks = b.frameworks_dir(b.app)
        # PVWidgetsUI links PVWidgetsLayout, as the real binary release does.
        b.framework(frameworks, "PVWidgetsUI", macho(dylibs=[SWIFT, LAYOUT], rpaths=["@loader_path/.."]))
        if embed_layout:
            b.framework(frameworks, "PVWidgetsLayout")
        rpaths = ("@executable_path/../../../../Frameworks",) if mac else APPEX_RPATHS
        b.appex("Widget", macho(dylibs=[SWIFT, SYSTEM, LAYOUT, UI], rpaths=rpaths))
        return b

    def test_passes_when_the_app_embeds_the_widget_frameworks(self):
        b = self.widget_app(embed_layout=True)
        self.assertEqual(cef.check_app(b.app), [])
        self.assertEqual(cef.main([str(b.app)]), 0)

    def test_fails_like_the_december_crash_when_a_framework_is_missing(self):
        b = self.widget_app(embed_layout=False)
        problems = cef.check_app(b.app)
        self.assertTrue(any("Widget.appex" in p and LAYOUT in p for p in problems), problems)
        self.assertTrue(any("PVWidgetsUI" in p and LAYOUT in p for p in problems), problems)
        self.assertEqual(cef.main([str(b.app)]), 1)

    def test_accepts_an_xcarchive(self):
        archive = self.root / "Demo.xcarchive"
        self.root = archive / "Products" / "Applications"
        b = self.widget_app(embed_layout=False)
        self.assertEqual(cef.main([str(archive)]), 1)
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout")
        self.assertEqual(cef.main([str(archive)]), 0)
        with self.assertRaises(SystemExit):
            cef.main([str(self.root.parent.parent.parent / "Empty.xcarchive")])

    def test_macos_layout(self):
        self.assertEqual(cef.check_app(self.widget_app(embed_layout=True, mac=True).app), [])
        self._tmp.cleanup()
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.assertNotEqual(cef.check_app(self.widget_app(embed_layout=False, mac=True).app), [])

    def test_framework_inside_the_appex_counts(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[SWIFT]))
        appex = b.appex("Widget", macho(dylibs=[LAYOUT], rpaths=APPEX_RPATHS))
        b.framework(appex / "Frameworks", "PVWidgetsLayout")
        self.assertEqual(cef.check_app(b.app), [])

    def test_rpath_of_the_app_does_not_help_the_extension(self):
        # The app finds the framework through its own rpath; the extension has no rpath to it.
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"]))
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout")
        b.appex("Widget", macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"]))
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("Widget.appex", problems[0])

    def test_weak_and_system_libraries_are_not_required(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[SWIFT, SYSTEM, "/usr/lib/libSystem.B.dylib"], weak=[LAYOUT]))
        self.assertEqual(cef.check_app(b.app), [])

    def tv_app(self, metalfx_weak: bool, platform=PLATFORM_TVOS, minos=0x110000) -> BundleBuilder:
        """An app whose embedded core links MetalFX, as iCube's tvOS app embeds PVlibDolphin."""
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[SWIFT, CORE], rpaths=["@executable_path/Frameworks"], platform=platform, minos=minos))
        core = macho(dylibs=[] if metalfx_weak else [METALFX], weak=[METALFX] if metalfx_weak else [],
                     platform=platform, minos=minos)
        b.framework(b.frameworks_dir(b.app), "PVlibDolphin-tvos", core)
        return b

    def test_tvos_core_must_weak_link_metalfx_below_tvos_27(self):
        # A strong MetalFX link makes dyld refuse to start iCube on an Apple TV before tvOS 27.
        problems = cef.check_app(self.tv_app(metalfx_weak=False).app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("PVlibDolphin-tvos", problems[0])
        self.assertIn("MetalFX", problems[0])
        self.assertIn("tvOS 17.0", problems[0])

    def test_tvos_core_weak_linking_metalfx_passes(self):
        self.assertEqual(cef.check_app(self.tv_app(metalfx_weak=True).app), [])

    def test_strong_metalfx_is_fine_where_the_floor_already_has_it(self):
        # iOS 17 floor, MetalFX since iOS 16; and a tvOS app whose floor is past MetalFX's.
        self.assertEqual(cef.check_app(self.tv_app(metalfx_weak=False, platform=PLATFORM_IOS).app), [])
        self._tmp.cleanup()
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.assertEqual(cef.check_app(self.tv_app(metalfx_weak=False, minos=0x1B0200).app), [])

    def test_universal_binaries_check_every_slice(self):
        b = BundleBuilder(self.root)
        b.main(fat(macho(dylibs=[SWIFT]),
                   macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"], arch=X86_64)))
        self.assertEqual(len(cef.check_app(b.app)), 1)
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout", macho(arch=X86_64))
        self.assertEqual(cef.check_app(b.app), [])

    def test_rpath_of_another_slice_does_not_help(self):
        # arm64 needs the framework but has no rpath; only the x86_64 slice has one.
        b = BundleBuilder(self.root)
        b.main(fat(macho(dylibs=[LAYOUT]),
                   macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"], arch=X86_64)))
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout", fat(macho(), macho(arch=X86_64)))
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("(arm64)", problems[0])

    def test_framework_without_a_matching_slice_does_not_count(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"]))
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout", macho(arch=X86_64))
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("no loadable slice", problems[0])

    def test_arm64e_falls_back_to_arm64_but_not_the_reverse(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"], arch=ARM64E))
        frameworks = b.frameworks_dir(b.app)
        b.framework(frameworks, "PVWidgetsLayout", macho(arch=ARM64))
        self.assertEqual(cef.check_app(b.app), [])
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"], arch=ARM64))
        b.framework(frameworks, "PVWidgetsLayout", macho(arch=ARM64E))
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)

    def test_broken_bundled_swift_copy_is_not_excused(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=["@rpath/libswiftCustom.dylib"], rpaths=["@executable_path/Frameworks"]))
        frameworks = b.frameworks_dir(b.app)
        frameworks.mkdir(parents=True)
        for broken in (b"not a Mach-O binary, just some bytes here", macho(arch=X86_64)):
            (frameworks / "libswiftCustom.dylib").write_bytes(broken)
            problems = cef.check_app(b.app)
            self.assertEqual(len(problems), 1, problems)
            self.assertIn("no loadable slice", problems[0])

    def test_object_file_or_executable_is_not_a_library(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"]))
        frameworks = b.frameworks_dir(b.app)
        for filetype in (1, cef.MH_EXECUTE):  # MH_OBJECT, MH_EXECUTE
            b.framework(frameworks, "PVWidgetsLayout", macho(filetype=filetype))
            self.assertEqual(len(cef.check_app(b.app)), 1)

    def test_library_as_process_executable_fails(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[SWIFT]))
        appex = b.appex("Widget", macho())
        (appex / "Widget").write_bytes(macho())  # MH_DYLIB, not an executable
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("not a Mach-O executable", problems[0])

    def test_duplicate_architecture_slices_fail(self):
        b = BundleBuilder(self.root)
        b.main(fat(macho(dylibs=[LAYOUT]), macho(dylibs=[SWIFT])))
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("not a Mach-O executable", problems[0])

    def test_universal_executable_with_an_unreadable_slice_fails(self):
        b = BundleBuilder(self.root)
        binary = bytearray(fat(macho(dylibs=[SWIFT]), macho(arch=X86_64)))
        struct.pack_into(">I", binary, 8 + 20 + 8, len(binary) + 0x4000)  # second slice past the end
        b.main(bytes(binary))
        self.assertEqual(len(cef.check_app(b.app)), 1)
        binary = bytearray(fat(macho(dylibs=[SWIFT]), b"\0" * 64))  # second slice isn't Mach-O
        b.main(bytes(binary))
        self.assertEqual(len(cef.check_app(b.app)), 1)

    def test_fat_directory_must_match_the_slice(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"]))
        library = bytearray(fat(macho(), macho(arch=X86_64)))
        struct.pack_into(">iI", library, 8, *X86_64)  # directory calls the arm64 slice x86_64
        struct.pack_into(">iI", library, 8 + 20, *ARM64)
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout", bytes(library))
        self.assertEqual(len(cef.check_app(b.app)), 1)

    def test_undersized_platform_commands_fail(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"], platform=PLATFORM_IOS))
        frameworks = b.frameworks_dir(b.app)
        for cmd, body in ((cef.LC_BUILD_VERSION, struct.pack("<II", PLATFORM_IOS, 0)),  # 16 of 24 bytes
                          (0x25, struct.pack("<I", 0))):  # 12-byte LC_VERSION_MIN_IPHONEOS
            command = struct.pack("<II", cmd, 8 + len(body)) + body
            header = struct.pack("<IiIIIIII", cef.MH_MAGIC_64, *ARM64, cef.MH_DYLIB, 1, len(command), 0, 0)
            b.framework(frameworks, "PVWidgetsLayout", header + command)
            self.assertEqual(len(cef.check_app(b.app)), 1)

    def test_truncated_or_overrunning_load_commands_fail(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"]))
        frameworks = b.frameworks_dir(b.app)
        good = macho(dylibs=[SWIFT])
        b.framework(frameworks, "PVWidgetsLayout", good[:-4])  # last command cut short
        self.assertEqual(len(cef.check_app(b.app)), 1)
        overrun = bytearray(good)
        struct.pack_into("<I", overrun, 32 + 4, len(good))  # first command claims the whole file
        b.framework(frameworks, "PVWidgetsLayout", bytes(overrun))
        self.assertEqual(len(cef.check_app(b.app)), 1)
        crossing = bytearray(fat(good, macho(arch=X86_64)))
        struct.pack_into(">I", crossing, 8 + 12, len(good) - 4)  # fat size ends inside the slice
        b.framework(frameworks, "PVWidgetsLayout", bytes(crossing))
        self.assertEqual(len(cef.check_app(b.app)), 1)

    def test_legacy_platform_commands_are_checked(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"], platform=PLATFORM_IOS))
        frameworks = b.frameworks_dir(b.app)
        b.framework(frameworks, "PVWidgetsLayout", macho(legacy=[0x2F]))  # LC_VERSION_MIN_TVOS
        self.assertEqual(len(cef.check_app(b.app)), 1)
        b.framework(frameworks, "PVWidgetsLayout", macho(legacy=[0x25]))  # LC_VERSION_MIN_IPHONEOS
        self.assertEqual(cef.check_app(b.app), [])

    def test_catalyst_needs_a_zippered_or_catalyst_library(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"], platform=PLATFORM_CATALYST))
        frameworks = b.frameworks_dir(b.app)
        b.framework(frameworks, "PVWidgetsLayout", macho(platform=PLATFORM_MACOS))
        self.assertEqual(len(cef.check_app(b.app)), 1)
        for order in ((PLATFORM_MACOS, PLATFORM_CATALYST), (PLATFORM_CATALYST, PLATFORM_MACOS)):
            b.framework(frameworks, "PVWidgetsLayout", macho(platforms=order))
            self.assertEqual(cef.check_app(b.app), [])

    def test_wrong_platform_exact_slice_is_not_skipped_for_the_fallback(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"], arch=ARM64E, platform=PLATFORM_IOS))
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout",
                    fat(macho(arch=ARM64E, platform=PLATFORM_IOS_SIMULATOR), macho(platform=PLATFORM_IOS)))
        self.assertEqual(len(cef.check_app(b.app)), 1)

    def test_framework_for_another_platform_does_not_count(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"], platform=PLATFORM_IOS))
        frameworks = b.frameworks_dir(b.app)
        b.framework(frameworks, "PVWidgetsLayout", macho(platform=PLATFORM_IOS_SIMULATOR))
        self.assertEqual(len(cef.check_app(b.app)), 1)
        b.framework(frameworks, "PVWidgetsLayout", macho(platform=PLATFORM_IOS))
        self.assertEqual(cef.check_app(b.app), [])

    def test_later_rpath_is_tried_after_an_unloadable_candidate(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Broken", "@executable_path/Frameworks"]))
        b.framework(b.app / "Broken", "PVWidgetsLayout", b"not a Mach-O binary, just some bytes here")
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout")
        self.assertEqual(cef.check_app(b.app), [])

    def test_non_macho_framework_fails(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[LAYOUT], rpaths=["@executable_path/Frameworks"]))
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout", b"not a Mach-O binary, just some bytes here")
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("no loadable slice", problems[0])

    def test_missing_or_unreadable_extension_executable_fails(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=[SWIFT]))
        appex = b.appex("Widget", b"garbage that is long enough to look like a header")
        self.assertEqual(len(cef.check_app(b.app)), 1)
        (appex / "Widget").unlink()
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("is missing", problems[0])

    def test_bare_loader_and_executable_path_rpaths(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=["@rpath/Libs/libHelper.dylib", "@rpath/Inner.framework/Inner"],
                     rpaths=["@executable_path"]))
        libs = b.app / "Libs"
        libs.mkdir()
        # Only the helper's own bare @loader_path reaches its sibling; the app's rpath can't.
        (libs / "libHelper.dylib").write_bytes(macho(dylibs=["@rpath/libSibling.dylib"], rpaths=["@loader_path"]))
        (libs / "libSibling.dylib").write_bytes(macho())
        b.framework(b.app, "Inner")
        self.assertEqual(cef.check_app(b.app), [])
        (libs / "libHelper.dylib").write_bytes(macho(dylibs=["@rpath/libSibling.dylib"]))
        self.assertEqual(len(cef.check_app(b.app)), 1)

    def test_swift_named_library_in_a_subdirectory_is_required(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=["@rpath/Vendor/libswiftVendor.dylib"], rpaths=["@executable_path/Frameworks"]))
        self.assertEqual(len(cef.check_app(b.app)), 1)

    def test_embedded_swift_dylib_is_traversed(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=["@rpath/libswiftCustom.dylib"], rpaths=["@executable_path/Frameworks"]))
        frameworks = b.frameworks_dir(b.app)
        frameworks.mkdir(parents=True)
        (frameworks / "libswiftCustom.dylib").write_bytes(macho(dylibs=[LAYOUT]))
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        # The Swift dylib itself is the loader that can't find LAYOUT.
        self.assertTrue(problems[0].startswith("Demo.app/Frameworks/libswiftCustom.dylib "), problems)
        self.assertIn(f"links {LAYOUT}", problems[0])

    def test_optional_framework_for_another_architecture_is_skipped(self):
        b = BundleBuilder(self.root)
        b.main(macho(weak=[LAYOUT], rpaths=["@executable_path/Frameworks"]))
        b.framework(b.frameworks_dir(b.app), "PVWidgetsLayout", macho(arch=X86_64))
        self.assertEqual(cef.check_app(b.app), [])

    def test_shared_library_reuses_the_first_load(self):
        # A finds C through its own rpath; B links C too but has no rpath to it. dyld already
        # loaded C for A, so B's reference binds to it.
        c = "@rpath/C.framework/C"
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=["@rpath/A.framework/A", "@rpath/B.framework/B"],
                     rpaths=["@executable_path/Frameworks"]))
        frameworks = b.frameworks_dir(b.app)
        b.framework(frameworks, "A", macho(dylibs=[c], rpaths=["@loader_path/../../Private"]))
        b.framework(frameworks, "B", macho(dylibs=[c]))
        b.framework(b.app / "Private", "C", macho())
        self.assertEqual(cef.check_app(b.app), [])

    def test_loader_path_names_resolve_per_loader(self):
        # A and B each load their own Helper.dylib by the same @loader_path name; B's is missing.
        helper = "@loader_path/Helper.dylib"
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=["@rpath/A.framework/A", "@rpath/B.framework/B"],
                     rpaths=["@executable_path/Frameworks"]))
        frameworks = b.frameworks_dir(b.app)
        b.framework(frameworks, "A", macho(dylibs=[helper]))
        b.framework(frameworks, "B", macho(dylibs=[helper]))
        (frameworks / "A.framework" / "Helper.dylib").write_bytes(macho())
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("B.framework/B (arm64) links @loader_path/Helper.dylib", problems[0])

    def test_outside_dependency_is_reported_without_reading_it(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=["@rpath/Outside.framework/Outside"], rpaths=["@executable_path/../Shared"]))
        b.framework(self.root / "Shared", "Outside", struct.pack("<I", cef.MH_MAGIC_64) + b"\xff" * 60)
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("from outside the app", problems[0])

    def test_loader_and_executable_path_references(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=["@executable_path/Frameworks/Helper.framework/Helper",
                             "@loader_path/Frameworks/Missing.framework/Missing"]))
        b.framework(b.frameworks_dir(b.app), "Helper")
        problems = cef.check_app(b.app)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("Missing", problems[0])

    def test_dependency_cycles_terminate(self):
        b = BundleBuilder(self.root)
        b.main(macho(dylibs=["@rpath/A.framework/A"], rpaths=["@executable_path/Frameworks"]))
        frameworks = b.frameworks_dir(b.app)
        b.framework(frameworks, "A", macho(dylibs=["@rpath/B.framework/B"]))
        b.framework(frameworks, "B", macho(dylibs=["@rpath/A.framework/A"]))
        self.assertEqual(cef.check_app(b.app), [])


if __name__ == "__main__":
    unittest.main()
