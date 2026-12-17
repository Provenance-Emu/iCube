#!/usr/bin/env python3
"""Check a built or released device core against its symbols and optional archived copy."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys


class IntegrityError(RuntimeError):
    pass


def tool(*arguments):
    try:
        return subprocess.check_output(['xcrun', *map(str, arguments)], text=True,
                                       stderr=subprocess.STDOUT)
    except (OSError, subprocess.CalledProcessError) as error:
        raise IntegrityError(f'Native tool failed: {arguments[0]}: {error}') from error


def binary_uuid(path):
    rows = re.findall(r'^UUID: ([0-9A-Fa-f-]{36}) \(([^)]+)\)',
                      tool('dwarfdump', '--uuid', path), re.MULTILINE)
    if len(rows) != 1 or rows[0][1] != 'arm64':
        raise IntegrityError(f'Expected exactly one arm64 UUID: {path}')
    return rows[0][0].upper()


def device_platform(path, expected):
    actual = re.findall(r'^\s*platform\s+(\S+)\s*$', tool('vtool', '-show-build', path), re.MULTILINE)
    if actual != [expected]:
        raise IntegrityError(f'Wrong Mach-O device platform for {path}: {actual}; expected {expected}')


def executable_hash(path):
    # Xcode can strip symbols and re-sign the archive. The instructions in
    # __TEXT,__text must still match the selected release slice byte for byte.
    sections = re.findall(r'^Section\s+sectname __text\s+segname __TEXT\s+'
                          r'addr 0x[\da-fA-F]+\s+size (0x[\da-fA-F]+)\s+offset (\d+)$',
                          tool('otool', '-l', path), re.MULTILINE)
    if len(sections) != 1:
        raise IntegrityError(f'Expected one executable text section in {path}')
    size, offset = int(sections[0][0], 16), int(sections[0][1])
    if not size or offset + size > path.stat().st_size:
        raise IntegrityError(f'Invalid executable text section bounds in {path}')
    with path.open('rb') as stream:
        stream.seek(offset)
        return hashlib.sha256(stream.read(size)).hexdigest()


def file_hash(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


REQUIRED_SLICES = {(platform, variant) for platform in ('ios', 'tvos') for variant in ('', 'simulator')}
# Only a checkout that built the Mac Catalyst core has this slice, so it may be absent.
MAC_SLICE = ('ios', 'maccatalyst')
# Archive platform -> (slice key, vtool platform, CMake build folder SDK, app-relative Frameworks folder).
ARCHIVE_PLATFORMS = {
    'ios': (('ios', ''), 'IOS', 'iphoneos', 'iCube.app/Frameworks'),
    'tvos': (('tvos', ''), 'TVOS', 'appletvos', 'iCube.app/Frameworks'),
    'mac': (MAC_SLICE, 'MACCATALYST', 'macosx', 'iCube.app/Contents/Frameworks'),
}


# The runtime half of @available / __builtin_available. Every other weak import is a function the
# SDK has and the deployment target lacks: dyld leaves it null on an older OS and the call jumps to
# address 0. Sentry ICUBE-15P was curl's configure finding pipe2() in the 27 SDK, on iOS 17.
ALLOWED_WEAK_IMPORTS = {'__availability_version_check'}
# Frameworks the core weak-links on purpose, with every use behind @available, so each of their
# imports is weak. MetalFX: tvOS 27.2, far above the tvOS 17 floor
# (Source/Core/VideoBackends/Metal/CMakeLists.txt, MTLSpatialUpscaler.mm).
WEAK_LINKED_FRAMEWORKS = {'MetalFX'}


def unguarded_weak_imports(path):
    weak = re.findall(r'\(undefined\) weak external (\S+) \(from (\S+)\)', tool('nm', '-m', '-u', path))
    return sorted({name for name, source in weak
                   if name not in ALLOWED_WEAK_IMPORTS and source not in WEAK_LINKED_FRAMEWORKS})


METALFX_FRAMEWORK = '/System/Library/Frameworks/MetalFX.framework/MetalFX'
# Archive platform -> the load commands the core may use for MetalFX. The device cores of both
# platforms must link it: without it the MetalFX Upscaling setting disappears (it went missing on
# Apple TV more than once). iOS's floor (17) is above MetalFX's (16), so a plain link is fine there.
# tvOS's floor (17) is far below MetalFX's (27.2): a strong link makes dyld refuse to start the app
# on an older Apple TV, so it must be weak. The Mac Catalyst core doesn't build MetalFX in.
METALFX_LOADS = {'ios': {'LC_LOAD_DYLIB', 'LC_LOAD_WEAK_DYLIB'}, 'tvos': {'LC_LOAD_WEAK_DYLIB'}}
DYLIB_LOAD = re.compile(r'^\s*cmd (LC_(?:LOAD|LOAD_WEAK|LAZY_LOAD|LOAD_UPWARD|REEXPORT)_DYLIB)\s*$\n'
                        r'^\s*cmdsize \d+\s*$\n^\s*name (.+?) \(offset \d+\)\s*$', re.MULTILINE)


def dylib_loads(path):
    """(load command, install name) of every library the binary links, in load-command order."""
    return DYLIB_LOAD.findall(tool('otool', '-l', path))


def check_metalfx_link(path, platform):
    allowed = METALFX_LOADS.get(platform)
    if allowed is None:
        return
    commands = [command for command, name in dylib_loads(path) if name == METALFX_FRAMEWORK]
    if not commands:
        raise IntegrityError(f'{platform} device core does not link MetalFX, so the MetalFX Upscaling setting '
                             f'is gone: build it with an SDK that ships MetalFX.framework ({path})')
    wrong = sorted(set(commands) - allowed)
    if wrong:
        raise IntegrityError(f'{platform} device core loads MetalFX with {wrong[0]}; it must be '
                             f'{" or ".join(sorted(allowed))}. A strong MetalFX link stops dyld from starting '
                             f'the app on an OS without it (see Source/Core/VideoBackends/Metal/CMakeLists.txt): {path}')


def slice_layout(key):
    """Name, xcframework identifier and binary path (inside the framework) of one slice."""
    platform, variant = key
    if key == MAC_SLICE:
        # A macOS framework keeps its binary under Versions/A.
        name = 'PVlibDolphin-maccatalyst'
        return name, 'ios-arm64-maccatalyst', f'{name}.framework/Versions/A/{name}'
    name = f'PVlibDolphin-{platform}' + ('-sim' if variant else '')
    return name, f'{platform}-arm64' + ('-simulator' if variant else ''), f'{name}.framework/{name}'


def scaffold(folder):
    xcf = folder / 'PVlibDolphin.xcframework'
    try:
        entries = plistlib.loads((xcf / 'Info.plist').read_bytes())['AvailableLibraries']
        found = {}
        for entry in entries:
            key = (entry['SupportedPlatform'], entry.get('SupportedPlatformVariant', ''))
            if (key not in REQUIRED_SLICES and key != MAC_SLICE) or key in found:
                raise IntegrityError('XCFramework must have exactly four distinct device/simulator slices '
                                     '(plus an optional Mac Catalyst one); duplicate/unknown entry')
            name, identifier, binary = slice_layout(key)
            if (entry['LibraryIdentifier'] != identifier or entry['LibraryPath'] != name + '.framework'
                    or entry['SupportedArchitectures'] != ['arm64']
                    or entry.get('BinaryPath', binary) != binary):
                raise IntegrityError(f'Unexpected XCFramework slice metadata: {entry}')
            alias = folder / binary
            packaged = xcf / identifier / binary
            if not alias.is_file() or not packaged.is_file():
                raise IntegrityError(f'missing generation scaffold binary for {identifier}')
            found[key] = (alias, packaged)
        if not REQUIRED_SLICES <= set(found):
            raise IntegrityError('XCFramework must retain all four generation scaffold slices')
        return found
    except (OSError, KeyError, TypeError, plistlib.InvalidFileException) as error:
        raise IntegrityError(f'Invalid/missing XCFramework scaffold metadata: {error}') from error


def validate(root, platform, archive=None, dsym=None):
    if platform not in ARCHIVE_PLATFORMS:
        raise IntegrityError(f'Unsupported archive platform: {platform}')
    key, macho_platform, sdk, frameworks = ARCHIVE_PLATFORMS[platform]
    root = Path(root)
    slices = scaffold(root / 'build/xcframework')
    if key not in slices:
        raise IntegrityError('No Mac Catalyst core slice: build it with BuildiOSXCFramework.py -p MAC_CATALYST')
    alias, packaged = slices[key]
    digest = file_hash(alias)
    if digest != file_hash(packaged):
        raise IntegrityError(f'Fresh alias and selected packaged binary differ: {alias}, {packaged}')
    device_platform(alias, macho_platform)
    uuid = binary_uuid(alias)
    symbols = tool('nm', '-gjU', alias).splitlines()
    for owner, api in (('State', 'LoadAsAndWait'), ('MFiController', 'GetInputGate'),
                       ('MFiController', 'DisconnectInputGate'), ('MFiController', 'AreControlsNeutral')):
        # nm -gU excludes undefined references: the API must be exported by this binary.
        if not any(re.match(r'^_+ZN', symbol) and owner in symbol and api in symbol for symbol in symbols):
            raise IntegrityError(f'Selected device core does not export current API {owner}::{api}')
    weak = unguarded_weak_imports(alias)
    if weak:
        raise IntegrityError(f'Selected device core weak-imports {", ".join(weak)}: newer than the '
                             'deployment target, so null on an older OS. Turn the detection off in '
                             'the dependency\'s build (see Externals/curl/CMakeLists.txt)')
    check_metalfx_link(alias, platform)
    candidates = [dsym] if dsym else sorted((root / f'build-{sdk}-Release/Source/iOS/Library').glob('*.dSYM'))
    matches = [path for path in candidates if binary_uuid(path) == uuid]
    if not matches:
        raise IntegrityError(f'No {sdk} device dSYM matches core UUID {uuid}')
    result = dict(platform=platform, uuid=uuid, alias=str(alias), packaged=str(packaged),
                  sha256=digest, dsym=str(matches[0]))
    if archive is not None:
        embedded = Path(archive) / 'Products/Applications' / frameworks / slice_layout(key)[2]
        if not embedded.is_file():
            raise IntegrityError(f'Archived embedded core missing: {embedded}')
        device_platform(embedded, macho_platform)
        check_metalfx_link(embedded, platform)
        embedded_uuid = binary_uuid(embedded)
        if embedded_uuid != uuid:
            raise IntegrityError(f'Archived embedded core UUID {embedded_uuid} differs from fresh core/dSYM UUID {uuid}')
        text_digest = executable_hash(embedded)
        if text_digest != executable_hash(alias):
            raise IntegrityError('Archived executable code differs from the selected release core')
        result.update(embedded=str(embedded), embedded_uuid=embedded_uuid, text_sha256=text_digest)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--platform', required=True, choices=tuple(ARCHIVE_PLATFORMS))
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument('--archive', type=Path)
    parser.add_argument('--dsym', type=Path, help='verify this released dSYM instead of searching a build tree')
    args = parser.parse_args()
    try:
        print(json.dumps(validate(args.root, args.platform, args.archive, args.dsym), indent=2))
        return 0
    except (IntegrityError, OSError) as error:
        print(f'device-core: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
