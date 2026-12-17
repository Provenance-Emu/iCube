"""Integrity regressions using real package files and captured Apple-tool output shapes."""
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest import mock

CHECK = Path(__file__).with_name('check_device_core.py')
UUID = '12345678-1234-1234-1234-123456789ABC'
OTHER_UUID = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
SYMBOLS = '''__ZN5State13LoadAsAndWaitERNS_6SystemENSt3__112basic_stringIcEE
__ZN6ciface3iOS13MFiController12GetInputGateEP12GCController
__ZN6ciface3iOS13MFiController19DisconnectInputGateEP12GCController
__ZN6ciface3iOS13MFiController18AreControlsNeutralEP12GCController
'''
# `nm -m -u` of the core: a strong import, and the weak one every @available check brings.
UNDEFINED = '''                 (undefined) external _pipe (from libSystem)
                 (undefined) weak external __availability_version_check (from libSystem)
                 (undefined) external __ZNSt3__119__shared_weak_count4lockEv (from libc++)
'''
METALFX = '/System/Library/Frameworks/MetalFX.framework/MetalFX'
# The weak import a weak-linked MetalFX brings (MTLSpatialUpscaler.mm, every use behind @available).
METALFX_UNDEFINED = ('                 (undefined) weak external '
                     '_OBJC_CLASS_$_MTLFXSpatialScalerDescriptor (from MetalFX)\n')


