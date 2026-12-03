#!/usr/bin/env python3
"""Verify native PDFKit tiles against full-page renders of the shared Fedora corpus."""

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile


WIDTH = 3600
HEIGHT = 2400
RASTER_LIMIT = WIDTH * HEIGHT // 500
sys.dont_write_bytecode = True


def load_fixture(name, filename):
    location = Path(__file__).resolve().parent / "Fixtures" / filename
    spec = importlib.util.spec_from_file_location(name, location)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def verify_form_reference(path):
    magic, size, maximum, rgb = path.read_bytes().split(b"\n", 3)
    assert (magic, size, maximum) == (b"P6", b"3600 2400", b"255")
    assert len(rgb) == WIDTH * HEIGHT * 3
    field = b"".join(
        rgb[(row * WIDTH + 480) * 3:(row * WIDTH + 2520) * 3]
        for row in range(720, 1080)
    )
    pixels = list(zip(field[0::3], field[1::3], field[2::3]))
    assert sum(g > 180 and r > 150 and b < 130 for r, g, b in pixels) > 10_000, "Form background absent"
    assert sum(max(pixel) < 80 for pixel in pixels) > 500, "Form value absent"


def verify_device_rotation(binary, fixture, root):
    width, height = 144, 96

    def frame(w, h, turn):
        output = root / f"rotation-{turn}.ppm"
        subprocess.run([binary, "--check-render-tiles", fixture, "1", str(w), str(h), str(turn), output],
                       capture_output=True, check=True, timeout=30)
        magic, size, maximum, rgb = output.read_bytes().split(b"\n", 3)
        assert (magic, size, maximum) == (b"P6", f"{w} {h}".encode(), b"255")
        return rgb

    original = frame(width, height, 0)
    assert len(set(original)) > 1, "Rotation fixture must paint visible marks"
    for turn in (1, 2, 3):
        w, h = (height, width) if turn % 2 else (width, height)
        source_coordinates = (
            lambda x, y: (y, height - 1 - x),
            lambda x, y: (width - 1 - x, height - 1 - y),
            lambda x, y: (width - 1 - y, x),
        )[turn - 1]
        expected = bytearray()
        for y in range(h):
            for x in range(w):
                sx, sy = source_coordinates(x, y)
                offset = 3 * (sy * width + sx)
                expected.extend(original[offset:offset + 3])
        assert frame(w, h, turn) == expected, f"Incorrect device rotation {turn}"


def verify_comparison(name, turn, result, comparison):
    changed = comparison["changed_pixels"]
    controls = comparison["native_origin_controls"]
    assert comparison["engine"] == "pdfkit" and comparison["forms_enabled"] is True
    assert (comparison["width"], comparison["height"], comparison["rotation"]) == (WIDTH, HEIGHT, turn)
    assert [control["offset"] for control in controls] == ([1, 127, 509] if changed else [])
    if changed:
        assert result.returncode == 1 and "Detail tiles differ from the native full-page reference" in result.stderr
    else:
        assert result.returncode == 0, result.stderr

    # Keep the shared edge-rounding bound and the exact comparison for scan fixtures.
    assert comparison["alpha_changed_pixels"] == 0 and comparison["non_edge_changed_pixels"] == 0
    assert comparison["unexplained_pixels"] == 0 and comparison["within_native_raster_tolerance"] is True
    assert comparison["native_raster_limit_pixels"] == RASTER_LIMIT and changed <= RASTER_LIMIT
    if name in ("large-image", "jpeg-image"):
        assert changed == 0, "Scan tiles differ from the full-page reference"
    assert 0 < comparison["peak_tile_bytes"] <= 512 * 512 * 4 and comparison["tiles"] > 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    binary = args.binary.resolve()
    sample = load_fixture("tile_sample", "make-sample.py")
    corpus = load_fixture("tile_corpus", "tile-corpus.py")
    contract = json.loads((Path(__file__).resolve().parents[1] / "docs" / "contract.json").read_text())
    report = {
        "schema": 1,
        "scope": "bounded_native_tile_comparison",
        "engine": "pdfkit",
        "binary_sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
        "upstream_commit": contract["upstream_git_commit"],
        "contract_revision": contract["revision"],
        "status": "failed",
        "cases": [],
    }
    try:
        with tempfile.TemporaryDirectory(prefix="dpdf-native-render-tiles-") as directory:
            root = Path(directory)
            for name, content in corpus.cases(sample):
                path = root / (name + ".pdf")
                path.write_bytes(content)
                digest = hashlib.sha256(content).hexdigest()
                for turn in range(4):
                    case = {"name": name, "turn": turn, "input_sha256": digest, "status": "failed"}
                    report["cases"].append(case)
                    command = [binary, "--check-render-tiles", path, "1", str(WIDTH), str(HEIGHT), str(turn)]
                    reference = root / "form-reference.ppm" if name == "form-annotation" and turn == 0 else None
                    if reference is not None:
                        command.append(reference)
                    result = subprocess.run(command, capture_output=True, text=True, timeout=90)
                    case["strict_exit_code"] = result.returncode
                    case["stderr"] = result.stderr
                    comparison = json.loads(result.stdout)
                    case["comparison"] = comparison
                    verify_comparison(name, turn, result, comparison)
                    if reference is not None:
                        verify_form_reference(reference)
                        verify_device_rotation(binary, path, root)
                    assert hashlib.sha256(path.read_bytes()).hexdigest() == digest, "Raster check changed its input"
                    case["status"] = "passed"

            # Refuse to allocate an unbounded page even for an otherwise valid document.
            invalid = subprocess.run([binary, "--check-render-tiles", path, "1", "999999", str(HEIGHT), "0"],
                                     capture_output=True, text=True, timeout=20)
            assert invalid.returncode != 0 and "diagnostic budget" in invalid.stderr
        assert len(report["cases"]) == 76
        report["status"] = "passed"
    finally:
        args.report.write_text(json.dumps(report, indent=2) + "\n")

    exact = sum(case["comparison"]["changed_pixels"] == 0 for case in report["cases"])
    print(f"PASS: {len(report['cases'])} native tile comparisons, {exact} pixel-exact, with visible form appearance and value")


if __name__ == "__main__":
    main()
