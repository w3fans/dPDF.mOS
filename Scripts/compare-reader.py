#!/usr/bin/env python3
"""Compare two native dPDF builds on the same Mac with generated PDFs."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import platform
import runpy
import statistics
import subprocess
import tempfile
from types import SimpleNamespace


FIXTURES = Path(__file__).resolve().parents[1] / "Tests" / "Fixtures"
CASES = ("50-office", "300-office", "1000-text", "50-vector", "50-large-image", "300-mixed-geometry")
THRESHOLD_PERCENT = 10


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def check_output(output, executables):
    for binary in executables:
        if output == binary or (output.exists() and output.samefile(binary)):
            raise ValueError("--output must not identify a benchmark executable")


def publish(report, output, executables):
    check_output(output, executables)
    staging = tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=output.parent,
                                          prefix=".dpdf-comparison-", delete=False)
    staged = Path(staging.name)
    try:
        with staging:
            json.dump(report, staging, indent=2, allow_nan=False)
            staging.write("\n")
        check_output(output, executables)
        staged.replace(output)
    finally:
        staged.unlink(missing_ok=True)


def fixtures(requested_cases):
    sample_code = runpy.run_path(str(FIXTURES / "make-sample.py"))
    sample = SimpleNamespace(make_pdf=sample_code["make_pdf"], write_pdf=sample_code["write_pdf"])
    benchmark = runpy.run_path(str(FIXTURES / "benchmark-corpus.py"))
    tiles = runpy.run_path(str(FIXTURES / "tile-corpus.py"))
    generate = {
        "50-office": lambda: sample.make_pdf(50),
        "300-office": lambda: sample.make_pdf(300),
        "1000-text": lambda: sample.make_pdf(1000),
        "50-vector": lambda: benchmark["vector_fixture"](sample),
        "50-large-image": lambda: tiles["image_fixture"](sample),
        "300-mixed-geometry": lambda: benchmark["mixed_fixture"](sample),
    }
    for name in CASES:
        if requested_cases is None or name in requested_cases:
            yield name, generate[name]()


def probe(binary, source):
    result = subprocess.run([binary, "--benchmark-reader", source, "--compare-eager"],
                            capture_output=True, text=True, timeout=90)
    if result.returncode:
        raise ValueError(f"{binary.name}: {result.stderr.strip() or 'benchmark failed'}")
    data = json.loads(result.stdout)
    if data["engine"] != "pdfkit" or not data["comparison"]["geometry_matches_loaded"]:
        raise ValueError(f"{binary.name}: native page geometry comparison failed")
    if not 0 <= data["cache_bytes"] <= data["cache_budget_bytes"]:
        raise ValueError(f"{binary.name}: frame cache exceeds its budget")
    return data


def medians(runs):
    values = {key: statistics.median(run[key] for run in runs)
              for key in ("first_page_ready_ms", "cache_bytes")}
    for name in ("page_7", "last_page", "zoom"):
        values[name + "_ms"] = statistics.median(
            next(sample["render_ms"] for sample in run["samples"] if sample["name"] == name)
            for run in runs)
    return values


def compare_case(name, content, directory, executables, repeat):
    source = directory / (name + ".pdf")
    source.write_bytes(content)
    runs = {"baseline": [], "candidate": []}
    order = tuple(runs)
    for iteration in range(repeat):
        for role in order if iteration % 2 == 0 else reversed(order):
            runs[role].append(probe(executables[role], source))
            if source.read_bytes() != content:
                raise ValueError(f"{name}/{role}: benchmark changed its source PDF")

    results = {role: medians(measurements) for role, measurements in runs.items()}
    delta = {key: (results["candidate"][key] / value - 1) * 100
             for key, value in results["baseline"].items() if value > 0}
    return dict(name=name, input_sha256=digest(source), runs=runs, median=results,
                change_percent=delta, investigate=[key for key, value in delta.items() if value > THRESHOLD_PERCENT])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--repeat", type=int, default=5)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--case", action="append", choices=CASES)
    args = parser.parse_args()
    if not 3 <= args.repeat <= 10:
        parser.error("--repeat must be between 3 and 10")

    try:
        paths = {role: path.resolve(strict=True) for role, path in
                 (("baseline", args.baseline), ("candidate", args.candidate))}
        output = args.output.resolve()
        check_output(output, paths.values())
        for path in paths.values():
            if not path.is_file() or not os.access(path, os.X_OK):
                raise ValueError(f"Expected an executable file: {path}")
        identity = {role: digest(path) for role, path in paths.items()}
        report = dict(schema=1, scope="interleaved_generated_headless_ordinary_path", engine="pdfkit",
                      recorded_at=datetime.now(timezone.utc).isoformat(), platform=platform.platform(),
                      binary_sha256=identity, gui_latency=False, full_command_queue_depth=False,
                      threshold_percent=THRESHOLD_PERCENT,
                      same_executable=identity["baseline"] == identity["candidate"],
                      requested_cases=args.case, full_generated_corpus=args.case is None, cases=[])

        with tempfile.TemporaryDirectory(prefix="dpdf-reader-comparison-") as directory:
            for name, content in fixtures(args.case):
                case = compare_case(name, content, Path(directory), paths, args.repeat)
                report["cases"].append(case)
                print(json.dumps({key: case[key] for key in ("name", "change_percent", "investigate")}), flush=True)

        if any(digest(path) != identity[role] for role, path in paths.items()):
            raise ValueError("An executable changed during comparison")
        report["status"] = ("INVESTIGATE" if any(case["investigate"] for case in report["cases"])
                            else "WITHIN_PROPOSED_GUARD")
        publish(report, output, paths.values())
        print(report["status"])
    except (OSError, ValueError, RuntimeError, KeyError, TypeError, StopIteration, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"{parser.prog}: {error}\n")


if __name__ == "__main__":
    main()
