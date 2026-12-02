#!/usr/bin/env python3
"""Check the headless interface of the assembled local Mac app."""

import os
from pathlib import Path
import plistlib
import re
import runpy
import subprocess
import sys
import tempfile


def main():
    bundle = Path(sys.argv[1]).resolve()
    binary = bundle / "Contents/MacOS/dPDF"
    plist = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    version = f"{plist['CFBundleShortVersionString']}-m{plist['CFBundleVersion']}"
    fixtures = Path(__file__).with_name("Fixtures")
    make_pdf = runpy.run_path(str(fixtures / "make-sample.py"))["make_pdf"]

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


if __name__ == "__main__":
    main()
