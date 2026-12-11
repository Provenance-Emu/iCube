#!/usr/bin/env python3
"""Put the pinned, published Dolphin core into build/xcframework.

The core is not tracked in git. Each core is published as a `dolphin-core-<sha>` GitHub release
holding PVlibDolphin.xcframework.zip, and Tools/core/core-pin.json names the release this
checkout builds against together with the zip's sha256. This script downloads that zip (once:
it is cached under ~/Library/Caches/iCube/core/<tag>/), checks its sha256, and unpacks into
build/xcframework/:

  PVlibDolphin.xcframework            what Tuist links (Project.swift)
  PVlibDolphin-<slice>.framework      one loose copy per slice, which the app's Build Dolphin
                                      Core phase and Scripts/release.sh read

and writes build/xcframework/.core-pin.json, a stamp recording what it unpacked.

A core built locally (BuildiOSXCFramework.py, `make xcframework`, PGO, Provenance's
build_slice.py symlinks) is kept, with a warning, unless --force or --strict is given.
Python standard library only; needs macOS `ditto`.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
PIN = ROOT / 'Tools/core/core-pin.json'
DEST = ROOT / 'build/xcframework'
STAMP_NAME = '.core-pin.json'
XCFRAMEWORK = 'PVlibDolphin.xcframework'
LOOSE_GLOB = 'PVlibDolphin-*.framework'

# What build/xcframework holds, relative to the pin.
MISSING = 'missing'        # no core at all
CURRENT = 'current'        # the pinned core, unpacked by this script and unchanged since
STALE = 'stale'            # an older pin unpacked by this script and unchanged: safe to replace
LOCAL = 'local'            # anything else: a local build, a symlinked slice, an untracked leftover


class CoreError(RuntimeError):
    pass


def say(message):
    print(f'core: {message}', file=sys.stderr)


def load_pin(path=PIN):
    try:
        pin = json.loads(Path(path).read_text())
        for key in ('repo', 'tag'):
            if not isinstance(pin[key], str) or not pin[key]:
                raise KeyError(key)
        for asset in ('xcframework', 'dsyms'):
            if len(pin[asset]['sha256']) != 64 or not pin[asset]['asset']:
                raise KeyError(asset)
        return pin
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise CoreError(f'Invalid core pin {path}: {error}') from error


def file_hash(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def core_entries(dest):
    """The top-level core entries in dest: the packed xcframework and the loose slices."""
    dest = Path(dest)
    entries = [dest / XCFRAMEWORK] if os.path.lexists(dest / XCFRAMEWORK) else []
    return entries + sorted(dest.glob(LOOSE_GLOB))


def inventory(dest, hashes=False):
    """Regular files under the core entries -> [size, mtime_ns] (or sha256), symlinks -> target.

    A top-level entry that is itself a symlink (Provenance's build_slice.py links slices into its
    own cache) is recorded as a link, so it can never be mistaken for an unpacked pin.
    """
    dest = Path(dest)
    files = {}
    for entry in core_entries(dest):
        paths = [entry] if entry.is_symlink() or not entry.is_dir() else [entry, *entry.rglob('*')]
        for path in paths:
            relative = str(path.relative_to(dest))
            if path.is_symlink():
                files[relative] = 'link:' + os.readlink(path)
            elif path.is_file():
                stat = path.stat()
                files[relative] = file_hash(path) if hashes else [stat.st_size, stat.st_mtime_ns]
    return files


def read_stamp(dest):
    try:
        return json.loads((Path(dest) / STAMP_NAME).read_text())
    except (OSError, ValueError):
        return None


def recorded_files(stamp, field):
    return {path: (value if isinstance(value, str) else value[field]) for path, value in stamp['files'].items()}


def classify(pin, dest, verify=False):
    """Which of MISSING/CURRENT/STALE/LOCAL dest is.

    Sizes and mtimes decide when they match the stamp, so an up-to-date core costs no hashing.
    When they differ (or verify is set) the files are hashed: a core whose bytes still match the
    stamp, but whose mtimes were touched, is not a local build.
    """
    dest = Path(dest)
    if not core_entries(dest):
        return MISSING
    stamp = read_stamp(dest)
    try:
        if verify or inventory(dest) != recorded_files(stamp, 'size_mtime'):
            if inventory(dest, hashes=True) != recorded_files(stamp, 'sha256'):
                return LOCAL
            # Same bytes, new mtimes: record them, so the next run is quick again.
            sizes = inventory(dest)
            for path, value in stamp['files'].items():
                if not isinstance(value, str):
                    value['size_mtime'] = sizes[path]
            (dest / STAMP_NAME).write_text(json.dumps(stamp, indent=2, sort_keys=True) + '\n')
    except (AttributeError, KeyError, TypeError):
        return LOCAL
    if stamp.get('tag') == pin['tag'] and stamp.get('sha256') == pin['xcframework']['sha256']:
        return CURRENT
    return STALE


def cache_dir(pin):
    base = os.environ.get('ICUBE_CORE_CACHE') or Path.home() / 'Library/Caches/iCube/core'
    return Path(base) / pin['tag']


def download(pin, asset, target):
    """Fetch one release asset to target with gh, or with curl for the public download URL."""
    target = Path(target)
    if shutil.which('gh'):
        with tempfile.TemporaryDirectory(dir=target.parent) as scratch:
            result = subprocess.run(['gh', 'release', 'download', pin['tag'], '-R', pin['repo'],
                                     '-p', asset, '-D', scratch, '--clobber'])
            fetched = Path(scratch) / asset
            if result.returncode == 0 and fetched.is_file():
                os.replace(fetched, target)
                return
        say('gh release download failed; trying the public download URL')
    url = f'https://github.com/{pin["repo"]}/releases/download/{pin["tag"]}/{asset}'
    if subprocess.run(['curl', '-fL', '--retry', '3', '--silent', '--show-error',
                       '-o', str(target), url]).returncode != 0:
        raise CoreError(f'Could not download {url}')


def ensure_asset(pin, key='xcframework', fetch=download):
    """The verified cached zip for pin[key], downloading it if it is not cached yet."""
    asset, expected = pin[key]['asset'], pin[key]['sha256']
    folder = cache_dir(pin)
    folder.mkdir(parents=True, exist_ok=True)
    cached = folder / asset
    if cached.is_file():
        if file_hash(cached) == expected:
            return cached
        say(f'cached {cached} does not match the pin; downloading it again')
        cached.unlink()
    partial = folder / f'.{asset}.{os.getpid()}.partial'
    try:
        say(f'downloading {asset} from {pin["repo"]} release {pin["tag"]}')
        fetch(pin, asset, partial)
        actual = file_hash(partial)
        if actual != expected:
            raise CoreError(f'{asset} from {pin["tag"]} has sha256 {actual}; the pin expects {expected}')
        os.replace(partial, cached)
    finally:
        if partial.exists():
            partial.unlink()
    return cached


def ditto(*arguments):
    if subprocess.run(['ditto', *map(str, arguments)]).returncode != 0:
        raise CoreError(f'ditto {" ".join(map(str, arguments))} failed')


def remove(path):
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.exists():
        shutil.rmtree(path)


def unpack(pin, archive, dest):
    """Replace the core entries in dest with the archive's xcframework and its loose slices."""
    dest = Path(dest)
    dest.mkdir(parents=True, exist_ok=True)
    scratch = Path(tempfile.mkdtemp(prefix='.core-unpack-', dir=dest.parent))
    try:
        ditto('-x', '-k', archive, scratch)
        xcf = scratch / XCFRAMEWORK
        try:
            libraries = plistlib.loads((xcf / 'Info.plist').read_bytes())['AvailableLibraries']
        except (OSError, KeyError, plistlib.InvalidFileException) as error:
            raise CoreError(f'{archive} holds no valid {XCFRAMEWORK}: {error}') from error
        for library in libraries:
            source = xcf / library['LibraryIdentifier'] / library['LibraryPath']
            if not source.is_dir():
                raise CoreError(f'{archive} is missing {source.relative_to(scratch)}')
            ditto(source, scratch / library['LibraryPath'])
        # The archive carries the build machine's mtimes. The app's core phase warns when a
        # Source/Core file is newer than the slice it links, so a fresh clone would warn on every
        # build: date the unpacked files now, as a checkout of the tracked core used to.
        now = time.time()
        for path in scratch.rglob('*'):
            if path.is_file() and not path.is_symlink():
                os.utime(path, (now, now))
        for entry in core_entries(dest):
            remove(entry)
        remove(dest / STAMP_NAME)
        for entry in core_entries(scratch):
            os.replace(entry, dest / entry.name)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    sizes, hashes = inventory(dest), inventory(dest, hashes=True)
    files = {path: (sizes[path] if isinstance(sizes[path], str)
                    else {'size_mtime': sizes[path], 'sha256': hashes[path]}) for path in sizes}
    stamp = {'repo': pin['repo'], 'tag': pin['tag'], 'sha256': pin['xcframework']['sha256'], 'files': files}
    (dest / STAMP_NAME).write_text(json.dumps(stamp, indent=2, sort_keys=True) + '\n')