class DeviceCoreTests(unittest.TestCase):
    def setUp(self):
        self.assertTrue(CHECK.is_file(), 'Device-core integrity guard is not implemented')
        spec = importlib.util.spec_from_file_location('check_device_core', CHECK)
        self.guard = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.guard)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.folder = self.root / 'build/xcframework'
        self.xcf = self.folder / 'PVlibDolphin.xcframework'
        self.entries = []
        for platform in ('ios', 'tvos'):
            for simulator in (False, True):
                suffix = '-sim' if simulator else ''
                name = f'PVlibDolphin-{platform}{suffix}'
                identifier = f'{platform}-arm64' + ('-simulator' if simulator else '')
                entry = dict(LibraryIdentifier=identifier, LibraryPath=name + '.framework',
                             BinaryPath=f'{name}.framework/{name}', SupportedPlatform=platform,
                             SupportedArchitectures=['arm64'])
                if simulator:
                    entry['SupportedPlatformVariant'] = 'simulator'
                self.entries.append(entry)
                for binary in (self.folder / f'{name}.framework/{name}',
                               self.xcf / identifier / f'{name}.framework/{name}'):
                    binary.parent.mkdir(parents=True)
                    binary.write_bytes(b'fresh core')
        self.write_info()
        self.platforms = {}
        self.uuids = {}
        self.symbols = SYMBOLS
        self.undefined = UNDEFINED
        # How each platform's core loads MetalFX (None: not at all), as the build links it.
        self.metalfx = {'ios': 'LC_LOAD_DYLIB', 'tvos': 'LC_LOAD_WEAK_DYLIB', 'maccatalyst': None}
        for sdk in ('iphoneos', 'appletvos'):
            dsym = self.root / f'build-{sdk}-Release/Source/iOS/Library/libdolphin.dylib.dSYM'
            dsym.mkdir(parents=True)
        self.mock_tool = mock.patch.object(self.guard.subprocess, 'check_output', side_effect=self.tool)
        self.mock_tool.start()
        self.addCleanup(self.mock_tool.stop)

    def write_info(self):
        self.xcf.mkdir(parents=True, exist_ok=True)
        (self.xcf / 'Info.plist').write_bytes(plistlib.dumps({'AvailableLibraries': self.entries}))

    def tool(self, args, **kwargs):
        tool, path = args[1], Path(args[-1])
        if tool == 'otool':
            platform = next(name for name in ('maccatalyst', 'tvos', 'ios') if name in path.name)
            loads = ('Load command 9\n          cmd LC_LOAD_DYLIB\n      cmdsize 56\n'
                     '         name /usr/lib/libSystem.B.dylib (offset 24)\n')
            if self.metalfx[platform]:
                loads += (f'Load command 10\n          cmd {self.metalfx[platform]}\n      cmdsize 88\n'
                          f'         name {METALFX} (offset 24)\n   time stamp 2 Thu Jan  1 00:00:02 1970\n')
            return loads + 'Section\n  sectname __text\n   segname __TEXT\n      addr 0x1000\n      size 0x5\n    offset 0\n'
        if tool == 'nm':
            return self.undefined if '-u' in args else self.symbols
        if tool == 'vtool':
            default = 'TVOS' if 'tvos' in path.name else 'IOS'
            return f'{path}:\nLoad command 7\n      cmd LC_BUILD_VERSION\n platform {self.platforms.get(path, default)}\n    minos 17.0\n      sdk 26.2\n'
        if tool == 'dwarfdump':
            return f'UUID: {self.uuids.get(path, UUID)} (arm64) {path}\n'
        raise AssertionError(f'Unexpected external tool: {args}')

    def alias(self, platform='ios'):
        return self.folder / f'PVlibDolphin-{platform}.framework/PVlibDolphin-{platform}'

    def assert_rejected(self, message, platform='ios', **kwargs):
        with self.assertRaisesRegex(self.guard.IntegrityError, message):
            self.guard.validate(self.root, platform, **kwargs)

    def test_both_device_platforms_accept_matching_fresh_core(self):
        for platform in ('ios', 'tvos'):
            with self.subTest(platform=platform):
                result = self.guard.validate(self.root, platform)
                self.assertEqual(result['uuid'], UUID)
                self.assertEqual(result['platform'], platform)

    def test_weak_import_of_a_newer_system_function_is_rejected(self):
        # Sentry ICUBE-15P: curl found pipe2() in the 27 SDK and the core called it on iOS 17.
        self.undefined += '                 (undefined) weak external _pipe2 (from libSystem)\n'
        for platform in ('ios', 'tvos'):
            with self.subTest(platform=platform):
                self.assert_rejected('weak-imports _pipe2', platform=platform)

    def test_weak_metalfx_imports_are_guarded_by_design(self):
        # tvOS weak-links MetalFX (tvOS 27.2 against a tvOS 17 floor); the core checks @available first.
        self.undefined += METALFX_UNDEFINED
        for platform in ('ios', 'tvos'):
            with self.subTest(platform=platform):
                self.assertEqual(self.guard.validate(self.root, platform)['platform'], platform)
        # Only MetalFX's own imports are exempt.
        self.undefined += '                 (undefined) weak external _pipe2 (from libSystem)\n'
        self.assert_rejected(r'weak-imports _pipe2:', platform='tvos')

    def test_tvos_core_with_a_strong_metalfx_link_is_rejected(self):
        # dyld refuses to start the app on an Apple TV whose tvOS has no MetalFX.
        self.metalfx['tvos'] = 'LC_LOAD_DYLIB'
        self.assert_rejected('tvos device core loads MetalFX with LC_LOAD_DYLIB', platform='tvos')

    def test_device_core_without_metalfx_is_rejected(self):
        # The MetalFX Upscaling setting went missing on Apple TV while the tvOS core didn't link it.
        for platform in ('ios', 'tvos'):
            with self.subTest(platform=platform):
                saved = self.metalfx[platform]
                self.metalfx[platform] = None
                self.assert_rejected(f'{platform} device core does not link MetalFX', platform=platform)
                self.metalfx[platform] = saved

    def test_ios_core_may_link_metalfx_either_way(self):
        for command in ('LC_LOAD_DYLIB', 'LC_LOAD_WEAK_DYLIB'):
            with self.subTest(command=command):
                self.metalfx['ios'] = command
                self.assertEqual(self.guard.validate(self.root, 'ios')['platform'], 'ios')

    def test_archived_tvos_core_is_checked_for_a_weak_metalfx_link_too(self):
        archive = self.root / 'iCube-tv.xcarchive'
        embedded = archive / 'Products/Applications/iCube.app/Frameworks/PVlibDolphin-tvos.framework/PVlibDolphin-tvos'
        embedded.parent.mkdir(parents=True)
        embedded.write_bytes(b'fresh core, signed')
        self.assertEqual(self.guard.validate(self.root, 'tvos', archive=archive)['embedded_uuid'], UUID)
        # Same path name for the fresh alias and the embedded copy, so give the alias its own answer.
        real_tool = self.tool

        def strong_in_archive(args, **kwargs):
            if args[1] == 'otool' and Path(args[-1]) == embedded:
                self.metalfx['tvos'] = 'LC_LOAD_DYLIB'
                try:
                    return real_tool(args, **kwargs)
                finally:
                    self.metalfx['tvos'] = 'LC_LOAD_WEAK_DYLIB'
            return real_tool(args, **kwargs)

        with mock.patch.object(self.guard.subprocess, 'check_output', side_effect=strong_in_archive):
            self.assert_rejected('loads MetalFX with LC_LOAD_DYLIB.*xcarchive', platform='tvos', archive=archive)

    def add_mac_slice(self):
        name = 'PVlibDolphin-maccatalyst'
        binary = f'{name}.framework/Versions/A/{name}'
        self.entries.append(dict(LibraryIdentifier='ios-arm64-maccatalyst', LibraryPath=name + '.framework',
                                 BinaryPath=binary, SupportedPlatform='ios',
                                 SupportedPlatformVariant='maccatalyst', SupportedArchitectures=['arm64']))
        for path in (self.folder / binary, self.xcf / 'ios-arm64-maccatalyst' / binary):
            path.parent.mkdir(parents=True)
            path.write_bytes(b'fresh core')
            self.platforms[path] = 'MACCATALYST'
        self.write_info()
        (self.root / 'build-macosx-Release/Source/iOS/Library/libdolphin.dylib.dSYM').mkdir(parents=True)
        return self.folder / binary

    def test_optional_mac_slice_does_not_disturb_device_platforms(self):
        self.add_mac_slice()
        for platform in ('ios', 'tvos'):
            with self.subTest(platform=platform):
                self.assertEqual(self.guard.validate(self.root, platform)['platform'], platform)

    def test_mac_platform_validates_its_versioned_slice(self):
        alias = self.add_mac_slice()
        result = self.guard.validate(self.root, 'mac')
        self.assertEqual(result['alias'], str(alias))
        archive = self.root / 'iCube-mac.xcarchive'
        embedded = (archive / 'Products/Applications/iCube.app/Contents/Frameworks'
                    / 'PVlibDolphin-maccatalyst.framework/Versions/A/PVlibDolphin-maccatalyst')
        embedded.parent.mkdir(parents=True)
        embedded.write_bytes(b'fresh core, signed')
        self.platforms[embedded] = 'MACCATALYST'
        self.assertEqual(self.guard.validate(self.root, 'mac', archive=archive)['embedded'], str(embedded))
        self.platforms[alias] = 'IOS'
        self.assert_rejected('device platform', platform='mac')

    def test_mac_platform_without_its_slice_is_rejected(self):
        self.assert_rejected('No Mac Catalyst core slice', platform='mac')

    def test_stale_selected_packaged_binary_is_rejected(self):
        target = self.xcf / 'ios-arm64/PVlibDolphin-ios.framework/PVlibDolphin-ios'
        target.write_bytes(b'old core with old APIs')
        self.assert_rejected('alias.*packaged')

    def test_missing_scaffold_entry_is_rejected_before_generation(self):
        self.entries.pop()
        self.write_info()
        self.assert_rejected('four.*slices')

    def test_duplicate_device_metadata_cannot_replace_simulator(self):
        self.entries[-1] = self.entries[0].copy()
        self.write_info()
        self.assert_rejected('duplicate|four.*slices')

    def test_unexpected_architecture_or_path_is_rejected(self):
        self.entries[0]['LibraryPath'] = '../foreign.framework'
        self.write_info()
        self.assert_rejected('metadata')
        self.entries[0]['LibraryPath'] = 'PVlibDolphin-ios.framework'
        self.entries[0]['SupportedArchitectures'] = ['x86_64']
        self.write_info()
        self.assert_rejected('metadata')

    def test_missing_unselected_scaffold_binary_is_rejected(self):
        (self.xcf / 'tvos-arm64-simulator/PVlibDolphin-tvos-sim.framework/PVlibDolphin-tvos-sim').unlink()
        self.assert_rejected('missing.*scaffold')

    def test_simulator_or_other_device_macho_is_rejected(self):
        for wrong in ('IOSSIMULATOR', 'TVOS', '7'):
            self.platforms[self.alias()] = wrong
            self.assert_rejected('device platform')

    def test_missing_current_native_api_is_rejected_individually(self):
        for api in ('LoadAsAndWait', 'GetInputGate', 'DisconnectInputGate', 'AreControlsNeutral'):
            self.symbols = '\n'.join(row for row in SYMBOLS.splitlines() if api not in row)
            self.assert_rejected(api)

    def test_stale_or_missing_root_device_dsym_is_rejected(self):
        dsym = self.root / 'build-iphoneos-Release/Source/iOS/Library/libdolphin.dylib.dSYM'
        self.uuids[dsym] = OTHER_UUID
        self.assert_rejected('dSYM.*UUID')
        dsym.rmdir()
        self.assert_rejected('dSYM')

    def test_matching_embedded_uuid_allows_strip_or_sign_byte_changes(self):
        archive = self.root / 'iCube.xcarchive'
        embedded = archive / 'Products/Applications/iCube.app/Frameworks/PVlibDolphin-ios.framework/PVlibDolphin-ios'
        embedded.parent.mkdir(parents=True)
        embedded.write_bytes(b'fresh core after Xcode signing and stripping')
        result = self.guard.validate(self.root, 'ios', archive=archive)
        self.assertEqual(result['embedded_uuid'], UUID)
        embedded.write_bytes(b'other core with the same UUID')
        self.assert_rejected('executable code differs', archive=archive)
        self.uuids[embedded] = OTHER_UUID
        self.assert_rejected('embedded.*UUID', archive=archive)

    def test_missing_or_wrong_platform_embedded_core_is_rejected(self):
        archive = self.root / 'iCube.xcarchive'
        self.assert_rejected('embedded.*missing', archive=archive)
        embedded = archive / 'Products/Applications/iCube.app/Frameworks/PVlibDolphin-ios.framework/PVlibDolphin-ios'
        embedded.parent.mkdir(parents=True)
        embedded.write_bytes(b'embedded')
        self.platforms[embedded] = 'IOSSIMULATOR'
        self.assert_rejected('device platform', archive=archive)

    def test_empty_or_multiple_architecture_uuid_output_fails_closed(self):
        for output in ('', f'UUID: {UUID} (x86_64) binary\n',
                       f'UUID: {UUID} (arm64) binary\nUUID: {OTHER_UUID} (arm64) binary\n'):
            with mock.patch.object(self.guard.subprocess, 'check_output', return_value=output):
                self.assert_rejected('UUID|device platform')

    def test_native_tool_failure_fails_closed(self):
        with mock.patch.object(self.guard.subprocess, 'check_output', side_effect=subprocess.CalledProcessError(1, 'xcrun')):
            self.assert_rejected('tool')


