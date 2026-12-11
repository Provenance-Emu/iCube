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
from contextlib import contextmanager
import fcntl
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
# Longest a single asset download may take (seconds), for gh and for curl.
DOWNLOAD_TIMEOUT = int(os.environ.get('ICUBE_CORE_DOWNLOAD_TIMEOUT', '1800'))
XCFRAMEWORK = 'PVlibDolphin.xcframework'
LOOSE_GLOB = 'PVlibDolphin-*.framework'
# Slices Tuist and the app's build need; a local build is expected to have these.
BUILD_SLICES = ('ios-arm64', 'ios-arm64-simulator', 'tvos-arm64', 'tvos-arm64-simulator')
# A published core also carries Mac Catalyst.
PINNED_SLICES = BUILD_SLICES + ('ios-arm64-maccatalyst',)
# Everything the core's CMake build reads. One list for the freshness check (CI), the dev loop
# (Tools/dev-loop/icube.py) and prepare-release-core.sh; Provenance's build_slice.py keys its
# cache on the same paths (DOLPHIN_BUILD_PATHS). A path missing here makes a stale core look fresh.
CORE_SOURCE_PATHS = ('Source/Core', 'Source/iOS/Library', 'Externals', 'CMake', 'CMakeLists.txt',
                     'Source/CMakeLists.txt', 'Source/iOS/CMakeLists.txt', 'Data/Sys/ApprovedInis.json',
                     'BuildiOSXCFramework.py',
                     # BuildiOSXCFramework.py compiles with this profile whenever it exists.
                     'pgo/icube.profdata')
# Inputs that change how CI builds the core without changing its sources: core.yml holds the build
# recipe and the Xcode version CI selects. They name a CI build (core_key), so a toolchain or recipe
# change rebuilds instead of reusing an older artifact, but they do not make the pin stale.
CORE_BUILD_RECIPE_PATHS = ('.github/workflows/core.yml',)
FRESH = 'fresh'
# core.yml names a CI core build BUILD_NAME_PREFIX + the first BUILD_KEY_LENGTH hex digits of core_key.
BUILD_NAME_PREFIX = 'PVlibDolphin-core-'
BUILD_KEY_LENGTH = 16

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
        if len(pin['source_commit']) != 40:
            raise KeyError('source_commit')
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


def write_stamp(dest, stamp):
    """Replace the stamp atomically: a stopped or failed write leaves the previous stamp intact."""
    target = Path(dest) / STAMP_NAME
    handle, temporary = tempfile.mkstemp(prefix='.core-pin.', dir=dest)
    try:
        with os.fdopen(handle, 'w') as stream:
            stream.write(json.dumps(stamp, indent=2, sort_keys=True) + '\n')
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def classify(pin, dest, verify=False, refresh=False):
    """Which of MISSING/CURRENT/STALE/LOCAL dest is.

    Sizes and mtimes decide when they match the stamp, so an up-to-date core costs no hashing.
    When they differ (or verify is set) the files are hashed: a core whose bytes still match the
    stamp, but whose mtimes were touched, is not a local build. refresh then records the new
    mtimes, so the next run is quick again.
    """
    dest = Path(dest)
    if not core_entries(dest):
        return MISSING
    stamp = read_stamp(dest)
    if isinstance(stamp, dict) and stamp.get('installing'):
        # An install of ours stopped part way: finish it rather than keep it as a local build.
        return STALE
    try:
        quick = inventory(dest) == recorded_files(stamp, 'size_mtime')
        if verify or not quick:
            if inventory(dest, hashes=True) != recorded_files(stamp, 'sha256'):
                return LOCAL
            if refresh and not quick:
                sizes = inventory(dest)
                for path, value in stamp['files'].items():
                    if not isinstance(value, str):
                        value['size_mtime'] = sizes[path]
                write_stamp(dest, stamp)
    except (AttributeError, KeyError, TypeError):
        return LOCAL
    if stamp.get('tag') == pin['tag'] and stamp.get('sha256') == pin['xcframework']['sha256']:
        return CURRENT
    return STALE


def cache_dir(pin, key='xcframework'):
    """Keyed by digest, so two checkouts pinning different bytes never share (or replace) an entry."""
    base = os.environ.get('ICUBE_CORE_CACHE') or Path.home() / 'Library/Caches/iCube/core'
    return Path(base) / pin['tag'] / pin[key]['sha256']


