#!/usr/bin/env python3
"""Verify that Mac Studio and the pinned upstream mark library share assets."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import runpy
import subprocess
import tempfile
import tomllib


ROOT = Path(__file__).resolve().parents[1]
DEPENDENCIES = ("anyhow", "image", "same-file", "serde", "serde_json", "tempfile")


def build_upstream_probe(upstream, scratch, revision):
    def upstream_file(path):
        return subprocess.check_output(["git", "-C", upstream, "show", f"{revision}:{path}"])

    sources = scratch / "src"
    sources.mkdir()
    for name in ("imaging", "marks", "storage"):
        (sources / f"{name}.rs").write_bytes(upstream_file(f"src/{name}.rs"))
    (sources / "main.rs").write_bytes((ROOT / "Tests/Fixtures/check-mark-portability.rs").read_bytes())

    original_lock = upstream_file("Cargo.lock")
    (scratch / "Cargo.lock").write_bytes(original_lock)
    original_packages = tomllib.loads(original_lock.decode())["package"]
    upstream_options = tomllib.loads(upstream_file("Cargo.toml").decode())["dependencies"]
    manifest = ['[package]', 'name = "dpdf-mark-portability"', 'version = "0.0.0"',
                'edition = "2024"', 'publish = false', '', '[dependencies]']
    for name in DEPENDENCIES:
        versions = [item["version"] for item in original_packages if item["name"] == name]
        version, = versions
        options = upstream_options[name]
        properties = [f'version = "={version}"']
        if isinstance(options, dict):
            for key in ("default-features", "features"):
                if key in options:
                    properties.append(f"{key} = {json.dumps(options[key])}")
        manifest.append(f"{name} = {{ {', '.join(properties)} }}")
    (scratch / "Cargo.toml").write_text("\n".join(manifest) + "\n")
    environment = dict(os.environ, CARGO_TARGET_DIR=str(scratch / "target"), CARGO_INCREMENTAL="0")
    subprocess.run(["cargo", "build", "--quiet"], cwd=scratch, env=environment, check=True, timeout=300)

    def locked_sources(packages):
        return {(p["name"], p["version"], p["source"], p["checksum"]) for p in packages if "source" in p}

    probe_lock = tomllib.loads((scratch / "Cargo.lock").read_text())["package"]
    if not locked_sources(probe_lock) <= locked_sources(original_packages):
        raise RuntimeError("The Rust probe selected dependencies outside the upstream lockfile")
    return scratch / "target/debug/dpdf-mark-portability"


def check_fixture(binary, probe, fixture, data_directory):
    env = {key: value for key, value in os.environ.items() if not key.startswith("DPDF_SMOKE_")}
    subprocess.run([binary, "--smoke-marks", fixture], env=dict(env, DPDF_DATA_DIR=str(data_directory)),
                   check=True, timeout=45, stdout=subprocess.DEVNULL)
    library = data_directory / "marks"
    source_files = ("original", "cleaned.png", "thumbnail.png", "macos.plist")
    before = {path: path.read_bytes() for folder in library.iterdir() for name in source_files
              if (path := folder / name).is_file()}
    result = json.loads(subprocess.check_output([probe, library, fixture], timeout=30))
    imported_mode = (library / result["imported"]["id"]).stat().st_mode & 0o777
    print(f"Upstream created the new asset directory with mode {imported_mode:04o}", flush=True)
    after = {path: path.read_bytes() for path in before}
    if before != after:
        raise RuntimeError("Upstream changed an existing image or Mac opacity file when saving size")
    listed = json.loads(subprocess.check_output([binary, "--marks", "list", library], timeout=30))
    by_id = {entry["id"]: entry for entry in listed}
    updated = by_id[result["updated"]["id"]]
    imported = by_id[result["imported"]["id"]]
    if len(listed) != 3 or updated != result["updated"] or imported["cleanup"] != updated["cleanup"]:
        raise RuntimeError("macOS did not read the upstream metadata changes and the new asset")
    opacity_file = library / updated["id"] / "macos.plist"
    if plistlib.loads(opacity_file.read_bytes())["opacity"] != 0.73:
        raise RuntimeError("The Mac opacity setting was lost")
    if (library / imported["id"] / "original").read_bytes() != fixture.read_bytes():
        raise RuntimeError("The original image bytes did not survive reimport")
    print(f"PASS: Mac-created {fixture.suffix[1:].upper()} opened and resized through upstream code. "
          "macOS read the resized asset and the new upstream asset.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--upstream-git", required=True, type=Path, help="Local Git repository containing the pinned Fedora commit")
    parser.add_argument("--app", required=True, type=Path, help="Built dPDF.app bundle")
    args = parser.parse_args()
    revision = json.loads((ROOT / "docs/contract.json").read_text())["upstream_git_commit"]
    binary = args.app.resolve() / "Contents/MacOS/dPDF"
    print(f"Upstream commit {revision}; Mac executable SHA-256 {hashlib.sha256(binary.read_bytes()).hexdigest()}", flush=True)
    make_png = runpy.run_path(str(ROOT / "Tests/check-reader-cli.py"))["mark_png"]
    with tempfile.TemporaryDirectory(prefix="dpdf-mark-roundtrip-") as directory:
        scratch = Path(directory)
        probe = build_upstream_probe(args.upstream_git.resolve(), scratch, revision)
        png = scratch / "fixture.png"
        jpeg = scratch / "fixture.jpg"
        png.write_bytes(make_png(64, 48))
        subprocess.run(["sips", "-s", "format", "jpeg", png, "--out", jpeg],
                       check=True, timeout=30, stdout=subprocess.DEVNULL)
        for fixture in (png, jpeg):
            check_fixture(binary, probe, fixture, scratch / fixture.suffix[1:])


if __name__ == "__main__":
    main()
