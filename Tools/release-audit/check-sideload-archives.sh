#!/usr/bin/env bash
set -euo pipefail
for archive in NonJailbroken Jailbroken TrollStore; do
  python3 Tools/release-audit/check_device_core.py --platform ios \
    --archive "archives/$archive.xcarchive" --dsym "$DOL_RELEASE_SYMBOLS/iphoneos.dSYM"
  python3 Tools/release-audit/check_embedded_frameworks.py "archives/$archive.xcarchive/Products/Applications/iCube.app"
done