def download(pin, asset, target):
    """Fetch one release asset to target with gh, or with curl for the public download URL."""
    target = Path(target)
    if shutil.which('gh'):
        with tempfile.TemporaryDirectory(dir=target.parent) as scratch:
            try:
                result = subprocess.run(['gh', 'release', 'download', pin['tag'], '-R', pin['repo'],
                                         '-p', asset, '-D', scratch, '--clobber'],
                                        timeout=DOWNLOAD_TIMEOUT)
                ok = result.returncode == 0
            except subprocess.TimeoutExpired:
                say(f'gh release download took longer than {DOWNLOAD_TIMEOUT} s')
                ok = False
            fetched = Path(scratch) / asset
            if ok and fetched.is_file():
                os.replace(fetched, target)
                return
        say('gh release download failed; trying the public download URL')
    url = f'https://github.com/{pin["repo"]}/releases/download/{pin["tag"]}/{asset}'
    # A stalled transfer (under 1 KB/s for a minute) fails instead of holding the install lock.
    command = ['curl', '-fL', '--retry', '3', '--silent', '--show-error', '--connect-timeout', '30',
               '--speed-limit', '1024', '--speed-time', '60', '--max-time', str(DOWNLOAD_TIMEOUT),
               '-o', str(target), url]
    try:
        failed = subprocess.run(command, timeout=DOWNLOAD_TIMEOUT + 60).returncode != 0
    except subprocess.TimeoutExpired:
        failed = True
    if failed:
        Path(target).unlink(missing_ok=True)
        raise CoreError(f'Could not download {url} (network error or no progress); '
                        f'check the connection and run it again')


def ensure_asset(pin, key='xcframework', fetch=download):
    """The verified cached zip for pin[key], downloading it if it is not cached yet.

    Entries only ever appear by an atomic rename of bytes that matched the digest in their path.
    """
    asset, expected = pin[key]['asset'], pin[key]['sha256']
    folder = cache_dir(pin, key)
    folder.mkdir(parents=True, exist_ok=True)
    cached = folder / asset
    if cached.is_file():
        if file_hash(cached) == expected:
            return cached
        say(f'cached {cached} does not match the pin; downloading it again')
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


def slice_identifiers(xcf):
    """LibraryIdentifier -> library entry of an xcframework's Info.plist ({} when unreadable)."""
    try:
        libraries = plistlib.loads((Path(xcf) / 'Info.plist').read_bytes())['AvailableLibraries']
        return {library['LibraryIdentifier']: library for library in libraries}
    except (OSError, KeyError, TypeError, plistlib.InvalidFileException):
        return {}


def check_archive(xcf, required=PINNED_SLICES):
    """Every required slice is listed and has its executable; raises CoreError otherwise."""
    libraries = slice_identifiers(xcf)
    if not libraries:
        raise CoreError(f'no valid {XCFRAMEWORK}/Info.plist in the release archive')
    missing = sorted(set(required) - set(libraries))
    if missing:
        raise CoreError(f'the release archive lacks the slices {", ".join(missing)}')
    for identifier, library in libraries.items():
        framework = library['LibraryPath']
        binary = library.get('BinaryPath') or f'{framework}/{Path(framework).stem}'
        if not (Path(xcf) / identifier / binary).is_file():
            raise CoreError(f'the release archive has no executable {identifier}/{binary}')
    return libraries


@contextmanager
def install_lock(dest):
    """Serialize installers sharing one build folder. BuildiOSXCFramework.py takes the same lock
    (build/.core-fetch.lock) while it writes and packages a local build there."""
    Path(dest).parent.mkdir(parents=True, exist_ok=True)
    with open(Path(dest).parent / '.core-fetch.lock', 'w') as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        yield


