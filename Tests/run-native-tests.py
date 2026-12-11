#!/usr/bin/env python3
"""Run every Swift-discovered XCTest in fresh processes on the current Mac."""

import argparse
from pathlib import Path
import re
import subprocess


ISOLATED_TESTS = (
    "DPDFTests.ReaderTests/testNativeFileDialogsCanCancelWithoutChangingOpenDocument",
    "DPDFTests.ReaderTests/testNativeLargeFileDropPreservesTabOrderAndExistingControls",
)
STARTED = re.compile(r"^Test Case '-\[(\S+) (\S+)\]' started\.$", re.MULTILINE)


def run_tests(bundle, names):
    command = ["xcrun", "xctest", "-XCTest", ",".join(names), bundle]
    try:
        result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=300)
    except subprocess.TimeoutExpired as error:
        if error.stdout:
            print(error.stdout.decode(errors="replace"), end="", flush=True)
        raise
    print(result.stdout, end="", flush=True)
    result.check_returncode()
    observed = [f"{suite}/{method}" for suite, method in STARTED.findall(result.stdout)]
    if sorted(observed) != sorted(names):
        raise SystemExit(f"XCTest executed {observed}; expected {names}")


def find_bundle(products):
    bundles = sorted(path for path in products.glob("*.xctest")
                     if (path / "Contents" / "MacOS" / path.stem).is_file())
    if len(bundles) != 1:
        raise SystemExit(f"Expected one XCTest bundle in {products}. Found {bundles}.")
    return bundles[0]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("configuration", choices=("debug", "release"))
    configuration = ["--configuration", parser.parse_args().configuration]
    listing = subprocess.check_output(["swift", "test", "list", *configuration], text=True, timeout=600)
    names = sorted(line for line in listing.splitlines() if line)
    test_count = len(names)
    if test_count != len(set(names)) or not set(ISOLATED_TESTS).issubset(names):
        raise SystemExit("Swift did not discover the expected native XCTest cases.")
    products = subprocess.check_output(["swift", "build", *configuration, "--show-bin-path"], text=True).strip()
    bundle = find_bundle(Path(products))

    # AppKit's file-dialog service and the 180-document workload need fresh processes.
    for name in ISOLATED_TESTS:
        run_tests(bundle, [name])
        names.remove(name)
    for start in range(0, len(names), 13):
        run_tests(bundle, names[start:start + 13])
    print(f"Native XCTest ran all {test_count} discovered cases across isolated test processes.", flush=True)


if __name__ == "__main__":
    main()
