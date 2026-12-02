#!/usr/bin/env python3
"""Check the headless interface of the assembled local Mac app."""

import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import shutil
import subprocess
import sys
import tempfile


def main():
    bundle = Path(sys.argv[1]).resolve()
    binary = bundle / "Contents/MacOS/dPDF"
    plist = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    version = f"{plist['CFBundleShortVersionString']}-m{plist['CFBundleVersion']}"
    fixtures = Path(__file__).with_name("Fixtures")
    sample = runpy.run_path(str(fixtures / "make-sample.py"))
    make_pdf = sample["make_pdf"]

    def invoke(*args, check=True):
        return subprocess.run([binary, *args], text=True, capture_output=True,
                              check=check, timeout=30)

    assert f"dPDF {version} " in invoke("--version").stdout
    assert "--render-page" in invoke("--help").stdout
    subprocess.run([sys.executable, fixtures / "check-reader.py", "--binary", binary],
                   env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"), check=True)

    with tempfile.TemporaryDirectory(prefix="dpdf-mac-cli-") as directory:
        root = Path(directory)
        source = root / "rotated.pdf"
        original = make_pdf(3, 90, True)
        source.write_bytes(original)
        report = invoke("--probe-page", source, "2").stdout
        assert re.fullmatch(r"pages=3 first_frame=1000x\d+ text_chars=[1-9]\d* open_ms=\d+ "
                            r"first_frame_ms=\d+ rgba_checksum=[a-f0-9]{16}\n", report), report
        assert invoke("--probe", source).stdout.startswith("pages=3 first_frame=1000x")
        output = root / "page.ppm"
        invoke("--render-page", source, "2", output, "240")
        rendered = output.read_bytes()
        magic, size, maximum, pixels = rendered.split(b"\n", 3)
        width, height = map(int, size.split())
        assert magic == b"P6" and maximum == b"255"
        assert width == 240 and 0 < height < width
        assert len(pixels) == width * height * 3
        assert min(pixels) < 50 and max(pixels) == 255, "Expected dark marks on white paper"
        assert invoke("--render-page", source, "20", output, check=False).returncode != 0
        assert output.read_bytes() == rendered

        alias = root / "alias.ppm"
        os.link(source, alias)
        assert invoke("--render-page", source, "1", alias, check=False).returncode != 0
        assert alias.read_bytes() == source.read_bytes() == original
    print("PASS: packaged version, crop/rotation rendering, bad pages and source-alias protection")
    qpdf = os.getenv("DPDF_TEST_QPDF") or os.getenv("DPDF_QPDF_BINARY") or shutil.which("qpdf")
    if qpdf:
        check_assembly(binary, make_pdf, sample["write_pdf"], Path(qpdf).resolve())
    else:
        print("SKIP: command-line assembly checks require qpdf")



def check_assembly(binary, make_pdf, write_pdf, qpdf):
    environment = dict(os.environ, DPDF_QPDF_BINARY=str(qpdf))

    def call(command, *args, check=True):
        return subprocess.run([command, *args], env=environment, capture_output=True,
                              check=check, timeout=60)

    def structure(path):
        return json.loads(call(qpdf, "--json", "--json-stream-data=inline", "--decode-level=none", path).stdout)

    def streams(document):
        objects = document["qpdf"][1]
        return [[objects["obj:" + reference]["stream"]["data"] for reference in page["contents"]]
                for page in document["pages"]]

    with tempfile.TemporaryDirectory(prefix="dpdf-mac-assemble-") as directory:
        root = Path(directory)
        primary = root / "source contract.pdf"
        donor = root / "donor without an extension"
        primary.write_bytes(make_pdf(10))
        donor.write_bytes(make_pdf(2, title="Replacement"))
        sources = {path: path.read_bytes() for path in (primary, donor)}
        original = streams(structure(primary))
        inserted = streams(structure(donor))
        for operation, pages, donor_pages, donors, expected in (
            ("replace", "10-10", "2", [donor], [*original[:9], inserted[1]]),
            ("insert", "11", "2,1,2", [donor], [*original, inserted[1], inserted[0], inserted[1]]),
            ("merge", "", "2-2", [donor, donor], [*original, inserted[1], inserted[1]]),
            ("extract", "3,1,3", "", [], [original[2], original[0], original[2]]),
            ("remove", "2,4-5", "", [], [*original[:1], original[2], *original[5:]]),
            ("reorder", "10,1-9", "", [], [original[9], *original[:9]]),
            ("rotate-right", "2", "", [], original),
            ("rotate-left", "2", "", [], original),
        ):
            output = root / (operation + " result.pdf")
            result = call(binary, "--assemble", operation, primary, output, pages, donor_pages, *donors)
            assert result.stdout.decode().strip() == f"saved_pages={len(expected)} output={output}"
            call(qpdf, "--check", output)
            exported = structure(output)
            assert streams(exported) == expected, operation
            if operation == "replace":
                assert [item["destpageposfrom1"] for item in exported["outlines"]] == list(range(1, 11))
                for number in ("1", "9"):
                    before = call(binary, "--probe-page", primary, number).stdout.split(b"rgba_checksum=")[1]
                    after = call(binary, "--probe-page", output, number).stdout.split(b"rgba_checksum=")[1]
                    assert before == after
            elif operation == "extract":
                assert not exported["outlines"]
            elif operation.startswith("rotate-"):
                page = exported["pages"][1]["object"]
                assert exported["qpdf"][1]["obj:" + page]["value"]["/Rotate"] == (
                    90 if operation == "rotate-right" else 270
                )

        target = root / "existing.pdf"
        target.write_bytes(b"previous output")
        for operation, pages, donor_pages, donors in (
            ("replace", "1-2", "1", [donor]),
            ("replace", "2", "1,2", [donor]),
            ("rotate-right", "1", "", [donor]),
            ("extract", "0", "", []),
            ("remove", "", "", []),
        ):
            rejected = call(binary, "--assemble", operation, primary, target, pages, donor_pages, *donors, check=False)
            assert rejected.returncode != 0
            assert target.read_bytes() == b"previous output"
        malformed = root / "unsupported bookmark.pdf"
        bookmark_pdf = write_pdf([
            b"<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R >>",
            b"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << >> /Contents 4 0 R >>",
            b"<< /Length 0 >>\nstream\nendstream",
            b"<< /Type /Outlines /Count 1 /First 6 0 R /Last 6 0 R >>",
            b"<< /Title (Destination) /Parent 5 0 R /Dest [3 0 R /XYZ (bad coordinate) null 1] >>",
        ])
        malformed.write_bytes(bookmark_pdf)
        rejected = call(binary, "--assemble", "replace", malformed, target, "1", "1", donor, check=False)
        assert rejected.returncode != 0 and b"bookmark coordinate" in rejected.stderr.lower()
        assert target.read_bytes() == b"previous output" and malformed.read_bytes() == bookmark_pdf
        alias = root / "donor alias.pdf"
        os.link(donor, alias)
        rejected = call(binary, "--assemble", "replace", primary, alias, "10", "1", donor, check=False)
        assert rejected.returncode != 0
        assert alias.read_bytes() == sources[donor]
        assert all(path.read_bytes() == snapshot for path, snapshot in sources.items())
    print("PASS: all eight assembly operations, exact page streams, bookmarks, and source protection")


if __name__ == "__main__":
    main()
