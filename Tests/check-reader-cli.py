#!/usr/bin/env python3
"""Check the command-line interface of the assembled local Mac app."""

import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import re
import runpy
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib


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
    check_benchmark(binary, make_pdf)
    check_paired_benchmark(binary)
    check_tiles(binary, make_pdf)
    check_reader_ui(binary, make_pdf)
    check_reader_modes(binary, make_pdf)
    check_about(binary)
    check_marks(binary)
    check_mark_studio(binary)
    check_native_print(binary, make_pdf, sample["make_physical_unit_pdf"])
    check_printer_discovery(binary, make_pdf)
    qpdf = os.getenv("DPDF_TEST_QPDF") or os.getenv("DPDF_QPDF_BINARY") or shutil.which("qpdf")
    if qpdf:
        check_password_smoke(binary, make_pdf, Path(qpdf).resolve())
        check_recovery_smoke(binary, make_pdf, Path(qpdf).resolve())
        check_review_smoke(binary, make_pdf, Path(qpdf).resolve())
        check_physical_reader(binary, sample["write_pdf"], Path(qpdf).resolve(), make_pdf)
        check_export_cancellation(binary, make_pdf, Path(qpdf).resolve())
        check_reviewed_print_cancellation(binary, make_pdf, Path(qpdf).resolve())
        check_assembly(binary, make_pdf, sample["write_pdf"], Path(qpdf).resolve())
        check_overlay(binary, make_pdf, sample["write_pdf"], Path(qpdf).resolve())
        check_overlay_matrix(binary, make_pdf, Path(qpdf).resolve())
        check_review(binary, make_pdf, Path(qpdf).resolve())
        block_check = [sys.executable, Path(__file__).with_name("check-block-probe.py"),
                       "--binary", binary, "--qpdf", Path(qpdf).resolve(),
                       "--output", bundle.parent / "block-probe-report.json"]
        if shutil.which("pdftoppm") and shutil.which("pdftotext"):
            block_check.append("--poppler")
        subprocess.run(block_check, check=True)
    else:
        print("SKIP: command-line assembly, overlay, and review export checks require qpdf")



