#!/usr/bin/env python3
"""Write the SHA-256 of the freshly built game runtimes into launcher/SessionCore.swift.

Run after runtime/build-mingw.sh and tracking/lighthouse/fullbody/runtime/build-mingw.sh,
before scripts/build-launcher.sh. The launcher only installs or swaps runtime DLLs whose
hashes it knows; the previous build's hashes stay in the "previous" lists so existing
installs upgrade automatically.
"""
import hashlib
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
source = root / "launcher/SessionCore.swift"
builds = {
    "originalHash": root / "runtime/out/vrconmac_xr.dll",
    "previewHash": root / "tracking/lighthouse/fullbody/runtime/out/vrconmac_xr.dll",
}
text = source.read_text()
for name, dll in builds.items():
    if not dll.is_file():
        raise SystemExit(f"Missing {dll}; build it first.")
    digest = hashlib.sha256(dll.read_bytes()).hexdigest()
    pattern = re.compile(r'(private let %s = ")([0-9a-f]{64}|@[A-Z_]+@)(")' % name)
    match = pattern.search(text)
    if not match:
        raise SystemExit(f"Could not find {name} in {source}")
    old = match.group(2)
    if old == digest:
        print(f"{name}: unchanged {digest}")
        continue
    text = pattern.sub(lambda m: m.group(1) + digest + m.group(3), text, count=1)
    if re.fullmatch(r"[0-9a-f]{64}", old):
        listname = "previousOriginalHashes" if name == "originalHash" else "previousPreviewHashes"
        text = re.sub(r"(private static let %s = \[\n)" % listname,
                      lambda m: m.group(1) + f'        "{old}",\n', text, count=1)
    print(f"{name}: {old} -> {digest}")
source.write_text(text)