def unpack(pin, archive, dest, required=PINNED_SLICES):
    """Replace the core entries in dest with the archive's xcframework and its loose slices.

    Everything is extracted and checked in a private folder first. The stamp says `installing`
    while the old entries are swapped out, so an interrupted run is finished by the next one.
    """
    dest = Path(dest)
    dest.mkdir(parents=True, exist_ok=True)
    scratch = Path(tempfile.mkdtemp(prefix='.core-unpack-', dir=dest.parent))
    try:
        ditto('-x', '-k', archive, scratch)
        xcf = scratch / XCFRAMEWORK
        for identifier, library in check_archive(xcf, required).items():
            ditto(xcf / identifier / library['LibraryPath'], scratch / library['LibraryPath'])
        # The archive carries the build machine's mtimes. The app's core phase warns when a
        # Source/Core file is newer than the slice it links, so a fresh clone would warn on every
        # build: date the unpacked files now, as a checkout of the tracked core used to.
        now = time.time()
        for path in scratch.rglob('*'):
            if path.is_file() and not path.is_symlink():
                os.utime(path, (now, now))
        write_stamp(dest, {'installing': pin['tag']})
        for entry in core_entries(dest):
            remove(entry)
        for entry in core_entries(scratch):
            os.replace(entry, dest / entry.name)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    sizes, hashes = inventory(dest), inventory(dest, hashes=True)
    files = {path: (sizes[path] if isinstance(sizes[path], str)
                    else {'size_mtime': sizes[path], 'sha256': hashes[path]}) for path in sizes}
    write_stamp(dest, {'repo': pin['repo'], 'tag': pin['tag'], 'sha256': pin['xcframework']['sha256'],
                       'files': files})


def warn_local(pin, dest):
    say(f'warning: {dest} holds a core that is not the unpacked pin {pin["tag"]} (a local build?). '
        f'Keeping it. Run `python3 Tools/core/fetch_core.py --force` to replace it with the pinned core.')
    # BuildiOSXCFramework.py repacks only the slices it finds, so a source build on a fresh clone
    # (device slices by default) leaves the simulator ones out, and Tuist cannot resolve them.
    missing = sorted(set(BUILD_SLICES) - set(slice_identifiers(Path(dest) / XCFRAMEWORK)))
    if missing:
        say(f'warning: that core has no {", ".join(missing)} slice. Build them '
            f'(python3 BuildiOSXCFramework.py --platforms OS64 SIMULATORARM64 TVOS SIMULATOR_TVOS), '
            f'or restore the pinned core with --force.')


def run(pin, dest=DEST, force=False, strict=False, fetch=download, required=PINNED_SLICES):
    """Bring dest to the pin. Returns the final state (CURRENT, or LOCAL when a local core is kept).

    strict always installs afresh from the verified archive, so the result never depends on what
    the writable stamp claims.
    """
    with install_lock(dest):
        state = classify(pin, dest, refresh=True)
        if state == CURRENT and not strict:
            return CURRENT
        if state == LOCAL and not (force or strict):
            warn_local(pin, dest)
            return LOCAL
        if state == LOCAL:
            say(f'replacing the core in {dest}, which is not the unpacked pin {pin["tag"]}')
        unpack(pin, ensure_asset(pin, fetch=fetch), dest, required)
        if classify(pin, dest, verify=strict) != CURRENT:
            raise CoreError(f'{dest} does not match {pin["tag"]} after unpacking')
    say(f'{pin["tag"]} unpacked into {dest}')
    return CURRENT


def git(*arguments, root=ROOT, check=True):
    result = subprocess.run(['git', '-C', str(root), *arguments], capture_output=True, text=True)
    if check and result.returncode:
        raise CoreError(f'git {" ".join(arguments)}: {result.stderr.strip()}')
    return result


def freshness(pin, root=ROOT, worktree=False):
    """(FRESH or STALE, changed paths): do the core's sources at HEAD match the pinned build's?

    Compares the trees of HEAD and pin['source_commit'] under CORE_SOURCE_PATHS, so it needs no
    submodule checkout (a bumped gitlink counts as a change). worktree adds uncommitted and
    untracked files (local use). A commit that cannot be found, even after fetching it, is
    reported STALE: an unknown base must never pass as fresh.
    """
    commit = pin['source_commit']
    if git('cat-file', '-e', f'{commit}^{{commit}}', root=root, check=False).returncode:
        git('fetch', '--quiet', '--depth=1', 'origin', commit, root=root, check=False)
        if git('cat-file', '-e', f'{commit}^{{commit}}', root=root, check=False).returncode:
            return STALE, [f'(pinned source commit {commit} is not available)']
    changed = git('diff', '--name-only', commit, 'HEAD', '--', *CORE_SOURCE_PATHS, root=root).stdout.split()
    if worktree:
        changed += git('diff', '--name-only', commit, '--', *CORE_SOURCE_PATHS, root=root).stdout.split()
        changed += git('ls-files', '--others', '--exclude-standard', '--', *CORE_SOURCE_PATHS,
                       root=root).stdout.split()
    changed = sorted(set(changed))
    return (STALE if changed else FRESH), changed


