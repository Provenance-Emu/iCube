"""Rebuild the two iCube uBorder compositors without modifying the source checkout.

Usage: python3 rebuild.py /path/to/slang-shaders /path/to/oeshaders
Use the compiler shipped by JoeMatt/slang-shaders-metal at 882a040.
"""

import argparse
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import zipfile


REVISION = "e97ef5526d72835f12f298c1f255faf7703dfc01"
HERE = Path(__file__).resolve().parent
ASSETS = HERE.parents[1] / "Assets/compiled_shaders/bezel/uborder/preset_tools"


def compile_preset(compiler, preset, output, work):
    packed = work / output.name
    subprocess.run([compiler, "compile", "--disable-cache", preset, packed, "2.4"],
                   cwd=compiler.parent, env={**os.environ, "SWIFT_DETERMINISTIC_HASHING": "1"}, check=True)
    # The OpenEmu tool does not set stable ZIP timestamps.
    with zipfile.ZipFile(packed) as source, zipfile.ZipFile(output, "w") as dest:
        for name in sorted(source.namelist()):
            dest.writestr(zipfile.ZipInfo(name), source.read(name), compress_type=zipfile.ZIP_DEFLATED)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("slang_checkout", type=Path)
    parser.add_argument("oeshaders", type=Path)
    args = parser.parse_args()
    compiler = args.oeshaders.resolve()

    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        archive = work / "uborder.tar"
        with archive.open("wb") as out:
            subprocess.run(["git", "-C", args.slang_checkout, "archive", REVISION, "bezel/uborder"],
                           stdout=out, check=True)
        with tarfile.open(archive) as source:
            source.extractall(work, filter="data")
        with (HERE / "skip-zero-coverage-reflections.patch").open() as patch:
            subprocess.run(["patch", "-p1"], cwd=work, stdin=patch, check=True)

        uborder = work / "bezel/uborder"
        unlit = uborder / "preset_tools/append-uborder-bezel-reflections.slangp"
        compile_preset(compiler, unlit, ASSETS / unlit.with_suffix(".oecompiledshader").name, work)

        # Same room-light passes and frame as the standalone ambient preset. The
        # final pass uses uBorder's plain picture sampler in place of crt-nobody.
        lit = uborder / "base_presets/uborder-koko-ambi/uborder-koko-ambi-crt-nobody.slangp"
        plain_lit = lit.with_name("icube-uborder-room-light.slangp")
        plain_lit.write_text(lit.read_text().replace(
            "shaders/content_koko_ambi/crt-nobody.slang", "shaders/uborder-koko-ambi.slang"))
        compile_preset(compiler, plain_lit, ASSETS / plain_lit.with_suffix(".oecompiledshader").name, work)


if __name__ == "__main__":
    main()
