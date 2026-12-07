#!/usr/bin/env python3
"""Run production continuity controllers on macOS, without app/core builds.

Pass the candidate SourcePackages/checkouts directory. Dependencies are linked
read-only into an isolated package; only UIKit/ObjC app bridges are substituted.
"""
import argparse
import pathlib
import re
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("checkouts", type=pathlib.Path)
parser.add_argument("--scratch", type=pathlib.Path)
parser.add_argument("--include-package-tests", action="store_true")
parser.add_argument("--build-only", action="store_true", help="Compile the controller target without running tests")
args = parser.parse_args()
app = pathlib.Path(__file__).resolve().parents[2]
scratch = args.scratch or pathlib.Path(tempfile.mkdtemp(prefix="icube-continuity-controllers-"))
scratch.mkdir(parents=True, exist_ok=True)
sources = scratch / "Sources"
sources.mkdir(exist_ok=True)
for name in ("PVSyncRules", "PVWebServer", "PVContinuity"):
    target = sources / name
    if not target.exists():
        target.symlink_to(args.checkouts.resolve() / name / "Sources" / name, target_is_directory=True)
reader = sources / "PVSignedCloudEntitlements"
if not reader.exists():
    reader.symlink_to(args.checkouts.resolve() / "PVCloudSync/Sources/PVSignedCloudEntitlements", target_is_directory=True)
host = sources / "Host"
host.mkdir(exist_ok=True)
for name in ("ContinuityPaths.swift", "ICubeContinuityFileProvider.swift"):
    # Combine is implicitly available through the application target's imports.
    (host / name).write_text("import Combine\n" + (app / "Common/Continuity" / name).read_text())
manager = (app / "Common/Continuity/ContinuityManager.swift").read_text()
def declaration(start):
    match = re.search(r"^(?P<indent> +)" + start, manager, re.MULTILINE)
    if match is None:
        raise ValueError(f"Missing Swift declaration matching {start}")
    end = manager.index("\n" + match["indent"] + "}", match.end())
    return manager[match.start():end + len(match["indent"]) + 2]

prompts = "\n".join(declaration("struct " + name + r"\b") for name in
                    ("PendingPairingPrompt", "PendingLibraryPullPrompt"))
methods = [declaration(r"(?:fileprivate )?func " + name + r"\b").replace("fileprivate func", "func")
           for name in ("awaitPairingApproval", "awaitLibraryPullApproval")]
(host / "ApprovalManager.swift").write_text('''import Foundation
import PVContinuity
@MainActor final class HostApprovalManager {
    var pendingPairing: PendingPairingPrompt?
    var pendingLibraryPull: PendingLibraryPullPrompt?
    func refreshLibraryGrants() async {}
''' + prompts + "\n" + "\n".join(methods) + "\n}\n")
for name in ("ICubeHandoffReceiver.swift", "ICubeHandoffHost.swift", "ICubeLiveHandoff.swift", "ICubeSaveStateMinter.swift", "ICubeV2Library.swift", "ICubeLibraryGrants.swift", "ICubeNearbyLibrary.swift", "RemoteGameCatalog.swift", "RemoteLibrarySources.swift", "ContinuityApprovalRequest.swift", "ContinuityTransferGate.swift", "ContinuityFileDigestCache.swift"):
    path = app / "Common/Continuity" / name
    if path.exists():
        (host / name).write_text(path.read_text())
(host / "SignedCloudKitEntitlements.swift").write_text((app / "Common/Services/SignedCloudKitEntitlements.swift").read_text())
fixtures = app / "Project/Tests/ContinuityControllers"
(host / "Bridges.swift").write_text((fixtures / "Bridges.swift").read_text())
tests = scratch / "Tests"
tests.mkdir(exist_ok=True)
(tests / "ContinuityControllerTests.swift").write_text((fixtures / "ContinuityControllerTests.swift").read_text())
extra_targets = ""
if args.include_package_tests:
    for relative, source in (
        ("Sources/PVContinuityTesting", "Sources/PVContinuityTesting"),
        ("PackageTests", "Tests/PVContinuityTests"),
    ):
        target = scratch / relative
        if not target.exists():
            target.symlink_to(args.checkouts.resolve() / "PVContinuity" / source, target_is_directory=True)
    extra_targets = ''',
    .target(name: "PVContinuityTesting", dependencies: ["PVContinuity", "PVWebServer"]),
    .testTarget(name: "PVContinuityTests", dependencies: ["PVContinuity", "PVContinuityTesting", "PVWebServer"], path: "PackageTests")
'''
kit = scratch / "ContinuityKit"
if not kit.exists():
    kit.symlink_to(args.checkouts.resolve() / "ContinuityKit", target_is_directory=True)
(scratch / "Package.swift").write_text('''// swift-tools-version:5.9
import PackageDescription
// ContinuityKit 2 brings PVRemoteLibrary and PVSystems as packages of its own, so the harness takes them from
// there rather than declaring local copies with the same module names.
let package = Package(name: "ContinuityControllerHarness", platforms: [.macOS(.v14)], dependencies: [
    .package(path: "ContinuityKit"),
    .package(url: "https://github.com/Provenance-Emu/PVRemoteLibrary.git", exact: "0.3.5"),
    .package(url: "https://github.com/Provenance-Emu/PVSystems.git", from: "1.0.4")
], targets: [
    .target(name: "PVSyncRules"),
    .target(name: "PVWebServer", resources: [.process("Resources")]),
    .target(name: "PVContinuity", dependencies: ["PVSyncRules", "PVWebServer"]),
    .target(name: "PVSignedCloudEntitlements"),
    .target(name: "Host", dependencies: ["PVSignedCloudEntitlements", "PVContinuity", "PVSyncRules", "ContinuityKit",
        .product(name: "ContinuityRemoteLibrary", package: "ContinuityKit"),
        .product(name: "PVRemoteLibrary", package: "PVRemoteLibrary"), .product(name: "PVSystems", package: "PVSystems")]),
    .testTarget(name: "ControllerTests", dependencies: ["Host", "PVContinuity", "ContinuityKit"], path: "Tests")
''' + extra_targets + "])\n")
print(f"Harness: {scratch}", flush=True)
action = ["build", "--target", "Host"] if args.build_only else ["test"]
raise SystemExit(subprocess.call(["xcrun", "swift", *action, "--package-path", str(scratch), "--jobs", "4"]))