def core_key(root=ROOT, rev='HEAD'):
    """A digest of rev's core inputs and CI build recipe: names a CI core build for reuse."""
    digest = hashlib.sha256()
    for path in CORE_SOURCE_PATHS + CORE_BUILD_RECIPE_PATHS:
        result = git('rev-parse', f'{rev}:{path}', root=root, check=False)
        digest.update(f'{path}={result.stdout.strip() if result.returncode == 0 else "-"}\n'.encode())
    return digest.hexdigest()


def build_name(root=ROOT, rev='HEAD'):
    """The artifact name core.yml gives a core built from rev's inputs."""
    if git('cat-file', '-e', f'{rev}^{{commit}}', root=root, check=False).returncode:
        raise CoreError(f'{rev} is not a commit in this checkout (git fetch origin {rev})')
    return f'{BUILD_NAME_PREFIX}{core_key(root, rev)[:BUILD_KEY_LENGTH]}'


def report_freshness(pin, worktree=False):
    state, changed = freshness(pin, worktree=worktree)
    print(state)
    if changed:
        say(f'core sources differ from {pin["tag"]} (built from {pin["source_commit"][:10]}):')
        for path in changed[:20]:
            say(f'  {path}')
        if len(changed) > 20:
            say(f'  ... and {len(changed) - 20} more')
    output = os.environ.get('GITHUB_OUTPUT')
    if output:
        with open(output, 'a') as handle:
            handle.write(f'stale={"true" if state == STALE else "false"}\nkey={core_key()[:BUILD_KEY_LENGTH]}\n')


def install_archive(archive, dest=DEST):
    """Install a core zip built in CI (same layout as the release asset) in place of the pin."""
    digest = file_hash(archive)
    with install_lock(dest):
        unpack({'repo': 'local', 'tag': f'ci-build-{digest[:12]}', 'xcframework': {'sha256': digest}},
               archive, dest)
    say(f'installed the CI-built core {archive} (sha256 {digest}) into {dest}')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--force', action='store_true',
                      help='replace a core that is not the pin (a local build), saying so')
    mode.add_argument('--strict', action='store_true',
                      help='always reinstall from the verified zip, replacing a local build, and re-check every file (CI)')
    mode.add_argument('--status', action='store_true', help='print missing/current/stale/local and exit')
    mode.add_argument('--pin', metavar='KEY',
                      help='print one pin value (tag, repo, xcframework.sha256, dsyms.sha256, ...)')
    mode.add_argument('--download', metavar='ASSET', choices=('xcframework', 'dsyms'),
                      help='download and verify one pinned asset, then print its cached path')
    mode.add_argument('--freshness', action='store_true',
                      help='print fresh/stale: whether HEAD\'s core sources match the pinned build '
                           '(also writes stale= and key= to $GITHUB_OUTPUT)')
    mode.add_argument('--install-archive', metavar='ZIP', type=Path,
                      help='install a CI-built PVlibDolphin.xcframework.zip instead of the pin')
    mode.add_argument('--build-name', metavar='REV',
                      help='print the artifact name core.yml gives a core built from REV (publish_core.sh)')
    parser.add_argument('--worktree', action='store_true',
                        help='with --freshness, also count uncommitted and untracked changes')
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
        elif args.build_name:
            print(build_name(rev=args.build_name))
        elif args.freshness:
            report_freshness(pin, worktree=args.worktree)
        elif args.install_archive:
            install_archive(args.install_archive, args.dest)
        else:
            run(pin, args.dest, force=args.force, strict=args.strict)
    except (CoreError, KeyError, TypeError) as error:
        say(f'error: {error}')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