def check_reader_ui(binary, make_pdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-ui-") as directory:
        root = Path(directory)
        input_pdf = root / "sample contract.pdf"
        original = make_pdf(50, cropped=True)
        input_pdf.write_bytes(original)
        args = [binary, "--smoke-ui", input_pdf]
        result = subprocess.run(args, text=True, capture_output=True, timeout=30)
        assert result.returncode == 0, (result.stdout, result.stderr)
        for marker in (
            "first page and thumbnails ready; pages=50 bookmarks=50",
            "native text-region drag and Select All extract expected text",
            "search found 100 occurrences",
            "native tab switching and continuous navigation ready",
            "page entry reached the last page (clamped) and page 1",
            "Save As after view changes wrote byte-identical PDF",
            "invalid Save As destinations refused; open documents and earlier copy intact",
            "Share, Finder and Copy File Path selected the expected files; missing and unsaved files refused",
            "invalid/out-of-bounds print ranges refused without submitting a job",
            "macOS print dialog opened and cancelled without a print job",
        ):
            assert marker in result.stdout, result.stdout
        assert result.stdout.splitlines()[-1] == "smoke: complete", result.stdout
        assert input_pdf.read_bytes() == original
        result = subprocess.run(args, text=True, capture_output=True, timeout=10,
                                env=dict(os.environ, DPDF_SMOKE_CLIPBOARD="1"))
        assert result.returncode == 1 and "Unsupported macOS smoke options" in result.stderr
        assert "smoke: complete" not in result.stdout
        bad_fixture = root / "ordinary document.pdf"
        bad_fixture.write_bytes(make_pdf(1))
        invalid = subprocess.run([binary, "--smoke-ui", bad_fixture], text=True, capture_output=True, timeout=10)
        assert invalid.returncode == 1 and "at least two pages" in invalid.stderr
    print("PASS: native reader UI selection, Find, tabs, view changes and byte-identical Save As")


def check_reader_modes(binary, make_pdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-reader-modes-") as directory:
        root = Path(directory)
        fixture = root / "sample contract.pdf"
        original = make_pdf(50, cropped=True)
        fixture.write_bytes(original)
        args = [binary, "--smoke-ui", fixture]
        base = {key: value for key, value in os.environ.items() if not key.startswith("DPDF_SMOKE_")}
        snapshot = root / "tabs.ppm"
        tabs = subprocess.run(args, text=True, capture_output=True, timeout=30,
                              env=dict(base, DPDF_SMOKE_TABS="1", DPDF_SMOKE_TAB_SNAPSHOT=str(snapshot)))
        assert tabs.returncode == 0, (tabs.stdout, tabs.stderr)
        assert tabs.stdout.splitlines()[-1] == "tabs: complete" and snapshot.read_bytes().startswith(b"P6\n")
        viewport = subprocess.run(args, text=True, capture_output=True, timeout=90,
                                  env=dict(base, DPDF_SMOKE_VIEWPORT="1"))
        assert viewport.returncode == 0, (viewport.stdout, viewport.stderr)
        assert viewport.stdout.count("retained the reading point") == 24
        assert viewport.stdout.splitlines()[-1] == "viewport: complete"
        assert fixture.read_bytes() == original
    print("PASS: native tabs and twelve viewport configurations with both scrollbar styles")


def check_paired_benchmark(binary):
    comparator = Path(__file__).resolve().parents[1] / "Scripts" / "compare-reader.py"
    changes = runpy.run_path(str(comparator))["metric_changes"]
    delta, flagged = changes({"boundary": 100, "slower": 0.1, "zero": 0, "idle": 0},
                             {"boundary": 110, "slower": 0.111, "zero": 1, "idle": 0})
    assert delta == {"boundary": 10.0, "slower": 11.0} and flagged == ["slower", "zero"]

    with tempfile.TemporaryDirectory(prefix="dpdf-mac-paired-benchmark-") as directory:
        root = Path(directory)
        baseline = shutil.copy2(binary, root / "baseline")
        candidate = shutil.copy2(binary, root / "candidate")
        binary_bytes = binary.read_bytes()
        checksum = hashlib.sha256(binary_bytes).hexdigest()

        def compare(output, candidate_binary=candidate, check=True, buffer_probe=False):
            workload = (["--buffer-probe", "--repeat", "1"] if buffer_probe else
                        ["--repeat", "3", "--case", "50-office", "--case", "300-mixed-geometry"])
            return subprocess.run([sys.executable, comparator, "--baseline", baseline,
                                   "--candidate", candidate_binary, *workload, "--output", output],
                                  text=True, capture_output=True, check=check, timeout=90)

        hard_link = root / "hardlink"
        os.link(baseline, hard_link)
        symbolic_link = root / "symlink"
        symbolic_link.symlink_to(candidate)
        for alias in (baseline, candidate, hard_link, symbolic_link):
            result = compare(alias, check=False)
            assert result.returncode != 0 and "must not identify a benchmark executable" in result.stderr
            assert alias.read_bytes() == binary_bytes
        assert symbolic_link.is_symlink() and hard_link.samefile(baseline)

        report_path = root / "report.json"
        report_path.write_bytes(b"Previous report")
        assert compare(report_path, Path("/usr/bin/false"), check=False).returncode != 0
        assert report_path.read_bytes() == b"Previous report"
        compare(report_path)
        report = json.loads(report_path.read_text())
        assert report["engine"] == "pdfkit" and report["same_executable"]
        assert report["binary_sha256"] == {"baseline": checksum, "candidate": checksum}
        assert [case["name"] for case in report["cases"]] == ["50-office", "300-mixed-geometry"]
        assert not report["full_generated_corpus"] and not report["gui_latency"]
        assert report["status"] in ("INVESTIGATE", "WITHIN_PROPOSED_GUARD")
        for case, page_count in zip(report["cases"], (50, 300)):
            for role in ("baseline", "candidate"):
                assert len(case["runs"][role]) == 3
                assert all(run["pages"] == page_count and run["comparison"]["geometry_matches_loaded"]
                           and run["process_peak_kib"] > 0
                           for run in case["runs"][role])

        assert compare(symbolic_link, check=False, buffer_probe=True).returncode != 0
        compare(report_path, buffer_probe=True)
        report = json.loads(report_path.read_text())
        assert report["scope"] == "generated_64_MiB_padding_reader_buffer_probe"
        assert report["binary_sha256"] == {"baseline": checksum, "candidate": checksum}
        case, = report["cases"]
        assert case["name"] == "64-mib-padding" and case["input_bytes"] > 64 * 1024 * 1024
        for role in ("baseline", "candidate"):
            result, = case["runs"][role]
            assert result["pages"] == 1 and result["input_bytes"] == case["input_bytes"]
            assert result["comparison"] is None
            assert result["process_peak_kib"] > 0
            assert case["median"][role]["process_peak_kib"] == result["process_peak_kib"]
        baseline_peak = case["median"]["baseline"]["process_peak_kib"]
        candidate_peak = case["median"]["candidate"]["process_peak_kib"]
        assert report["median_peak_reduction_kib"] == baseline_peak - candidate_peak
        assert baseline.read_bytes() == candidate.read_bytes() == binary_bytes
        assert not list(root.glob(".dpdf-comparison-*"))
    print("PASS: paired reader comparison, per-process peak memory, padded PDF and executable alias protection")


def check_password_smoke(binary, make_pdf, qpdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-password-") as directory:
        root = Path(directory)
        plain = root / "plain sample.pdf"
        plain.write_bytes(make_pdf(8, cropped=True))
        mark = root / "generated stamp.png"
        mark.write_bytes(mark_png())
        base = {key: value for key, value in os.environ.items() if not key.startswith("DPDF_SMOKE_")}
        base["DPDF_QPDF_BINARY"] = str(qpdf)

        def qcheck(*args, check=True):
            return subprocess.run([qpdf, *args], capture_output=True, timeout=15, check=check)

        def raw_page_streams(pdf):
            manifest = json.loads(qcheck("--json", "--json-key=pages", pdf).stdout)
            return [tuple(qcheck("--show-object=" + ",".join(ref.split()[:2]), "--raw-stream-data", pdf).stdout
                          for ref in page["contents"]) for page in manifest["pages"]]

        def encrypted(name, password, bits):
            output = root / name
            job = root / "synthetic job.json"
            job.write_text(json.dumps({
                "inputFile": str(plain), "outputFile": str(output),
                "encrypt": {"userPassword": password, "ownerPassword": "owner " + password,
                            f"{bits}bit": {"useAes": "y"} if bits == 128 else {}},
            }))
            job.chmod(0o600)
            try:
                qcheck("--job-json-file=" + str(job))
            finally:
                job.unlink()
            return output

        for label, bits, password in (("128", 128, "synthetic AES128"),
                                      ("256", 256, "  long \"$` fixture  "),
                                      ("Unicode 256", 256, "  Žig čšž \"$` fixture  ")):
            source = encrypted(f"locked {label}.pdf", password, bits)
            original = source.read_bytes()
            copy = root / f"locked {label} copy.pdf"
            edited = root / f"edited {label}.pdf"
            extracted = root / f"extracted {label}.pdf"
            snapshot = root / f"prompt {label}.ppm"
            env = dict(base, DPDF_SMOKE_PASSWORD_VALUE=password,
                       DPDF_SMOKE_PASSWORD_COPY=str(copy), DPDF_SMOKE_PASSWORD_EDITED_OUTPUT=str(edited),
                       DPDF_SMOKE_PLACEMENT_IMAGE=str(mark))

            def invoke(mode, **extra):
                result = subprocess.run([binary, "--smoke-ui", source], text=True, capture_output=True, timeout=35,
                                        env=dict(env, DPDF_SMOKE_PASSWORD=mode) | extra)
                assert password not in result.stdout + result.stderr
                assert result.returncode == 0, (result.stdout, result.stderr)
                assert source.read_bytes() == original
                return result.stdout

            log = invoke("unlock", DPDF_SMOKE_PASSWORD_SNAPSHOT=str(snapshot),
                         DPDF_SMOKE_PASSWORD_PAGES_OUTPUT=str(extracted))
            assert "incorrect-password retry succeeded" in log and "retains the printable stamp" in log
            assert "invalid page range corrected before confirmation and ordered extraction" in log
            assert "retry retained the range after refusal to overwrite the encrypted source" in log
            assert source.read_bytes() == copy.read_bytes()
            assert qcheck("--requires-password", copy, check=False).returncode == 0
            assert qcheck("--is-encrypted", edited, check=False).returncode == 2
            assert qcheck("--show-npages", edited).stdout.strip() == b"8"
            qcheck("--check", edited)
            qcheck("--check", extracted)
            assert qcheck("--is-encrypted", extracted, check=False).returncode == 2
            secret = root / "synthetic password input"
            decrypted = root / f"decrypted fixture {label}.pdf"
            secret.touch(mode=0o600)
            try:
                secret.write_text(password + "\n", encoding="utf-8")
                qcheck("--password-file=" + str(secret), "--decrypt", "--stream-data=preserve", source, decrypted)
            finally:
                secret.unlink()
            streams = raw_page_streams(decrypted)
            assert raw_page_streams(extracted) == [streams[7], streams[0], streams[7]]
            assert snapshot.read_bytes().startswith(b"P6\n")
            assert "Escape cancelled opening" in invoke("cancel")
            second = encrypted(f"queued {label}.pdf", password, bits)
            second_bytes = second.read_bytes()
            assert "queued prompts retained in-progress text" in invoke("queue", DPDF_SMOKE_PASSWORD_SECOND=str(second))
            assert second.read_bytes() == second_bytes
    print("PASS: native password retry, queued open, encrypted copy, confirmed stamp and protected page extraction")


def check_recovery_smoke(binary, make_pdf, qpdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-recovery-") as directory:
        root = Path(directory)
        stamp = root / "generated stamp.png"
        stamp.write_bytes(mark_png())
        original = make_pdf(50, cropped=True)
        base = {key: value for key, value in os.environ.items() if not key.startswith("DPDF_SMOKE_")}
        base["DPDF_QPDF_BINARY"] = str(qpdf)

        for scenario in ("changed", "missing", "discard", "clear", "protected"):
            case = root / scenario
            case.mkdir()
            source = case / "contract.pdf"
            data = case / "data"
            store = data / "recovery"
            output = case / "recovered.pdf"
            env = dict(base, DPDF_DATA_DIR=str(data), DPDF_SMOKE_PLACEMENT_IMAGE=str(stamp),
                       DPDF_SMOKE_RECOVERY_OUTPUT=str(output))
            if scenario == "protected":
                plain = case / "plain.pdf"
                plain.write_bytes(original)
                password = "  Žig recovery fixture  "
                job = case / "encrypted fixture.json"
                job.write_text(json.dumps({
                    "inputFile": str(plain), "outputFile": str(source),
                    "encrypt": {"userPassword": password, "ownerPassword": "owner " + password, "256bit": {}},
                }))
                job.chmod(0o600)
                subprocess.run([qpdf, "--job-json-file=" + str(job)], capture_output=True, check=True, timeout=15)
                job.unlink()
                env["DPDF_SMOKE_PASSWORD"] = "unlock"
                env["DPDF_SMOKE_PASSWORD_VALUE"] = password
            else:
                source.write_bytes(original)

            def invoke(phase):
                result = subprocess.run([binary, "--smoke-ui", source], text=True, capture_output=True, timeout=35,
                                        env=dict(env, DPDF_SMOKE_RECOVERY=phase))
                assert result.returncode == 0, (result.stdout, result.stderr)
                return result.stdout

            assert "durable checkpoint written" in invoke("write")
            checkpoint, = store.glob("*.draft")
            if scenario == "protected":
                archive = checkpoint.read_bytes()
                assert password.encode() not in archive
                assert source.read_bytes() in archive
            if scenario == "changed":
                source.write_bytes(make_pdf(3))
            if scenario == "missing":
                source.unlink()
            before = source.read_bytes() if source.exists() else None
            future = store / "00000000-0000-0000-0000-000000000001.draft"
            future.write_bytes(b"Unsupported future recovery file")
            if scenario == "clear":
                snapshot = case / "delete-confirmation.ppm"
                env["DPDF_SMOKE_SNAPSHOT"] = str(snapshot)
                assert "delete-all removed them while off and on" in invoke("clear")
                assert not future.exists() and snapshot.read_bytes().startswith(b"P6\n")
            elif scenario == "discard":
                assert "explicit discard removed" in invoke("discard")
            else:
                assert "saved recovered copy and retired its checkpoint" in invoke("read")
                subprocess.run([qpdf, "--check", output], capture_output=True, check=True, timeout=15)
                pages = subprocess.check_output([qpdf, "--show-npages", output], timeout=15)
                assert pages.strip() == b"50"
            assert not checkpoint.exists()
            if scenario != "clear":
                assert future.read_bytes() == b"Unsupported future recovery file"
            assert (source.read_bytes() if source.exists() else None) == before
    print("PASS: cross-process recovery, changed or missing source, discard, clear and Unicode-protected drafts")


def check_review_smoke(binary, make_pdf, qpdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-review-ui-") as directory:
        root = Path(directory)
        mark = root / "generated signature.png"
        mark.write_bytes(mark_png())
        base = {key: value for key, value in os.environ.items() if not key.startswith("DPDF_SMOKE_")}
        base["DPDF_QPDF_BINARY"] = str(qpdf)

        def qcheck(*args):
            return subprocess.check_output([qpdf, *args], timeout=20)

        def run(source, output, mode, **options):
            environment = dict(base, DPDF_DATA_DIR=str(source.parent / "data"),
                               DPDF_SMOKE_REVIEW=mode, DPDF_SMOKE_REVIEW_OUTPUT=str(output),
                               DPDF_SMOKE_PLACEMENT_IMAGE=str(mark)) | options
            result = subprocess.run([binary, "--smoke-ui", source], text=True, capture_output=True,
                                    env=environment, timeout=50)
            assert result.returncode == 0, (result.stdout, result.stderr)
            return result.stdout

        for scenario, write, read in (("edit", None, "edit"), ("mixed", "write", "read"),
                                      ("remarks", "write-notes", "read-notes")):
            case = root / scenario
            case.mkdir()
            source = case / "review sample.pdf"
            source.write_bytes(make_pdf(50, cropped=True))
            output = case / "reviewed.pdf"
            if write:
                report = run(source, output, write, DPDF_SMOKE_RECOVERY="review")
                assert "mixed checkpoint durable" in report and "remark Undo/Redo restored" in report
                assert len(list((case / "data" / "recovery").glob("*.draft"))) == 1
                source.write_bytes(make_pdf(3))
            before = source.read_bytes()
            snapshot = case / "review.ppm"
            report = run(source, output, read, DPDF_SMOKE_REVIEW_SNAPSHOT=str(snapshot))
            assert "clean copy, failed retry, older-export guard, mixed save/reopen" in report
            assert snapshot.read_bytes().startswith(b"P6\n")
            qcheck("--check", output)
            assert qcheck("--show-npages", output).strip() == b"50"
            model = json.loads(subprocess.check_output([binary, "--review", "inspect", output], env=base, timeout=10))
            assert len(model["revisions"]) == len(model["remarks"]) == 3
            assert model["filter"] == "current" and "after older export" in model["remarks"][0]["text"]
            assert source.read_bytes() == before and not list((case / "data" / "recovery").glob("*.draft"))

        case = root / "replacement"
        case.mkdir()
        plain, reviewed, threaded = [case / (name + ".pdf") for name in ("plain", "reviewed", "threaded")]
        plain.write_bytes(make_pdf(2))
        recipe = case / "review.json"
        recipe.write_text(json.dumps({
            "schema_version": 2, "workspace": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            "revisions": [{"id": 1, "label": "Fixture review"}], "current": 1, "visible": True, "filter": "all",
            "remarks": [{"id": 1, "page": 0, "revision": 1, "kind": "note", "text": "Old conversation",
                         "bounds": {"x": .2, "y": .4, "width": .05, "height": .05}}],
        }))
        subprocess.run([binary, "--review", "export", plain, reviewed, recipe, "current"],
                       env=base, capture_output=True, check=True, timeout=20)
        structure = json.loads(qcheck("--json", "--json-stream-data=none", reviewed))
        page_ref = structure["pages"][0]["object"]
        page = structure["qpdf"][1]["obj:" + page_ref]["value"]
        original_note, = page["/Annots"]
        reply = f"{structure['qpdf'][0]['maxobjectid'] + 1} 0 R"
        page["/Annots"].append(reply)
        patch = case / "thread.json"
        patch.write_text(json.dumps({"qpdf": [{"jsonversion": 2}, {
            "obj:" + page_ref: {"value": page},
            "obj:" + reply: {"value": {"/Type": "/Annot", "/Subtype": "/Text", "/IRT": original_note,
                                       "/Rect": [336, 382, 354, 402], "/Contents": "u:Old thread reply"}},
        }]}))
        qcheck(reviewed, "--update-from-json=" + str(patch), threaded)
        before = threaded.read_bytes()
        output = case / "replacement.pdf"
        assert "exported its replacement" in run(threaded, output, "replace-note")
        qcheck("--check", output)
        updated = qcheck("--json", "--json-stream-data=none", output)
        assert b"Old thread reply" not in updated and b"Fresh unrelated note after deletion" in updated
        assert threaded.read_bytes() == before

        case = root / "thumbnails"
        case.mkdir()
        plain, reviewed = (case / "plain.pdf", case / "reviewed.pdf")
        plain.write_bytes(make_pdf(2, print_marker=True))
        model = json.loads(recipe.read_text())
        model["remarks"][0].update(kind="highlight", text="Thumbnail highlight",
                                   bounds={"x": .2, "y": .4, "width": .5, "height": .1})
        thumbnail_recipe = case / "review.json"
        thumbnail_recipe.write_text(json.dumps(model))
        subprocess.run([binary, "--review", "export", plain, reviewed, thumbnail_recipe, "current"],
                       env=base, capture_output=True, check=True, timeout=20)
        assert "cleaned thumbnail refresh preserves the page marker" in run(reviewed, case / "unused.pdf", "thumbnails")

        case = root / "unavailable"
        case.mkdir()
        source, output = (case / "input.pdf", case / "retry.pdf")
        source.write_bytes(make_pdf(5, cropped=True))
        report = run(source, output, "unavailable")
        assert "unavailable helper and retry preserve reading with a visible error" in report
        assert "export succeeds when qpdf returns" in report
        qcheck("--check", output)
        assert qcheck("--show-npages", output).strip() == b"5"
    print("PASS: native review authoring, hidden remarks, clean and concurrent exports, recovery and thread replacement")
    print("PASS: native review thumbnail visibility and mixed-export retry after qpdf returns")


def check_physical_reader(binary, write_pdf, qpdf, make_pdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-physical-reader-") as directory:
        root = Path(directory)
        mark = root / "mark.png"
        mark.write_bytes(mark_png())
        base = {key: value for key, value in os.environ.items() if not key.startswith("DPDF_SMOKE_")}
        base["DPDF_QPDF_BINARY"] = str(qpdf)

        def qcheck(*args):
            return subprocess.check_output([qpdf, *args], timeout=20)

        checkpoint = None
        for mode in ("normal", "rotated-crop", "bad-review", "missing-helper", "invalid-unit",
                     "recovery-write", "recovery-cancel", "recovery-read", "background", "retry"):
            case = root / ("recovery" if mode.startswith("recovery-") else mode)
            case.mkdir(exist_ok=True)
            source = case / "mixed.pdf"
            review = "/dPDFReview (not-json)" if mode == "bad-review" else ""
            objects = [f"<< /Type /Catalog /Pages 2 0 R {review} >>".encode(),
                       b"<< /Type /Pages /Count 3 /Kids [3 0 R 5 0 R 7 0 R] >>"]
            content = b"20 20 40 20 re 0.5 g f BT /F1 14 Tf 40 260 Td (Physical reader) Tj ET\n"
            for index, unit in enumerate((2, .5, 1)):
                width, height = 612 / unit, 792 / unit
                if mode == "rotated-crop":
                    boxes = f"/MediaBox [-30 -20 {width+32} {height+26}] /CropBox [12 8 {width+12} {height+8}] /Rotate 90"
                else:
                    boxes = f"/MediaBox [0 0 {width} {height}]"
                if mode == "invalid-unit" and index == 2:
                    unit = 75001
                objects += [f"<< /Type /Page /Parent 2 0 R {boxes} /UserUnit {unit} "
                            "/Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> "
                            f"/Contents {4+index*2} 0 R >>".encode(),
                            f"<< /Length {len(content)} >>\nstream\n".encode() + content + b"endstream"]
            original = write_pdf(objects)
            source.write_bytes(original)
            output = case / "signed.pdf"
            options = dict(base, DPDF_SMOKE_PHYSICAL=mode, DPDF_DATA_DIR=str(case / "data"),
                           DPDF_SMOKE_PHYSICAL_EXPORT=str(output), DPDF_SMOKE_PLACEMENT_IMAGE=str(mark))
            if mode.startswith("recovery-"):
                options["DPDF_SMOKE_RECOVERY"] = mode.removeprefix("recovery-")
            if mode in ("background", "retry", "recovery-cancel"):
                gate, ready, helper, other = (case / name for name in ("gate", "ready", "qpdf", "ordinary.pdf"))
                if mode in ("background", "retry"):
                    gate.touch()
                other.write_bytes(make_pdf(50))
                driver = case / "helper.py"
                driver.write_text(
                    "import os, sys, time\nfrom pathlib import Path\n"
                    f"gate, ready = Path({str(gate)!r}), Path({str(ready)!r})\n"
                    f"if gate.is_file() and (not {mode == 'retry'!r} or not ready.exists()):\n"
                    "    written = ready.with_suffix('.tmp')\n"
                    "    written.write_text(str(os.getpid()))\n"
                    "    written.replace(ready)\n"
                    "    while gate.is_file(): time.sleep(.025)\n"
                    f"os.execv({str(qpdf)!r}, [{str(qpdf)!r}, *sys.argv[1:]])\n"
                )
                helper.write_text(f"#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(driver))} \"$@\"\n")
                helper.chmod(0o700)
                options.update(DPDF_QPDF_BINARY=str(helper), DPDF_SMOKE_PHYSICAL_GATE=str(gate),
                               DPDF_SMOKE_PHYSICAL_READY=str(ready), DPDF_SMOKE_PHYSICAL_OTHER=str(other))
            result = subprocess.run([binary, "--smoke-ui", source], text=True, capture_output=True,
                                    env=options, timeout=35)
            assert result.returncode == 0, (mode, result.stdout, result.stderr)
            expected = {"invalid-unit": "invalid dimensions retain reader frames",
                        "recovery-write": "custom-unit mark checkpoint committed",
                        "recovery-cancel": "cancelled recovery reaps its helper and keeps the original checkpoint",
                        "recovery-read": "custom-unit recovery retains a mark beyond raw coordinate bounds"}
            assert expected.get(mode, "page units, Fit Page, Fit Width and 100% passed") in result.stdout
            if mode == "background":
                assert "provisional reading, anchored reflow, restored search and closed-tab cancellation passed" in result.stdout
            if mode == "retry":
                assert "retry replaced a stalled geometry helper and Quit waited for cancellation" in result.stdout
            assert source.read_bytes() == original
            archives = list((case / "data" / "recovery").glob("*.draft"))
            if mode == "recovery-write":
                saved, = archives
                checkpoint = (saved.name, saved.read_bytes())
            if mode == "recovery-cancel":
                saved, = archives
                assert (saved.name, saved.read_bytes()) == checkpoint
            if mode == "recovery-read":
                assert not archives
                qcheck("--check", output)
                previous = json.loads(qcheck("--json", "--json-stream-data=none", source))
                saved = json.loads(qcheck("--json", "--json-stream-data=none", output))
                page = saved["qpdf"][1]["obj:" + saved["pages"][0]["object"]]["value"]
                assert page["/UserUnit"] == 2
                stamp, = page["/Annots"]
                annotation = saved["qpdf"][1]["obj:" + stamp]["value"]
                assert annotation["/Subtype"] == "/Stamp" and annotation["/F"] & 4
                x1, y1, x2, y2 = annotation["/Rect"]
                for actual, expected_mm in zip((x1, x2 - x1, y2 - y1), (87.95, 40, 20)):
                    assert abs(actual * 2 * 25.4 / 72 - expected_mm) < .02
                for before, after in zip(previous["pages"], saved["pages"]):
                    def streams(pdf, record):
                        return [qcheck("--show-object=" + ",".join(ref.split()[:2]), "--raw-stream-data", pdf)
                                for ref in record["contents"]]
                    assert streams(source, before) == streams(output, after)
    print("PASS: native physical reader fits, invalid unit refusal and cross-process physical stamp export")


def check_export_cancellation(binary, make_pdf, qpdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-page-export-") as directory:
        root = Path(directory)
        base = {key: value for key, value in os.environ.items() if not key.startswith("DPDF_SMOKE_")}
        photo = root / "input with PDF suffix.pdf"
        donor = root / "donor with JPEG suffix.jpeg"
        photo.write_bytes(mark_png())
        donor.write_bytes(make_pdf(4))
        donors_before = (photo.read_bytes(), donor.read_bytes())
        page_cases = (("pages-save", "assembly"), ("pages-retry", "assembly"),
                      ("image-preflight", "metadata"), ("image-unit-write", "units"), ("image-save", "assembly"))
        draft_cases = (("overlay-close", "metadata"), ("overlay-save", "appearance"),
                       ("overlay-review", "streams"), ("overlay-quit", "review"), ("protected-export", "decrypt"))
        password = "generated-reader"
        for mode, stage in page_cases + draft_cases:
            case = root / mode
            case.mkdir()
            source, output = (case / "source.pdf", case / "existing.pdf")
            source_bytes = make_pdf(50, user_unit=2 if mode.startswith("image-") else 1)
            source.write_bytes(source_bytes)
            if mode == "protected-export":
                encrypted = case / "encrypted.pdf"
                subprocess.run([qpdf, "--encrypt", password, "generated-owner", "256", "--", source, encrypted],
                               check=True, capture_output=True, timeout=10)
                source = encrypted
                source_bytes = source.read_bytes()
            prior = b"Preexisting destination survives cancellation."
            output.write_bytes(prior)
            arm, ready, helper, driver, scratch = (case / name for name in ("armed", "ready", "qpdf", "helper.py", "tmp"))
            scratch.mkdir()
            driver.write_text(
                "import os, sys, time\nfrom pathlib import Path\n"
                f"arm, ready = Path({str(arm)!r}), Path({str(ready)!r})\n"
                f"stage = {stage!r}\n"
                "args = sys.argv[1:]\n"
                "blocked = (stage == 'assembly' and any(a.startswith('--job-json-file=') for a in args)\n"
                "           or stage == 'metadata' and args[0:1] == ['--json']\n"
                "           or stage == 'units' and any(a.startswith('--update-from-json=') and a.endswith('/bookmark-update.json') for a in args)\n"
                "           or stage == 'appearance' and args[0:1] == ['--json'] and args[-1].endswith('/appearances.pdf')\n"
                "           or stage == 'streams' and '--json-stream-data=file' in args\n"
                "           or stage == 'review' and any(a.startswith('--update-from-json=') for a in args)\n"
                "           or stage == 'decrypt' and '--decrypt' in args)\n"
                "if arm.is_file() and blocked:\n"
                "    writing = ready.with_suffix('.tmp')\n"
                "    writing.write_text(str(os.getpid()))\n"
                "    writing.replace(ready)\n"
                "    while arm.is_file(): time.sleep(.025)\n"
                f"os.execv({str(qpdf)!r}, [{str(qpdf)!r}, *args])\n"
            )
            helper.write_text(f"#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(driver))} \"$@\"\n")
            helper.chmod(0o700)
            inputs = [photo, donor] if mode == "pages-retry" else [photo] if mode.startswith("image-") else []
            env = dict(base, DPDF_QPDF_BINARY=str(helper), DPDF_SMOKE_HELPER=mode, DPDF_SMOKE_HELPER_ARM=str(arm),
                       DPDF_SMOKE_HELPER_READY=str(ready), DPDF_SMOKE_HELPER_DESTINATION=str(output),
                       DPDF_SMOKE_HELPER_PAGE_INPUTS=json.dumps([str(path) for path in inputs]), TMPDIR=str(scratch))
            if (mode, stage) in draft_cases:
                env.update(DPDF_SMOKE_PLACEMENT_IMAGE=str(photo), DPDF_SMOKE_PASSWORD_VALUE=password,
                           DPDF_DATA_DIR=str(case / "checkpoints"))
            try:
                result = subprocess.run([binary, "--smoke-ui", source], env=env, text=True, capture_output=True, timeout=30)
                assert result.returncode == 0, (mode, result.stdout, result.stderr)
            finally:
                # Releasing the gate also lets a fixture process exit if the app crashed.
                arm.unlink(missing_ok=True)
            if (mode, stage) in draft_cases:
                assert "draft export cancellation protected the destination" in result.stdout
                if mode == "overlay-close":
                    assert output.read_bytes() == prior
                else:
                    subprocess.run([qpdf, "--check", output], check=True, capture_output=True, timeout=10)
                    assert subprocess.check_output([qpdf, "--show-npages", output], timeout=10).strip() == b"50"
                assert not list((case / "checkpoints").glob("*.draft"))
            elif mode == "pages-retry":
                assert "rendered page 25 while page export helper remained stalled" in result.stdout
                assert "page export retry published 55 pages" in result.stdout
                subprocess.run([qpdf, "--check", output], check=True, capture_output=True, timeout=10)
                assert subprocess.check_output([qpdf, "--show-npages", output], timeout=10).strip() == b"55"
            else:
                assert "rendered page 25 while page export helper remained stalled" in result.stdout
                message = "quit waited for the page export" if mode == "image-save" else "tab close cancelled page export"
                assert message in result.stdout and output.read_bytes() == prior
            assert source.read_bytes() == source_bytes
            assert (photo.read_bytes(), donor.read_bytes()) == donors_before
            assert not list(case.glob(".dpdf-*"))
            assert not list(scratch.glob("dpdf-assembly-*")) and not list(scratch.glob("dpdf-review-*"))
    print("PASS: native page exports cancel during assembly, metadata and unit restoration, and retry cleanly")
    print("PASS: native signature and review exports cancel reliably and preserve draft checkpoints through retry")


def check_reviewed_print_cancellation(binary, make_pdf, qpdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-reviewed-print-") as directory:
        root = Path(directory)
        input_pdf, reviewed, source = (root / name for name in ("contract.pdf", "reviewed.pdf", "source.pdf"))
        input_pdf.write_bytes(make_pdf(50, cropped=True))
        recipe = root / "review.json"
        recipe.write_text(json.dumps({
            "schema_version": 2, "workspace": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            "revisions": [{"id": 1, "label": "Print fixture"}], "current": 1, "visible": True, "filter": "all",
            "remarks": [{"id": 1, "page": 1, "revision": 1, "kind": "note", "text": "Reviewed print",
                         "bounds": {"x": .2, "y": .4, "width": .05, "height": .05}}],
        }))
        base = {key: value for key, value in os.environ.items() if not key.startswith("DPDF_SMOKE_")}
        subprocess.run([binary, "--review", "export", input_pdf, reviewed, recipe, "current"],
                       env=dict(base, DPDF_QPDF_BINARY=str(qpdf)), check=True, capture_output=True, timeout=20)
        structure = json.loads(subprocess.check_output([qpdf, "--json", "--json-stream-data=none", reviewed], timeout=10))
        objects = structure["qpdf"][1]
        page = objects["obj:" + structure["pages"][1]["object"]]["value"]
        note, = page["/Annots"]
        update = root / "flags.json"
        objects["obj:" + note]["value"]["/F"] = 0
        update.write_text(json.dumps({"qpdf": [{"jsonversion": 2}, {"obj:" + note: objects["obj:" + note]}]}))
        subprocess.run([qpdf, reviewed, "--update-from-json=" + str(update), source],
                       check=True, capture_output=True, timeout=10)
        original = source.read_bytes()
        for mode in ("print-review-close", "print-review-shutdown", "print-review-quick-close", "print-review-submitted"):
            case = root / mode
            case.mkdir()
            arm, ready, helper, spooler, driver = (case / name for name in ("gate", "ready", "qpdf", "lp", "fixture.py"))
            submitted = mode == "print-review-submitted"
            driver.write_text(
                "import os, sys, time\nfrom pathlib import Path\n"
                f"arm, ready = Path({str(arm)!r}), Path({str(ready)!r})\n"
                "kind, *args = sys.argv[1:]\n"
                f"if kind == 'lp' or ({not submitted!r} and args[:1] == ['--json'] and args[-1].endswith('/source.pdf')):\n"
                f"    marker = Path({str(spooler) + '.started'!r}) if kind == 'lp' else ready\n"
                "    written = marker.with_suffix('.tmp')\n"
                "    written.write_text(str(os.getpid()))\n"
                "    written.replace(marker)\n"
                "    while arm.is_file(): time.sleep(.025)\n"
                "if kind == 'lp':\n"
                "    assert args[:2] == ['-d', 'DPDFLifecycle'] and sys.stdin.buffer.read().startswith(b'%PDF-')\n"
                "    print('request id is DPDFLifecycle-42 (1 file(s))')\n"
                "else:\n"
                f"    os.execv({str(qpdf)!r}, [{str(qpdf)!r}, *args])\n"
            )
            for entry in (helper, spooler):
                entry.write_text(f"#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(driver))} "
                                 f"{entry.name} \"$@\"\n")
                entry.chmod(0o700)
            env = dict(base, DPDF_QPDF_BINARY=str(helper), DPDF_SMOKE_HELPER=mode, DPDF_SMOKE_HELPER_READY=str(ready),
                       DPDF_SMOKE_HELPER_ARM=str(arm), DPDF_SMOKE_PRINT_SPOOLER=str(spooler))
            try:
                report = subprocess.run([binary, "--smoke-ui", source], env=env, text=True, capture_output=True, timeout=35)
                assert report.returncode == 0, (mode, report.stdout, report.stderr)
            finally:
                arm.unlink(missing_ok=True)
            assert "rendered page 25 while reviewed print helper remained stalled" in report.stdout
            assert source.read_bytes() == original
    print("PASS: reviewed print preparation cancels on tab close or Quit and preserves an in-flight CUPS submission")


def check_printer_discovery(binary, make_pdf):
    observed = json.loads(subprocess.check_output([binary, "--printer-discovery"], timeout=12))
    assert all(queue["id"] and queue["displayName"] for queue in observed["queues"])
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-printer-discovery-") as directory:
        root = Path(directory)
        source, arm, ready, helper, driver = (root / name for name in ("source.pdf", "gate", "ready", "helper", "fixture.py"))
        original = make_pdf(50, cropped=True)
        source.write_bytes(original)
        queues = [{"id": name, "displayName": "Fixture printer"} for name in ("dpdf-fixture-a", "dpdf-fixture-b")]
        response = json.dumps({"queues": queues, "defaultID": "dpdf-fixture-b"})
        driver.write_text(
            "import os, sys, time\nfrom pathlib import Path\n"
            "assert sys.argv[1:] == ['--printer-discovery']\n"
            f"arm, ready = Path({str(arm)!r}), Path({str(ready)!r})\n"
            "ready.write_text(str(os.getpid()))\n"
            "while arm.is_file(): time.sleep(.025)\n"
            f"print({response!r})\n"
        )
        helper.write_text(f"#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(driver))} \"$@\"\n")
        helper.chmod(0o700)
        base = {key: value for key, value in os.environ.items() if not key.startswith("DPDF_SMOKE_")}
        env = dict(base, DPDF_SMOKE_HELPER="print-discovery", DPDF_SMOKE_HELPER_READY=str(ready),
                   DPDF_SMOKE_HELPER_ARM=str(arm), DPDF_SMOKE_PRINTER_HELPER=str(helper))
        try:
            result = subprocess.run([binary, "--smoke-ui", source], env=env, text=True, capture_output=True, timeout=30)
            assert result.returncode == 0, (result.stdout, result.stderr)
        finally:
            arm.unlink(missing_ok=True)
        assert result.stdout.count("rendered page 25 while printer discovery remained stalled") == 3
        assert "owned printer discovery stayed pending until normal shutdown" in result.stdout
        assert source.read_bytes() == original
    print("PASS: native Quick Print discovery preserves navigation, selected queue IDs, tab close and Quit")


def check_about(binary):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-about-") as directory:
        root = Path(directory)

        def capture(basename, *options):
            output = root / (basename + ".ppm")
            run = subprocess.run([binary, "--smoke-about", output, *options],
                                 text=True, capture_output=True, timeout=30)
            assert run.returncode == 0, (run.stdout, run.stderr)
            assert "no link opened" in run.stdout
            captures = []
            for path in (output, root / (basename + "-details.ppm")):
                magic, dimensions, maximum, pixels = path.read_bytes().split(b"\n", 3)
                width, height = map(int, dimensions.split())
                assert magic == b"P6" and maximum == b"255"
                assert width >= 510 and height >= 490 and len(pixels) == width * height * 3
                assert min(pixels) < 70 and max(pixels) > 160, "About capture is blank"
                captures.append(pixels)
            assert captures[0] != captures[1], "About details never scrolled into view"
            return captures[0]

        light = capture("light")
        dark = capture("dark", "dark")
        assert len(light) == len(dark) and sum(light) > 2 * sum(dark), "About appearance did not switch"
        invalid_path = root / "invalid.ppm"
        invalid = subprocess.run([binary, "--smoke-about", invalid_path, "dim"],
                                 capture_output=True, timeout=10)
        assert invalid.returncode != 0 and not invalid_path.exists()
    print("PASS: native About panel and scrolled details rendered in light and dark")


def check_tiles(binary, make_pdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-tiles-") as directory:
        root = Path(directory)
        input_pdf = root / "marked geometry.pdf"
        original = make_pdf(1, cropped=True, print_marker=True, user_unit=2)
        input_pdf.write_bytes(original)
        size = 690

        def call(turn, output=None, width=size):
            args = [binary, "--check-render-tiles", input_pdf, "1", str(width), str(size), str(turn)]
            if output is not None:
                args.append(output)
            return subprocess.run(args, capture_output=True, timeout=60)

        reference = root / "full-page.ppm"
        for turn, quadrant in enumerate([(False, True), (False, False), (True, False), (True, True)]):
            result = call(turn, reference)
            report = json.loads(result.stdout)
            assert report["rotation"] == turn and report["engine"] == "pdfkit"
            assert report["tiles"] == (4 if turn == 0 else 9)
            assert 0 < report["peak_tile_bytes"] <= 512 * 512 * 4
            assert report["alpha_changed_pixels"] == 0 and report["within_native_raster_tolerance"]
            if report["changed_pixels"]:
                assert result.returncode == 1 and b"Detail tiles differ" in result.stderr
                assert [c["offset"] for c in report["native_origin_controls"]] == [1, 127, 509]
            else:
                assert result.returncode == 0 and not report["native_origin_controls"]
            header, dimensions, maximum, rgb = reference.read_bytes().split(b"\n", 3)
            assert (header, dimensions, maximum) == (b"P6", b"690 690", b"255")
            assert len(rgb) == size * size * 3
            marker = [i for i in range(size * size)
                      if rgb[i * 3] > 140 and rgb[i * 3 + 1] < 100 and rgb[i * 3 + 2] < 100]
            assert len(marker) > 100
            assert (sum(i % size for i in marker) / len(marker) > size / 2,
                    sum(i // size for i in marker) / len(marker) > size / 2) == quadrant
        bad = call(0, width=999999)
        assert bad.returncode and b"diagnostic budget" in bad.stderr
        alias = root / "input alias.ppm"
        os.link(input_pdf, alias)
        assert call(0, alias).returncode
        assert input_pdf.read_bytes() == alias.read_bytes() == original
    print("PASS: native detail tiles, quarter turns, bounded allocations and reference alias protection")


def check_benchmark(binary, make_pdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-benchmark-") as directory:
        source = Path(directory) / "Large review Žig.pdf"

        def call(*args, check=True):
            return subprocess.run([binary, "--benchmark-reader", source, *args], capture_output=True,
                                  check=check, timeout=60)

        for rotation in (0, 90, 180, 270):
            original = make_pdf(10, rotation=rotation, cropped=True, user_unit=2)
            source.write_bytes(original)
            report = json.loads(call("--compare-eager").stdout)
            assert report["schema_version"] == 1 and report["engine"] == "pdfkit"
            assert report["pages"] == report["bookmarks"] == 10 and report["input_bytes"] == len(original)
            assert report["comparison"]["geometry_matches_loaded"], report["comparison"]
            assert report["comparison"]["mismatches"] == []
            assert [(s["name"], s["page"]) for s in report["samples"]] == [
                ("page_7", 7), ("last_page", 10), ("zoom", 1), ("thumbnail", 1), ("revisit", 1),
            ]
            assert [s["cache_hit"] for s in report["samples"]] == [False, False, False, False, True]
            assert report["cache_bytes"] <= report["cache_budget_bytes"] == 64 * 1024 * 1024
            assert report["cache_bytes"] == report["first_frame_bytes"] + sum(s["frame_bytes"] for s in report["samples"][:-1])
            assert all(s["width"] <= 3072 and s["height"] <= 4096
                       and s["frame_bytes"] == 4 * s["width"] * s["height"] for s in report["samples"])
            assert report["first_page_ready_ms"] >= report["first_render_ms"] > 0
            assert source.read_bytes() == original
        assert json.loads(call().stdout)["comparison"] is None
        assert call("--invalid", check=False).returncode
        source.write_bytes(b"not a PDF")
        assert call(check=False).returncode
    print("PASS: native reader benchmark geometry, page sequence, cache accounting and source preservation")


def check_native_print(binary, make_pdf, make_physical_unit_pdf):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-print-") as directory:
        root = Path(directory)
        source = root / "Native print Žig.pdf"
        original = make_pdf(3, rotation=90, cropped=True, print_marker=True)
        source.write_bytes(original)

        def call(*args, check=True, data=None):
            return subprocess.run([binary, *args], input=data, capture_output=True, check=check, timeout=45)

        def print_file(input_pdf, output, selection, scale="fit", check=True):
            return call("--test-native-print", input_pdf, output, "1" if input_pdf == source else "0",
                        selection, scale, check=check)

        def marker(pdf, page, channel):
            frame = root / "frame.ppm"
            call("--render-page", pdf, str(page), frame, "500")
            _, size, _, pixels = frame.read_bytes().split(b"\n", 3)
            width, height = map(int, size.split())
            positions = []
            for index in range(width * height):
                rgb = pixels[index * 3:index * 3 + 3]
                if rgb[channel] > 120 and all(rgb[other] < 105 for other in range(3) if other != channel):
                    positions.append((index % width, index // width))
            assert positions, (pdf, page, channel)
            xs, ys = zip(*positions)
            return max(xs) - min(xs) + 1, max(ys) - min(ys) + 1

        for case, selection, indices in [("all", "", [0, 1, 2]), ("current", "current", [1]), ("range", "3,1", [0, 2])]:
            output = root / (case + ".pdf")
            receipt = json.loads(print_file(source, output, selection).stdout)
            assert receipt["status"] == "submitted" and receipt["pages_drawn"] == indices
            assert call("--probe", output).stdout.startswith(f"pages={len(indices)} ".encode())
            for page, channel in enumerate(indices, start=1):
                marker(output, page, channel)
        output = root / "current.pdf"
        expected = output.read_bytes()
        assert print_file(source, output, "1,4", check=False).returncode
        assert print_file(source, output, "1", "unknown", check=False).returncode
        assert output.read_bytes() == expected

        alias = root / "same source.pdf"
        os.link(source, alias)
        assert print_file(source, alias, "1", check=False).returncode
        assert source.read_bytes() == alias.read_bytes() == original
        bad_snapshot = call("--native-print", source, "0", "", "fit", data=b"not a PDF", check=False)
        assert bad_snapshot.returncode

        for scale in ["fit", "actual"]:
            dimensions = []
            for unit in [1, 2, 0.5]:
                document = root / f"source-{unit}.pdf"
                fixture = make_physical_unit_pdf(unit, count=1)
                document.write_bytes(fixture)
                output = root / f"physical-{scale}-{unit}.pdf"
                print_file(document, output, "1", scale)
                dimensions.append(marker(output, 1, 0))
                assert document.read_bytes() == fixture
            assert all(max(abs(a - b) for a, b in zip(sample, dimensions[0])) <= 2
                       for sample in dimensions[1:]), (scale, dimensions)
    print("PASS: AppKit print output, page order, protected destinations and physical units")


def mark_png(width=24, height=16, depth=8, bands=None, lower_bands=None):
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    sample_bytes = depth // 8
    if bands is None:
        bands = [((255, 255, 255, 255), width // 2), ((17, 51, 153, 255), width - width // 2)]

    def row(colors):
        return b"\0" + b"".join(b"".join(bytes([sample]) * sample_bytes for sample in rgba) * count
                                 for rgba, count in colors)

    top = row(bands)
    split = height if lower_bands is None else height // 2
    bottom = top if lower_bands is None else row(lower_bands)
    compressor = zlib.compressobj()
    pixels = b"".join(compressor.compress(top if y < split else bottom) for y in range(height)) + compressor.flush()
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, depth, 6, 0, 0, 0))
            + chunk(b"IDAT", pixels)
            + chunk(b"IEND", b""))


def check_mark_studio(binary):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-mark-studio-") as directory:
        root = Path(directory)
        fixture = root / "stamp image.png"
        fixture.write_bytes(mark_png())
        args = [binary, "--smoke-marks", fixture]
        base = {key: value for key, value in os.environ.items()
                if key != "DPDF_DATA_DIR" and not key.startswith("DPDF_SMOKE_MARKS_")}
        rejected = subprocess.run(args, env=base, capture_output=True, timeout=10)
        assert rejected.returncode != 0 and b"explicit DPDF_DATA_DIR" in rejected.stderr
        for mode in ("file", "clipboard", "large-file", "large-clipboard", "tall-file"):
            large = mode.startswith("large-")
            paste = mode.endswith("clipboard")
            image = mark_png(14_000, 192) if large else (mark_png(50, 150) if mode == "tall-file" else mark_png())
            fixture.write_bytes(image)
            library = root / mode
            snapshot = root / f"{mode}.ppm"
            environment = dict(base, DPDF_DATA_DIR=str(library), DPDF_SMOKE_MARKS_SNAPSHOT=str(snapshot))
            if paste:
                environment["DPDF_SMOKE_MARKS_CLIPBOARD"] = "1"
            result = subprocess.run(args, env=environment, capture_output=True, text=True, timeout=45)
            assert result.returncode == 0, (result.stdout, result.stderr)
            assert result.stdout.splitlines()[-1] == "studio smoke: complete"
            assert "Escape canceled the saved-mark picker" in result.stdout
            assert "same-session sizing and changed-cleanup refusal" in result.stdout
            assert "newly saved mark placed on the PDF and recorded library use" in result.stdout
            assert "invalid paste retained edits and replacing the source saved" in result.stdout
            assert "both pickers disclosed the unavailable mark and opened the valid one" in result.stdout
            assert ("full source pixels, large draft recovery and legacy crop coordinates passed" in result.stdout) == large
            assert ("pasteboard snapshot survived" in result.stdout) == paste
            assert snapshot.read_bytes().startswith(b"P6\n")
            entries = list((library / "marks").iterdir())
            assert len(entries) == 2 and all(entry.name.startswith("asset-") for entry in entries)
            primary, = [entry for entry in entries if (entry / "original").read_bytes() == image]
            asset = json.loads((primary / "metadata.json").read_bytes())
            listed = subprocess.check_output([binary, "--marks", "list"], env=environment, timeout=10)
            assert len(json.loads(listed)) == 2 and asset in json.loads(listed)
            assert asset["id"] == primary.name and asset["schema_version"] == 1
            assert asset["kind"] == "stamp" and asset["notes"] == "Generated diagnostic fixture"
            assert asset["preferred_width_mm"] == 72 and asset["aspect_locked"] and asset["last_used_at"] is not None
            assert asset["cleanup"]["deskew_degrees"] == 2 and asset["cleanup"]["crop"]
            prepared = (primary / "cleaned.png").read_bytes()
            thumbnail = (primary / "thumbnail.png").read_bytes()
            assert prepared.startswith(b"\x89PNG") and asset["pixels"] == list(struct.unpack(">II", prepared[16:24]))
            assert thumbnail.startswith(b"\x89PNG")
            thumb_width, thumb_height = struct.unpack(">II", thumbnail[16:24])
            assert 0 < thumb_width <= 160 and 0 < thumb_height <= 100
            assert plistlib.loads((primary / "macos.plist").read_bytes())["opacity"] == 0.73
            assert fixture.read_bytes() == image
            rejected = subprocess.run(args, env=environment, capture_output=True, timeout=10)
            assert rejected.returncode != 0 and b"empty mark-library" in rejected.stderr
    print("PASS: native Marks Studio crop, deskew, source replacement, isolated image paste, sizing and saved placement")


def check_marks(binary):
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-marks-") as directory:
        root = Path(directory)
        environment = dict(os.environ, DPDF_DATA_DIR=directory)

        def call(*args, check=True):
            return subprocess.run([binary, "--marks", *args], env=environment, capture_output=True,
                                  check=check, timeout=30)

        original = mark_png()
        source = root / "mark input.png"
        source.write_bytes(original)
        settings = root / "cleanup.json"
        recipe = dict(crop=dict(x=8, y=2, width=16, height=10), deskew_degrees=5,
                      remove_white=True, white_level=240, black_level=10)
        settings.write_text(json.dumps(recipe))
        output = root / "cleaned.png"
        call("clean", source, output, settings)
        original_output = output.read_bytes()
        pipe = root / "input.fifo"
        os.mkfifo(pipe)
        oversized = root / "oversized-settings.json"
        oversized.write_bytes(settings.read_bytes() + b" " * 65_536)
        for image, cleanup in [(pipe, settings), (source, pipe), (source, oversized)]:
            assert call("clean", image, output, cleanup, check=False).returncode
            assert output.read_bytes() == original_output
        library = root / "marks"
        assert json.loads(call("list").stdout) == []
        asset = json.loads(call("import", source, "Blue Stamp", "stamp", library, settings).stdout)
        folder = library / asset["id"]
        assert asset["source_format"] == "Png" and asset["pixels"] == [17, 12]
        assert asset["cleanup"] == recipe and asset["last_used_at"] is None
        assert (folder / "original").read_bytes() == original
        assert (folder / "cleaned.png").read_bytes() == output.read_bytes()
        assert (folder / "thumbnail.png").exists() and folder.stat().st_mode & 0o077 == 0
        assert json.loads(call("list").stdout) == [asset]
        saved = json.loads(call("size", asset["id"], "12", "9", library, "free").stdout)
        assert saved["preferred_width_mm"] == 12 and saved["preferred_height_mm"] == 9
        assert not saved["aspect_locked"] and json.loads(call("list").stdout) == [saved]

        metadata = folder / "metadata.json"
        saved["future_field"] = ["keep"]
        metadata.write_text(json.dumps(saved))
        call("size", asset["id"], "17", "12", library)
        assert json.loads(metadata.read_bytes())["future_field"] == ["keep"]
        before = metadata.read_bytes()
        assert call("size", asset["id"], "12", "12", check=False).returncode
        assert metadata.read_bytes() == before

        alias = root / "source alias.png"
        os.link(source, alias)
        settings_alias = root / "settings alias.png"
        os.link(settings, settings_alias)
        assert call("clean", source, alias, settings, check=False).returncode
        assert call("clean", source, settings, settings, check=False).returncode
        assert call("clean", source, settings_alias, settings, check=False).returncode
        assert source.read_bytes() == alias.read_bytes() == original
        assert json.loads(settings.read_text()) == recipe and settings_alias.read_bytes() == settings.read_bytes()
        tall = root / "tall.png"
        tall.write_bytes(mark_png(50, 400))
        tall_asset = json.loads(call("import", tall, "Tall Stamp", "stamp").stdout)
        assert tall_asset["preferred_width_mm"] == 12.5 and tall_asset["preferred_height_mm"] == 100
        metadata.write_text(json.dumps(dict(saved, schema_version=99)))
        before = metadata.read_bytes()
        rejected = call("list", check=False)
        assert rejected.returncode and asset["id"].encode() in rejected.stderr
        assert metadata.read_bytes() == before
    print("PASS: marks cleanup, portable import and default library, sizing, source aliases and future metadata")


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

    def samples(path, reference):
        return call(qpdf, "--show-object=" + ",".join(reference.split()[:2]),
                    "--filtered-stream-data", path).stdout

    def frame_checksum(path, number):
        return call(binary, "--probe-page", path, str(number)).stdout.split(b"rgba_checksum=")[1]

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
                for number in range(1, 10):
                    assert frame_checksum(primary, number) == frame_checksum(output, number), number
                assert frame_checksum(donor, 2) == frame_checksum(output, 10)
            elif operation == "extract":
                assert not exported["outlines"]
            elif operation.startswith("rotate-"):
                page = exported["pages"][1]["object"]
                assert exported["qpdf"][1]["obj:" + page]["value"]["/Rotate"] == (
                    90 if operation == "rotate-right" else 270
                )

        image_named_pdf = root / "scan with PDF suffix.pdf"
        pdf_named_image = root / "contract with JPEG suffix.jpeg"
        image_named_pdf.write_bytes(mark_png())
        pdf_named_image.write_bytes(sources[donor])
        mixed = root / "mixed input result.pdf"
        call(binary, "--assemble", "merge", primary, mixed, "", "", image_named_pdf, pdf_named_image, donor)
        call(qpdf, "--check", mixed)
        result = structure(mixed)
        assert len(result["pages"]) == 15
        assert [(image["width"], image["height"]) for image in result["pages"][10]["images"]] == [(24, 16)]
        assert streams(result)[:10] == original and streams(result)[11:] == inserted * 2
        assert image_named_pdf.read_bytes() == mark_png() and pdf_named_image.read_bytes() == sources[donor]
        alias = root / "scan alias.png"
        os.link(image_named_pdf, alias)
        assert call(binary, "--assemble", "merge", primary, alias, "", "", image_named_pdf,
                    check=False).returncode
        assert alias.read_bytes() == image_named_pdf.read_bytes() == mark_png()

        navigation = root / "bookmark kinds.pdf"
        navigation_bytes = write_pdf([
            b"<< /Type /Catalog /Pages 2 0 R /Outlines 9 0 R /Names << /Dests << /Names [(last) [5 0 R /Fit]] >> >> >>",
            b"<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
            *(f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << >> /Contents {obj} 0 R >>".encode()
              for obj in range(6, 9)),
            *[b"<< /Length 0 >>\nstream\nendstream"] * 3,
            b"<< /Type /Outlines /First 10 0 R /Last 14 0 R /Count 4 >>",
            b"<< /Title (Direct) /Parent 9 0 R /Dest [5 0 R /XYZ null null 1.25] "
            b"/First 12 0 R /Last 12 0 R /Count 1 /Next 11 0 R /C [0 0 1] /F 2 >>",
            b"<< /Title (Action) /Parent 9 0 R /Prev 10 0 R /Next 14 0 R /A 13 0 R >>",
            b"<< /Title (Named) /Parent 10 0 R /Dest (last) >>",
            b"<< /S /GoTo /D [5 0 R /Fit] /Next << /S /URI /URI (https://example.invalid/after) >> >>",
            b"<< /Title (External) /Parent 9 0 R /Prev 11 0 R /A << /S /URI /URI (https://example.invalid/) >> >>",
        ])
        navigation.write_bytes(navigation_bytes)
        navigation_streams = streams(structure(navigation))
        recipe = root / "bookmark placement.json"
        recipe.write_text(json.dumps([dict(page=3, image=image_named_pdf.name,
            geometry=dict(x_mm=10, y_mm=10, width_mm=20, height_mm=10))]))
        for operation, arguments in (
            ("replace", ["3", "1", image_named_pdf]),
            ("overlay", [recipe]),
        ):
            result_path = root / f"bookmarks after {operation}.pdf"
            if operation == "replace":
                call(binary, "--assemble", operation, navigation, result_path, *arguments)
            else:
                call(binary, "--overlay", navigation, result_path, *arguments)
            call(qpdf, "--check", result_path)
            result = structure(result_path)
            direct, action, external = result["outlines"]
            named, = direct["kids"]
            nodes = [direct, named, action, external]
            assert [node["title"] for node in nodes] == ["Direct", "Named", "Action", "External"]
            assert [node["destpageposfrom1"] for node in nodes] == [3, 3, 3, None]
            assert direct["dest"][1:] == ["/XYZ", None, None, 1.25]
            assert named["dest"][1:] == action["dest"][1:] == ["/Fit"]
            assert streams(result)[:2] == navigation_streams[:2]
            objects = result["qpdf"][1]
            direct_dictionary = objects["obj:" + direct["object"]]["value"]
            assert direct_dictionary["/C"] == [0, 0, 1] and direct_dictionary["/F"] == 2
            action_dictionary = objects["obj:" + action["object"]]["value"]["/A"]
            if isinstance(action_dictionary, str):
                action_dictionary = objects["obj:" + action_dictionary]["value"]
            assert action_dictionary["/S"] == "/GoTo"
            assert action_dictionary["/Next"]["/URI"] == "u:https://example.invalid/after"
            external_dictionary = objects["obj:" + external["object"]]["value"]["/A"]
            assert external_dictionary["/URI"] == "u:https://example.invalid/"
        assert navigation.read_bytes() == navigation_bytes

        target = root / "existing.pdf"
        target.write_bytes(b"previous output")
        for name, image in (("too-wide", mark_png(16001, 2)), ("too-deep", mark_png(4500, 4500, 16))):
            oversized = root / (name + ".png")
            oversized.write_bytes(image)
            rejected = call(binary, "--assemble", "replace", primary, target, "1", "1", oversized, check=False)
            assert rejected.returncode and b"128 MiB" in rejected.stderr, (name, rejected.stderr)
            assert oversized.read_bytes() == image and target.read_bytes() == b"previous output"

        tiny = root / "narrow paper.pdf"
        line = b"0 0 1 1 re f\n"
        tiny.write_bytes(write_pdf([
            b"<< /Type /Catalog /Pages 2 0 R >>",
            b"<< /Type /Pages /Count 2 /Kids [3 0 R 5 0 R] >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 24.24 30] /Resources << >> /Contents 4 0 R >>",
            b"<< /Length %d >>\nstream\n" % len(line) + line + b"endstream",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 24.24 30] /Resources << >> /Contents 4 0 R >>",
        ]))
        strip = root / "long scan strip.png"
        strip.write_bytes(mark_png(4096, 100))
        strip_output = root / "strip result.pdf"
        call(binary, "--assemble", "replace", tiny, strip_output, "1", "1", strip)
        first_page = structure(strip_output)["pages"][0]
        image, = first_page["images"]
        assert 101 <= image["width"] <= 102 and image["height"] == 2, image
        reference, = first_page["contents"]
        operators = call(qpdf, "--show-object=" + ",".join(reference.split()[:2]),
                         "--filtered-stream-data", strip_output).stdout.split()
        draw_index = operators.index(b"Do")
        assert operators[draw_index - 2] == b"cm"
        matrix = list(map(float, operators[draw_index - 8:draw_index - 2]))
        fitted_height = 24.24 * 100 / 4096
        expected = [24.24, 0, 0, fitted_height, 0, (30 - fitted_height) / 2]
        assert len(matrix) == 6 and all(abs(actual - value) < 0.0001
                                        for actual, value in zip(matrix, expected)), matrix

        transparent = root / "16-bit translucent scan.png"
        bands = [(rgba, 16) for rgba in [(0, 0, 255, 0), (255, 0, 0, 128),
                                         (0, 0, 255, 255), (0, 0, 0, 255)]]
        png = mark_png(64, 32, depth=16, bands=bands)
        transparent.write_bytes(png)
        transparent_copy = root / "translucent replacement.pdf"
        call(binary, "--assemble", "replace", primary, transparent_copy, "1", "1", transparent)
        call(qpdf, "--check", transparent_copy)
        result = structure(transparent_copy)
        image, = result["pages"][0]["images"]
        assert (image["width"], image["height"], image["bitspercomponent"]) == (64, 32, 8), image
        objects = result["qpdf"][1]
        mask = objects["obj:" + image["object"]]["stream"]["dict"]["/SMask"]
        assert objects["obj:" + mask]["stream"]["dict"]["/BitsPerComponent"] == 8
        rgb = samples(transparent_copy, image["object"])
        alpha = samples(transparent_copy, mask)
        assert len(rgb) == 64 * 32 * 3 and len(alpha) == 64 * 32
        assert [alpha[x] for x in (8, 24, 40, 56)] == [0, 128, 255, 255]
        rendered = root / "translucent.ppm"
        call(binary, "--render-page", transparent_copy, "1", rendered, "320")
        _, size, _, pixels = rendered.read_bytes().split(b"\n", 3)
        width, height = map(int, size.split())
        offsets = [(height // 2 * width + x) * 3 for x in (width // 8, 3 * width // 8, 5 * width // 8, 7 * width // 8)]
        colors = [pixels[offset:offset + 3] for offset in offsets]
        expected_colors = [(255, 255, 255), (255, 127, 127), (0, 0, 255), (0, 0, 0)]
        assert all(abs(actual - expected) <= 3 for color, expected_color in zip(colors, expected_colors)
                   for actual, expected in zip(color, expected_color)), colors
        assert streams(result)[1:] == original[1:] and transparent.read_bytes() == png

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
    print("PASS: all ten replacement page renders and the shared nested, named and chained bookmark fixture")


def check_overlay(binary, make_pdf, write_pdf, qpdf):
    environment = dict(os.environ, DPDF_QPDF_BINARY=str(qpdf))

    def call(command, *args, check=True):
        return subprocess.run([command, *args], env=environment, capture_output=True,
                              check=check, timeout=60)

    def structure(path):
        return json.loads(call(qpdf, "--json", "--json-stream-data=inline", "--decode-level=none", path).stdout)

    def streams(document, page):
        return [document["qpdf"][1]["obj:" + ref]["stream"]["data"]
                for ref in document["pages"][page]["contents"]]

    def render(source, raster):
        call(binary, "--render-page", source, "2", raster, "360")
        _, dimensions, _, pixels = raster.read_bytes().split(b"\n", 3)
        return (*map(int, dimensions.split()), pixels)

    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    with tempfile.TemporaryDirectory(prefix="dpdf-mac-overlay-") as directory:
        root = Path(directory)
        source = root / "rotated source.pdf"
        original = make_pdf(2, rotation=90, cropped=True, user_unit=2)
        source.write_bytes(original)
        recipe = root / "placements.json"
        asset = root / "mark.png"
        png = b"\x89PNG\r\n\x1a\n"
        png += chunk(b"IHDR", struct.pack(">IIBBBBB", 24, 16, 8, 6, 0, 0, 0))
        left, right = bytes([190, 40, 30, 255]), bytes([30, 60, 180, 255])
        png += chunk(b"IDAT", zlib.compress((b"\0" + left * 12 + right * 12) * 16))
        png += chunk(b"IEND", b"")
        asset.write_bytes(png)
        placement = dict(page=2, image=asset.name, opacity=0.5,
                         geometry=dict(x_mm=15, y_mm=30, width_mm=40, height_mm=20, quarter_turns=1))
        recipe.write_text(json.dumps([placement]))
        published = root / "marked copy.pdf"
        result = call(binary, "--overlay", source, published, recipe)
        assert result.stdout.decode().strip() == f"saved_pages=2 output={published}"
        call(qpdf, "--check", published)
        before, after = structure(source), structure(published)
        assert streams(before, 0) == streams(after, 0)
        assert streams(before, 1) == streams(after, 1)[1:-1]
        assert [item["title"] for item in before["outlines"]] == [item["title"] for item in after["outlines"]]
        assert len(after["pages"][1]["images"]) == 1

        raster = root / "frame.ppm"
        width, height, before_rgb = render(source, raster)
        rendered_width, rendered_height, after_rgb = render(published, raster)
        assert (width, height) == (rendered_width, rendered_height)
        for vertical, color in [(0.25, left), (0.75, right)]:
            x = int(25 * width / (692 * 2 * 25.4 / 72))
            y = int((30 + 40 * vertical) * height / (532 * 2 * 25.4 / 72))
            offset = (y * width + x) * 3
            expected = [(base + overlay) / 2 for base, overlay in zip(before_rgb[offset:offset+3], color)]
            assert all(abs(actual - value) < 4 for actual, value in zip(after_rgb[offset:offset+3], expected))

        sentinel = root / "previous.pdf"
        sentinel.write_bytes(b"previous output")
        invalid = dict(placement, geometry=dict(placement["geometry"], quarter_turns=4))
        recipe.write_text(json.dumps([invalid]))
        assert call(binary, "--overlay", source, sentinel, recipe, check=False).returncode != 0
        assert sentinel.read_bytes() == b"previous output"
        recipe.write_text(json.dumps([placement]))
        alias = root / "mark alias.pdf"
        os.link(asset, alias)
        for destination in (source, recipe, alias):
            assert call(binary, "--overlay", source, destination, recipe, check=False).returncode != 0
        assert source.read_bytes() == original and asset.read_bytes() == alias.read_bytes() == png
        assert json.loads(recipe.read_bytes()) == [placement]

        fifo = root / "placement recipe without a writer.json"
        os.mkfifo(fifo)
        refused = subprocess.run([binary, "--overlay", source, sentinel, fifo], env=environment,
                                 capture_output=True, timeout=5)
        assert refused.returncode != 0 and b"Placement JSON must be a regular file" in refused.stderr
        assert fifo.is_fifo() and sentinel.read_bytes() == b"previous output"
        assert source.read_bytes() == original and asset.read_bytes() == png

        physical = root / "page scale.pdf"
        placement["page"] = 1
        recipe.write_text(json.dumps([placement]))

        def page_with_unit(unit):
            return write_pdf([
                b"<< /Type /Catalog /Pages 2 0 R >>",
                b"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
                b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 300] /UserUnit " + unit +
                b" /Resources << >> /Contents 4 0 R >>",
                b"<< /Length 0 >>\nstream\nendstream",
            ])

        nullable = page_with_unit(b"null")
        physical.write_bytes(nullable)
        call(binary, "--overlay", physical, published, recipe)
        assert len(structure(published)["pages"][0]["images"]) == 1
        call(binary, "--assemble", "replace", physical, published, "1", "1", asset)
        assert len(structure(published)["pages"][0]["images"]) == 1
        call(binary, "--test-native-print", physical, published, "0", "", "actual")
        assert call(qpdf, "--show-npages", published).stdout.strip() == b"1"
        assert physical.read_bytes() == nullable

        invalid = page_with_unit(b"true")
        physical.write_bytes(invalid)
        for action in [
            ("--overlay", physical, sentinel, recipe),
            ("--assemble", "replace", physical, sentinel, "1", "1", asset),
            ("--test-native-print", physical, sentinel, "0", "", "actual"),
        ]:
            assert call(binary, *action, check=False).returncode != 0
            assert sentinel.read_bytes() == b"previous output" and physical.read_bytes() == invalid

        oversized = page_with_unit(b"75000")
        physical.write_bytes(oversized)
        refused = call(binary, "--overlay", physical, sentinel, recipe, check=False)
        assert refused.returncode != 0 and b"coordinate precision" in refused.stderr
        assert sentinel.read_bytes() == b"previous output" and physical.read_bytes() == oversized
    print("PASS: editable image overlays, rotated physical placement, alpha, and exact original streams")
    print("PASS: null and invalid PDF page scales in overlay, scan replacement and Actual Size printing")


def check_overlay_matrix(binary, make_pdf, qpdf):
    # The geometry and color fixtures come from Fedora 0.1.70 scripts/check-overlays.py.
    environment = dict(os.environ, DPDF_QPDF_BINARY=str(qpdf))
    colors = ((190, 40, 30, 255), (30, 60, 180, 255), (190, 40, 30, 128), (30, 60, 180, 128))
    with tempfile.TemporaryDirectory(prefix="dpdf-mac-overlay-matrix-") as directory:
        root = Path(directory)
        source, target, recipe, raster, mark = (root / name for name in (
            "source.pdf", "target.pdf", "placements.json", "frame.ppm", "mark.png",
        ))
        image = mark_png(120, 80, bands=[(color, 60) for color in colors[:2]],
                         lower_bands=[(color, 60) for color in colors[2:]])
        mark.write_bytes(image)

        def call(command, *args):
            return subprocess.run([command, *args], env=environment, capture_output=True, check=True, timeout=60).stdout

        def render(pdf):
            call(binary, "--render-page", pdf, "1", raster)
            magic, size, maximum, pixels = raster.read_bytes().split(b"\n", 3)
            width, height = map(int, size.split())
            assert (magic, maximum, len(pixels)) == (b"P6", b"255", width * height * 3)
            return width, height, pixels

        def page_streams(pdf):
            document = json.loads(call(qpdf, "--json", "--json-stream-data=inline", "--decode-level=none", pdf))
            page = document["pages"][0]
            objects = document["qpdf"][1]
            streams = [objects["obj:" + ref]["stream"]["data"] for ref in page["contents"]]
            return page, objects["obj:" + page["object"]]["value"], streams

        cases = 0
        for unit in (1, 2, 0.5):
            for cropped in (False, True):
                for rotation in (0, 90, 180, 270):
                    original = make_pdf(1, rotation=rotation, cropped=cropped, user_unit=unit)
                    source.write_bytes(original)
                    width, height, before = render(source)
                    _, _, raw_streams = page_streams(source)
                    width_pt, height_pt = (532, 692) if cropped else (612, 792)
                    if rotation in (90, 270):
                        width_pt, height_pt = height_pt, width_pt
                    pixels_per_mm_x = width / (width_pt * unit * 25.4 / 72)
                    pixels_per_mm_y = height / (height_pt * unit * 25.4 / 72)
                    left, top = 25 * pixels_per_mm_x, 40 * pixels_per_mm_y
                    for turn in range(4):
                        mark_width, mark_height = (20, 40) if turn % 2 else (40, 20)
                        draw_width, draw_height = mark_width * pixels_per_mm_x, mark_height * pixels_per_mm_y
                        geometry = dict(x_mm=25, y_mm=40, width_mm=40, height_mm=20, quarter_turns=turn)
                        for opacity in (1.0, 0.5):
                            case = (unit, cropped, rotation, turn, opacity)
                            recipe.write_text(json.dumps([dict(page=1, image=mark.name, geometry=geometry, opacity=opacity)]))
                            call(binary, "--overlay", source, target, recipe)
                            page, dictionary, streams = page_streams(target)
                            assert len(page["images"]) == 1 and dictionary.get("/UserUnit", 1) == unit, case
                            assert streams[1:-1] == raw_streams, case
                            stream_id = ",".join(page["contents"][-1].split()[:2])
                            operators = call(qpdf, "--show-object=" + stream_id, "--filtered-stream-data", target)
                            matrix = next(line for line in operators.splitlines() if line.endswith(b" cm"))
                            a, b, c, d, _, _ = map(float, matrix.split()[:-1])
                            assert abs(math.hypot(a, b) * unit * 25.4 / 72 - 40) < 0.02, case
                            assert abs(math.hypot(c, d) * unit * 25.4 / 72 - 20) < 0.02, case
                            rendered_width, rendered_height, after = render(target)
                            assert (rendered_width, rendered_height) == (width, height), case
                            for index, color in enumerate(colors):
                                u, v = (0.25 if index % 2 == 0 else 0.75), (0.25 if index < 2 else 0.75)
                                for _ in range(turn):
                                    u, v = 1 - v, u
                                x, y = int(left + u * draw_width), int(top + v * draw_height)
                                offset = (y * width + x) * 3
                                alpha = round(color[3] * opacity) / 255
                                expected = [round(ink * alpha + paper * (1 - alpha))
                                            for ink, paper in zip(color[:3], before[offset:offset+3])]
                                observed = list(after[offset:offset+3])
                                assert all(abs(a - b) <= 3 for a, b in zip(observed, expected)), (case, observed, expected)
                            for y in range(height):
                                start, end = y * width * 3, (y + 1) * width * 3
                                if top - 2 <= y <= top + draw_height + 2:
                                    lo = start + max(0, int(left) - 2) * 3
                                    hi = start + min(width, int(left + draw_width) + 3) * 3
                                    assert after[start:lo] == before[start:lo], (case, y)
                                    assert after[hi:end] == before[hi:end], (case, y)
                                else:
                                    assert after[start:end] == before[start:end], (case, y)
                            assert source.read_bytes() == original and mark.read_bytes() == image, case
                            cases += 1
        assert cases == 192
    print("PASS: 192 overlay geometry and opacity cases preserve physical size, page streams, and outside pixels")


def check_review(binary, make_pdf, qpdf):
    environment = dict(os.environ, DPDF_QPDF_BINARY=str(qpdf))

    def call(command, *args, check=True):
        return subprocess.run([command, *args], env=environment, capture_output=True,
                              check=check, timeout=60)

    def structure(path):
        return json.loads(call(qpdf, "--json", "--json-stream-data=inline", "--decode-level=none", path).stdout)

    def streams(document):
        return [[document["qpdf"][1]["obj:" + ref]["stream"]["data"] for ref in page["contents"]]
                for page in document["pages"]]

    def inspect(path):
        return json.loads(call(binary, "--review", "inspect", path).stdout)

    with tempfile.TemporaryDirectory(prefix="dpdf-mac-review-") as directory:
        root = Path(directory)
        source = root / "rotated.pdf"
        original = make_pdf(2, rotation=90, cropped=True)
        source.write_bytes(original)
        recipe = root / "review.json"
        model = dict(schema_version=2, workspace="aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                     revisions=[dict(id=1, label="Révision")], current=1, visible=True, filter="current",
                     remarks=[dict(id=1, page=0, revision=1, kind="note", text="Žig",
                                   bounds=dict(x=0.25, y=0.5, width=0.05, height=0.05))])
        recipe.write_text(json.dumps(model))
        reviewed = root / "review.pdf"
        assert inspect(source) is None
        call(binary, "--review", "export", source, reviewed, recipe, "current")
        assert inspect(reviewed)["remarks"][0]["text"] == "Žig"

        indirect_info = structure(reviewed)
        header, indirect_objects = indirect_info["qpdf"]
        catalog_ref = indirect_objects["trailer"]["value"]["/Root"]
        catalog = indirect_objects["obj:" + catalog_ref]["value"]
        last_page_ref = indirect_info["pages"][-1]["object"]
        last_page = indirect_objects["obj:" + last_page_ref]["value"]
        metadata_ref, null_ref = [f"{header['maxobjectid'] + offset} 0 R" for offset in (1, 2)]
        metadata = catalog["/dPDFReview"]
        catalog["/dPDFReview"] = metadata_ref
        last_page["/Annots"] = null_ref
        indirect_patch = root / "indirect.json"
        indirect_patch.write_text(json.dumps({"qpdf": [{"jsonversion": 2}, {
            "obj:" + catalog_ref: {"value": catalog}, "obj:" + last_page_ref: {"value": last_page},
            "obj:" + metadata_ref: {"value": metadata}, "obj:" + null_ref: {"value": None},
        }]}))
        indirect = root / "indirect.pdf"
        call(qpdf, reviewed, "--update-from-json=" + str(indirect_patch), "--stream-data=preserve", indirect)
        indirect_bytes = indirect.read_bytes()
        rewritten_objects = structure(indirect)["qpdf"][1]
        rewritten_catalog = rewritten_objects["obj:" + rewritten_objects["trailer"]["value"]["/Root"]]["value"]
        assert rewritten_objects["obj:" + rewritten_catalog["/dPDFReview"]]["value"] == metadata
        assert inspect(indirect) == inspect(reviewed)
        rewritten = root / "indirect-reopened.pdf"
        call(binary, "--review", "export", indirect, rewritten, recipe, "current")
        call(qpdf, "--check", rewritten)
        assert inspect(rewritten) == inspect(reviewed)
        assert streams(structure(rewritten)) == streams(structure(source))
        assert indirect.read_bytes() == indirect_bytes

        info = structure(reviewed)
        objects = info["qpdf"][1]
        page = info["pages"][0]["object"]
        dictionary = objects["obj:" + page]["value"]
        note = dictionary["/Annots"][0]
        note_value = objects["obj:" + note]["value"]
        next_id = info["qpdf"][0]["maxobjectid"] + 1
        popup, reply, foreign = [f"{value} 0 R" for value in range(next_id, next_id + 3)]
        note_value["/Popup"] = popup
        dictionary["/Annots"] += [reply, foreign]
        patch = root / "thread.json"
        patch.write_text(json.dumps({"qpdf": [{"jsonversion": 2}, {
            "obj:" + page: {"value": dictionary}, "obj:" + note: {"value": note_value},
            "obj:" + popup: {"value": {"/Type": "/Annot", "/Subtype": "/Popup", "/Parent": note, "/Rect": [0, 0, 50, 50]}},
            "obj:" + reply: {"value": {"/Type": "/Annot", "/Subtype": "/Text", "/IRT": note,
                                      "/Rect": [70, 70, 90, 90], "/Contents": "u:Reply"}},
            "obj:" + foreign: {"value": {"/Type": "/Annot", "/Subtype": "/Text",
                                         "/Rect": [45, 50, 65, 70], "/Contents": "u:Foreign"}},
        }]}))
        threaded = root / "threaded.pdf"
        call(qpdf, reviewed, "--update-from-json=" + str(patch), "--stream-data=preserve", threaded)

        model["remarks"][0].update(page=1, text="Updated Žig")
        model["visible"] = False
        recipe.write_text(json.dumps(model))
        moved = root / "moved.pdf"
        call(binary, "--review", "export", threaded, moved, recipe, "current")
        call(qpdf, "--check", moved)
        saved = inspect(moved)
        assert not saved["visible"] and saved["remarks"][0]["page"] == 1
        assert saved["remarks"][0]["text"] == "Updated Žig"
        result = structure(moved)
        objects = result["qpdf"][1]
        first, second = [page["object"] for page in result["pages"]]
        annotations = [[objects["obj:" + ref]["value"] for ref in objects["obj:" + page]["value"]["/Annots"]]
                       for page in (first, second)]
        assert [item["/Contents"] for item in annotations[0]] == ["u:Foreign"]
        related, root_note = annotations[1]
        owned_popup = objects["obj:" + root_note["/Popup"]]["value"]
        assert related["/Contents"] == "u:Reply" and all(item["/F"] & 2 for item in (related, owned_popup, root_note))
        assert related["/IRT"] == owned_popup["/Parent"]
        assert all(item["/P"] == second for item in (related, owned_popup, root_note))

        clean = root / "clean.pdf"
        call(binary, "--review", "export", moved, clean, recipe, "clean")
        assert inspect(clean) is None
        assert streams(structure(source)) == streams(result) == streams(structure(clean))
        assert "u:Reply" not in json.dumps(structure(clean))
        assert "u:Foreign" in json.dumps(structure(clean))

        previous = moved.read_bytes()
        model["workspace"] = "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        recipe.write_text(json.dumps(model))
        assert call(binary, "--review", "export", threaded, moved, recipe, "current", check=False).returncode
        alias = root / "recipe alias.pdf"
        os.link(recipe, alias)
        assert call(binary, "--review", "export", source, alias, recipe, "visible", check=False).returncode
        assert moved.read_bytes() == previous and source.read_bytes() == original
        assert alias.read_bytes() == recipe.read_bytes()
    print("PASS: review inspection, indirect metadata and null annotations, moved remarks, clean copy, and protected inputs")


if __name__ == "__main__":
    main()
