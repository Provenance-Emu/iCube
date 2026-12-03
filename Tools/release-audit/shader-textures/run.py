#!/usr/bin/env python3
"""Compile the production FilterChain against host Metal, with fault and bounded-capability seams.
Use --baseline REV to demonstrate the real invalid-descriptor abort in that revision.
"""
import argparse
import os
from pathlib import Path
import re
import resource
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[3]
shader = root / 'Source/iOS/App/Common/Swift/Shaders'
parser = argparse.ArgumentParser()
parser.add_argument('--baseline', help='Revision to reproduce the invalid-descriptor abort')
parser.add_argument('--debug', action='store_true', help='Compile DEBUG diagnostics and regression fixtures')
parser.add_argument('--runtime-checkout', type=Path, help='Use a prepared PVSlangRuntime checkout instead of the app pin')
args = parser.parse_args()

def run(command, **kwargs):
    return subprocess.run(command, check=True, **kwargs)

with tempfile.TemporaryDirectory(prefix='icube-shader-textures-') as temp:
    build = Path(temp)
    harness = (Path(__file__).parent / 'main.swift').read_text()
    if args.baseline:
        # Historical sources and their support files belonged to iCube.
        old = build / 'legacy'
        old.mkdir()
        relative = shader.relative_to(root)
        names = ['FilterChain.swift', 'CompiledShader.swift', 'CompiledShaderContainer.swift',
                 'CompilerEnums.swift', 'ShaderPassBindings.swift', 'ShaderPassSemantics.swift',
                 'ShaderParameter.swift', 'Matrix.swift', 'Shaders.metal']
        for name in names:
            (old / name).write_bytes(subprocess.check_output(['git', 'show', f'{args.baseline}:{relative}/{name}'], cwd=root))
        shader = old
        harness = harness[:harness.index('// Finite checks')]
    else:
        checkout = args.runtime_checkout
        if checkout is None:
            manifest = (root / 'Source/iOS/App/Project.swift').read_text()
            release = re.search(r'PVSlangRuntime\.git", requirement: \.exact\("([^"]+)"\)\), // Verified source ([0-9a-f]{40})$', manifest, re.MULTILINE)
            if not release:
                raise SystemExit("Missing verified PVSlangRuntime version and source revision in Project.swift")
            version, revision = release.groups()
            checkout = build / 'runtime'
            run(['git', 'clone', '--quiet', '--depth', '1', '--branch', version,
                 'https://github.com/Provenance-Emu/PVSlangRuntime.git', str(checkout)])
            actual = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=checkout, text=True).strip()
            if actual != revision:
                raise SystemExit(f"PVSlangRuntime {version} resolves to {actual}, expected {revision}")
        shader = checkout / 'Sources/PVSlangRuntime'
        # Match SwiftPM's resource lookup in the standalone audit executable.
        (build / 'AuditBundle.swift').write_text('import Foundation\nextension Bundle { static var module: Bundle { .main } }\n')
        for metal in (shader / 'Resources').glob('*.metal'):
            shutil.copy2(metal, build)
    source = (shader / 'FilterChain.swift').read_text()
    faults = {'device.makeTexture(descriptor: td) else { return false }':
              'auditMakeTexture(device, td) else { return false }'}
    if args.baseline:
        faults = {'device.makeTexture(descriptor: td)': 'auditMakeTexture(device, td)'}
    else:
        faults.update({
            'device.makeBuffer(length: sizeMax, options: .storageModePrivate)': 'auditMakeClearBuffer(device, sizeMax)',
            'let encoder = commandBuffer.makeBlitCommandEncoder() else { return false }':
                'let encoder = auditMakeClearEncoder(commandBuffer) else { return false }',
            'maxBufferLength: device.maxBufferLength': 'maxBufferLength: auditMaxBufferLength(device)',
        })
    for needle, replacement in faults.items():
        assert source.count(needle) == 1, needle
        source = source.replace(needle, replacement)
    (build / 'FilterChain.swift').write_text(source)
    (build / 'main.swift').write_text(harness)
    if args.baseline:
        run(['xcrun', '-sdk', 'macosx', 'metal', '-c', str(shader / 'Shaders.metal'), '-o', str(build / 'Shaders.air')])
        run(['xcrun', '-sdk', 'macosx', 'metallib', str(build / 'Shaders.air'), '-o', str(build / 'default.metallib')])
    support = [str(path) for path in shader.glob('*.swift') if path.name != 'FilterChain.swift']
    run(['xcrun', 'swiftc', *(['-D', 'DEBUG'] if args.debug else []), *support,
         *map(str, build.glob('*.swift')), '-o', str(build / 'audit')])
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    command = [str(build / 'audit')]
    if args.baseline:
        command.append('--baseline-crash')
    result = subprocess.run(command, env={**os.environ, 'MTL_DEBUG_LAYER': '1'}, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(result.stdout)
    if args.baseline:
        assert result.returncode == -6 and 'validateWithDevice' in result.stdout, result.returncode
        print('PASS: baseline reproduced native Metal descriptor validation SIGABRT')
    else:
        result.check_returncode()
