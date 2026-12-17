#!/bin/bash
set -euo pipefail

# The MotifCode target provides the same checkout and bundle paths in both configurations.
python3 - "$SCRIPT_INPUT_FILE_1" "$SCRIPT_INPUT_FILE_2" "$SCRIPT_OUTPUT_FILE_0" "$SCRIPT_OUTPUT_FILE_1" <<'PY'
import hashlib
import json
import shutil
import sys
from pathlib import Path

source, cli, bridge, mcp = map(Path, sys.argv[1:])
if bridge.parent.name != "Resources" or bridge.name != "source-bridge" or mcp != bridge.parent / "mcp":
    raise SystemExit("error: Expected Xcode bundle resource directories")
runtime = source / "runtime"
lock = json.loads((runtime / "package-lock.json").read_text())["packages"]
packages = []
for name, spec in lock.items():
    if not name or spec.get("dev"):
        continue
    if not name.startswith("node_modules/") or ".." in Path(name).parts:
        raise SystemExit(f"error: Invalid runtime package path {name}")
    manifest = runtime / name / "package.json"
    if not manifest.is_file() or json.loads(manifest.read_text())["version"] != spec["version"]:
        raise SystemExit(f'error: Run npm ci --omit=dev --ignore-scripts --prefix "{runtime}" to install {name}')
    packages.append(runtime / name)

# Clean the two generated directories, including files removed since the previous Xcode build.
for output in (bridge, mcp):
    if output.exists():
        shutil.rmtree(output)
    output.mkdir(parents=True)
for path in source.glob("*.cjs"):
    shutil.copy2(path, bridge)
for path in [runtime / "engine", runtime / "poc", *packages]:
    shutil.copytree(path, bridge / path.relative_to(source), ignore=shutil.ignore_patterns("node_modules", ".DS_Store"))
shutil.copy2(cli, mcp)
for src, dst in [(source / "bridge.cjs", bridge / "bridge.cjs"), (cli, mcp / cli.name)]:
    digest = hashlib.sha256(src.read_bytes()).hexdigest()
    if hashlib.sha256(dst.read_bytes()).hexdigest() != digest:
        raise SystemExit(f"error: Copy mismatch {dst}")
    print(f"Embedded {dst} SHA-256 {digest}")
PY