class WorkflowDeviceReleaseTests(unittest.TestCase):
    def run_release_step(self, platform, fail_script=''):
        workflow = CHECK.parents[2] / '.github/workflows/testflight.yml'
        lines = workflow.read_text().splitlines()
        start = next(i for i, line in enumerate(lines) if 'name: Verify the tagged Dolphin device core' in line)
        run = next(i for i in range(start, len(lines)) if lines[i].strip() == 'run: |')
        body = []
        for line in lines[run + 1:]:
            if line.strip() and not line.startswith('          '):
                break
            body.append(line[10:])
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            calls = path / 'calls'
            stub = path / 'python3'
            stub.write_text('#!' + os.sys.executable + '\nimport json, os, sys\n'
                            'with open(os.environ["CALLS"], "a") as f: f.write(json.dumps(sys.argv[1:]) + "\\n")\n'
                            'sys.exit(7 if sys.argv[1] == os.environ.get("FAIL_SCRIPT") else 0)\n')
            stub.chmod(0o755)
            env = dict(os.environ, PATH=str(path) + ':/usr/bin:/bin', CALLS=str(calls),
                       FAIL_SCRIPT=fail_script, DOL_ARCHIVE_PLATFORM=platform,
                       DOL_RELEASE_SYMBOLS="/symbols", GITHUB_ENV=str(path / "env"))
            result = subprocess.run(['/bin/bash', '-c', '\n'.join(body)], cwd=path, env=env,
                                    capture_output=True, text=True)
            return result.returncode, [json.loads(row) for row in calls.read_text().splitlines()] if calls.exists() else []

    def test_each_archive_job_verifies_its_released_symbols(self):
        for platform, sdk in [('ios', 'iphoneos'), ('tvos', 'appletvos'), ('mac', 'macosx')]:
            status, calls = self.run_release_step(platform)
            self.assertEqual(status, 0)
            self.assertEqual(calls, [['Tools/release-audit/check_device_core.py', '--platform', platform,
                                      '--dsym', f'/symbols/{sdk}.dSYM']])

    def test_guard_failure_stops_step(self):
        status, _ = self.run_release_step('ios', 'Tools/release-audit/check_device_core.py')
        self.assertEqual(status, 7)


if __name__ == '__main__':
    unittest.main()
