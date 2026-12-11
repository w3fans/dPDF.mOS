#!/usr/bin/env python3
"""Compare two native dPDF builds on the same Mac with generated PDFs."""

import argparse
from datetime import datetime, timezone
from decimal import Decimal
import hashlib
import json
import os
from pathlib import Path
import platform
import runpy
import statistics
import subprocess
import tempfile
import time
from types import SimpleNamespace


FIXTURES = Path(__file__).resolve().parents[1] / "Tests" / "Fixtures"
CASES = ("50-office", "300-office", "1000-text", "50-vector", "50-large-image", "300-mixed-geometry")
THRESHOLD_PERCENT = 10
BUFFER_CASE = "64-mib-padding"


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


def fixtures(requested_cases, buffer_probe=False):
    sample_code = runpy.run_path(str(FIXTURES / "make-sample.py"))
    sample = SimpleNamespace(make_pdf=sample_code["make_pdf"], write_pdf=sample_code["write_pdf"])
    benchmark = runpy.run_path(str(FIXTURES / "benchmark-corpus.py"))
    if buffer_probe:
        yield BUFFER_CASE, benchmark["buffer_fixture"](sample)
        return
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


def run_measured(command, timeout):
    with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
        with subprocess.Popen(command, stdout=stdout, stderr=stderr) as process:
            deadline = time.monotonic() + timeout
            try:
                # Read resource usage for this child only. Darwin reports ru_maxrss in bytes.
                while True:
                    pid, status, usage = os.wait4(process.pid, os.WNOHANG)
                    if pid:
                        process.returncode = os.waitstatus_to_exitcode(status)
                        break
                    if time.monotonic() >= deadline:
                        raise subprocess.TimeoutExpired(command, timeout)
                    time.sleep(0.01)
            except BaseException:
                process.kill()
                raise
        stdout.seek(0)
        stderr.seek(0)
        if process.returncode:
            error = stderr.read().decode("utf-8", errors="replace").strip()
            raise ValueError(f"{command[0].name}: {error or 'benchmark failed'}")
        if usage.ru_maxrss <= 0:
            raise ValueError(f"{command[0].name}: process peak memory is unavailable")
        return json.load(stdout), usage.ru_maxrss // 1024


def probe(binary, source, buffer_probe):
    command = [binary, "--benchmark-reader", source]
    if not buffer_probe:
        command.append("--compare-eager")
    data, peak_kib = run_measured(command, timeout=90)
    if data["engine"] != "pdfkit" or (not buffer_probe and not data["comparison"]["geometry_matches_loaded"]):
        raise ValueError(f"{binary.name}: native page geometry comparison failed")
    if data["input_bytes"] != source.stat().st_size or (buffer_probe and data["pages"] != 1):
        raise ValueError(f"{binary.name}: benchmark did not read the generated fixture")
    if not 0 <= data["cache_bytes"] <= data["cache_budget_bytes"]:
        raise ValueError(f"{binary.name}: frame cache exceeds its budget")
    data["process_peak_kib"] = peak_kib
    return data


def medians(runs, buffer_probe):
    keys = ("first_page_ready_ms", "cache_bytes", "process_peak_kib")
    if buffer_probe:
        keys += ("read_ms", "load_ms", "metadata_ms")
    values = {key: statistics.median(run[key] for run in runs) for key in keys}
    if buffer_probe:
        return values
    for name in ("page_7", "last_page", "zoom"):
        values[name + "_ms"] = statistics.median(
            next(sample["render_ms"] for sample in run["samples"] if sample["name"] == name)
            for run in runs)
    return values


def metric_changes(baseline, candidate):
    delta, investigate = {}, []
    for key, value in baseline.items():
        before, after = Decimal(str(value)), Decimal(str(candidate[key]))
        increase = (after - before) * 100
        if increase > before * THRESHOLD_PERCENT:
            investigate.append(key)
        if before > 0:
            delta[key] = float(increase / before)
    return delta, investigate


def compare_case(name, content, directory, executables, repeat, buffer_probe):
    source = directory / (name + ".pdf")
    source.write_bytes(content)
    input_hash = digest(source)
    runs = {"baseline": [], "candidate": []}
    order = tuple(runs)
    for iteration in range(repeat):
        for role in order if iteration % 2 == 0 else reversed(order):
            runs[role].append(probe(executables[role], source, buffer_probe))
            if digest(source) != input_hash:
                raise ValueError(f"{name}/{role}: benchmark changed its source PDF")

    results = {role: medians(measurements, buffer_probe) for role, measurements in runs.items()}
    delta, investigate = metric_changes(results["baseline"], results["candidate"])
    return dict(name=name, input_sha256=input_hash, input_bytes=len(content), runs=runs, median=results,
                change_percent=delta, investigate=investigate)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--repeat", type=int)
    parser.add_argument("--output", type=Path, required=True)
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--case", action="append", choices=CASES)
    selection.add_argument("--buffer-probe", action="store_true", help="compare peak memory on Fedora's padded 64 MiB PDF")
    args = parser.parse_args()
    if platform.system() != "Darwin":
        parser.error("this PDFKit diagnostic requires macOS")
    minimum, maximum, default = (1, 5, 3) if args.buffer_probe else (3, 10, 5)
    repeat = args.repeat if args.repeat is not None else default
    if not minimum <= repeat <= maximum:
        parser.error(f"--repeat must be between {minimum} and {maximum}")

    try:
        paths = {role: path.resolve(strict=True) for role, path in
                 (("baseline", args.baseline), ("candidate", args.candidate))}
        output = args.output.resolve()
        check_output(output, paths.values())
        for path in paths.values():
            if not path.is_file() or not os.access(path, os.X_OK):
                raise ValueError(f"Expected an executable file: {path}")
        identity = {role: digest(path) for role, path in paths.items()}
        scope = ("generated_64_MiB_padding_reader_buffer_probe" if args.buffer_probe
                 else "interleaved_generated_headless_ordinary_path")
        report = dict(schema=1, scope=scope, engine="pdfkit",
                      recorded_at=datetime.now(timezone.utc).isoformat(), platform=platform.platform(),
                      binary_sha256=identity, gui_latency=False, full_command_queue_depth=False,
                      threshold_percent=THRESHOLD_PERCENT,
                      peak_memory_source="Darwin wait4 ru_maxrss, converted from bytes to KiB",
                      same_executable=identity["baseline"] == identity["candidate"],
                      requested_cases=args.case, full_generated_corpus=args.case is None and not args.buffer_probe, cases=[])

        with tempfile.TemporaryDirectory(prefix="dpdf-reader-comparison-") as directory:
            for name, content in fixtures(args.case, args.buffer_probe):
                case = compare_case(name, content, Path(directory), paths, repeat, args.buffer_probe)
                report["cases"].append(case)
                print(json.dumps({key: case[key] for key in ("name", "change_percent", "investigate")}), flush=True)

        if any(digest(path) != identity[role] for role, path in paths.items()):
            raise ValueError("An executable changed during comparison")
        if args.buffer_probe:
            before, after = (report["cases"][0]["median"][role]["process_peak_kib"] for role in paths)
            report["median_peak_reduction_kib"] = before - after
            report["median_peak_reduction_percent"] = (before - after) * 100 / before
        report["status"] = ("INVESTIGATE" if any(case["investigate"] for case in report["cases"])
                            else "WITHIN_PROPOSED_GUARD")
        publish(report, output, paths.values())
        print(report["status"])
    except (OSError, ValueError, RuntimeError, KeyError, TypeError, StopIteration, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"{parser.prog}: {error}\n")


if __name__ == "__main__":
    main()