def run(pin, dest=DEST, force=False, strict=False, fetch=download):
    """Bring dest to the pin. Returns the final state (CURRENT, or LOCAL when a local core is kept)."""
    state = classify(pin, dest, verify=strict)
    if state == CURRENT:
        return CURRENT
    if state == LOCAL and not (force or strict):
        say(f'warning: {dest} holds a core that is not the unpacked pin {pin["tag"]} (a local build?). Keeping it. '
            f'Run `python3 Tools/core/fetch_core.py --force` to replace it with the pinned core.')
        return LOCAL
    if state == LOCAL:
        say(f'replacing the core in {dest}, which is not the unpacked pin {pin["tag"]}')
    unpack(pin, ensure_asset(pin, fetch=fetch), dest)
    if classify(pin, dest, verify=strict) != CURRENT:
        raise CoreError(f'{dest} does not match {pin["tag"]} after unpacking')
    say(f'{pin["tag"]} unpacked into {dest}')
    return CURRENT


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--force', action='store_true',
                      help='replace a core that is not the pin (a local build), saying so')
    mode.add_argument('--strict', action='store_true',
                      help='like --force, and verify every unpacked file by sha256 (CI, releases)')
    mode.add_argument('--status', action='store_true', help='print missing/current/stale/local and exit')
    mode.add_argument('--pin', metavar='KEY',
                      help='print one pin value (tag, repo, xcframework.sha256, dsyms.sha256, ...)')
    mode.add_argument('--download', metavar='ASSET', choices=('xcframework', 'dsyms'),
                      help='download and verify one pinned asset, then print its cached path')
    parser.add_argument('--dest', type=Path, default=DEST, help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    try:
        pin = load_pin()
        if args.pin:
            value = pin
            for part in args.pin.split('.'):
                value = value[part]
            print(value)
        elif args.download:
            print(ensure_asset(pin, args.download))
        elif args.status:
            print(classify(pin, args.dest, verify=True))
        else:
            run(pin, args.dest, force=args.force, strict=args.strict)
    except (CoreError, KeyError, TypeError) as error:
        say(f'error: {error}')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
