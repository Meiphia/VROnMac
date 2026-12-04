#!/usr/bin/env python3
"""Assemble a preview using an explicit, previously built component bundle."""
import argparse
import hashlib
import os
import re
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--components-app", required=True, type=Path,
                        help="Existing VRonMac app supplying the native/runtime payload")
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--identity", default="-", help="codesign identity, default ad-hoc")
    parser.add_argument("--tracker-service", type=Path,
                        help="Freshly built vrconmac-tracker-service to bundle (default: keep the component one)")
    parser.add_argument("--version", default="0.5.0", help="CFBundleShortVersionString and payload revision")
    parser.add_argument("--build-number", default="20", help="CFBundleVersion")
    parser.add_argument("--bridge", type=Path,
                        help="Freshly built vrconmac-bridge to bundle (default: keep the component one)")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    component_app = args.components_app.resolve(strict=True)
    destination = args.output.absolute()
    if destination.exists():
        raise SystemExit(f"Output already exists: {destination}")
    binary = root / "build/launcher/VRonMac"
    if not binary.is_file():
        raise SystemExit("Build the launcher with bash scripts/build-launcher.sh first.")
    # Check every input before copying anything.
    swift_source = root / "launcher/SessionCore.swift"
    if binary.stat().st_mtime < swift_source.stat().st_mtime:
        raise SystemExit("launcher/SessionCore.swift is newer than the launcher build. "
                         "Run bash scripts/build-launcher.sh again.")
    swift = swift_source.read_text()
    runtimes = []
    for name, target, built in [("original", "original.dll", root / "runtime/out/vrconmac_xr.dll"),
                                ("preview", "runtime.dll", root / "tracking/lighthouse/fullbody/runtime/out/vrconmac_xr.dll")]:
        if not built.is_file():
            raise SystemExit(f"Build {built} first.")
        digest = hashlib.sha256(built.read_bytes()).hexdigest()
        expected = re.search(r'private let %sHash = "([0-9a-f]{64})"' % name, swift)
        if not expected or expected.group(1) != digest:
            raise SystemExit(f"{built} does not match launcher/SessionCore.swift. "
                             "Run scripts/update-runtime-hashes.py, then bash scripts/build-launcher.sh.")
        runtimes.append((target, built))
    tracker_service = None
    if args.tracker_service:
        tracker_service = args.tracker_service.absolute()
        if not tracker_service.is_file() or not os.access(tracker_service, os.X_OK):
            raise SystemExit(f"Tracker service not found: {tracker_service}. Run bash scripts/build-tracker-service.sh first.")
    bridge = None
    if args.bridge:
        bridge = args.bridge.absolute()
        if not bridge.is_file() or not os.access(bridge, os.X_OK):
            raise SystemExit(f"Bridge not found: {bridge}. Run bash tracking/lighthouse/fullbody/bridge/build.sh first.")
    subprocess.run([str(component_app / "Contents/MacOS/VRonMac"), "--verify-payload"], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(component_app)], check=True)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".preview-") as staging:
        app = Path(staging) / "VRonMac.app"
        shutil.copytree(component_app, app, symlinks=True)
        executable = app / "Contents/MacOS/VRonMac"
        shutil.copy2(binary, executable)
        payload = app / "Contents/Resources/payload"
        for target, built in runtimes:
            shutil.copy2(built, payload / "tracker" / target)
        if tracker_service:
            shutil.copy2(tracker_service, payload / "tracker/service")
        if bridge:
            shutil.copy2(bridge, payload / "bridge/vrconmac-bridge")
        tools = payload / "tools"
        tools.mkdir(exist_ok=True)
        shutil.copy2(root / "scripts/freeze-watch.sh", tools / "freeze-watch.sh")
        os.chmod(tools / "freeze-watch.sh", 0o755)
        licenses = payload / "Licenses"
        licenses.mkdir(exist_ok=True)
        shutil.copy2(root / "LICENSE", licenses / "VRonMac-MIT.txt")
        shutil.copy2(root / "docs/release-status.md", licenses / "Release-Status.md")
        shutil.copy2(root / "docs/third-party-sources.md", licenses / "Source-Provenance.md")
        shutil.copy2(root / "vendor/OXRSys/LICENSE", licenses / "OXRSys-MPL.txt")
        files = []
        for path in sorted(payload.rglob("*")):
            if path.is_symlink():
                path.resolve(strict=True).relative_to(payload.resolve())
            if path.is_file() and path != payload / "manifest.json":
                files.append({"path": path.relative_to(payload).as_posix(),
                              "sha256": hashlib.sha256(path.read_bytes()).hexdigest()})
        (payload / "manifest.json").write_text(json.dumps(
            {"schema": 1, "revision": args.version, "files": files}, indent=2) + "\n")
        info_path = app / "Contents/Info.plist"
        info = plistlib.loads(info_path.read_bytes())
        info["CFBundleVersion"] = args.build_number
        info["CFBundleShortVersionString"] = args.version
        info_path.write_bytes(plistlib.dumps(info))
        subprocess.run(["codesign", "--force", "--sign", args.identity, str(app)], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
        subprocess.run([str(executable), "--verify-payload"], check=True)
        app.rename(destination)
    print(destination)


if __name__ == "__main__":
    main()
