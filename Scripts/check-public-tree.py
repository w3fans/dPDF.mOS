#!/usr/bin/env python3
"""Enforce the public tree and ordinary-PR release boundary on Git objects."""
import argparse
import hashlib
import json
from pathlib import PurePosixPath
import plistlib
import re
import subprocess


def git(*arguments):
    return subprocess.check_output(["git", *arguments])


def blob(revision, filename):
    return git("show", f"{revision}:{filename}")


def fail(message):
    raise SystemExit(message)


def public_paths(revision):
    entries = git("ls-tree", "-r", "-z", revision).split(b"\0")
    paths = set()
    forbidden = {
        ".agents", ".codex", ".claude", ".kimi", ".cursor", ".githooks", ".vscode",
        ".aws", ".ssh", ".creditentials", ".credentials", "local-build", ".build",
        ".artifacts", "deriveddata", "recovery",
    }
    sensitive_suffixes = {
        ".p8", ".p12", ".pfx", ".key", ".pem", ".mobileprovision", ".pdf", ".dpdf",
    }
    for entry in filter(None, entries):
        metadata, raw_name = entry.split(b"\t", 1)
        name = raw_name.decode("utf-8")
        if metadata.split()[1] != b"blob" or metadata.startswith(b"120000 "):
            fail(f"Unexpected non-regular entry: {name}")
        path = PurePosixPath(name.lower())
        if (forbidden.intersection(path.parts) or
                any(part == ".env" or part.startswith(".env.") for part in path.parts) or
                path.suffix in sensitive_suffixes or path.name.endswith(".secret.md") or
                path.name in {"project.env", "credentials.local.md", "secrets.local.md",
                              "claude.md", "kimi.md"} or
                (path.name == "agents.md" and name != "AGENTS.md")):
            fail(f"Private or generated entry: {name}")
        paths.add(name)
    for required in ("AGENTS.md", "CONTRIBUTING.md", "docs/ENGINEERING.md", "docs/PARITY.md",
                     "docs/contract.json", "LICENSE", "NOTICE", "verify", "build"):
        if required not in paths:
            fail(f"Required repository file missing: {required}")
    rules = blob(revision, "AGENTS.md").decode("utf-8")
    if not rules.startswith("# dPDF for macOS contributor instructions\n") or re.search(
        r"\.agents/|/zDev/|/app/|cvf-native-intake|provider", rules, re.IGNORECASE
    ):
        fail("Root AGENTS.md must be the public, workstation-independent instructions")


def check_contract(revision):
    contract = json.loads(blob(revision, "docs/contract.json"))
    if contract["revision"] < 1 or not re.fullmatch(r"[0-9a-f]{40}", contract["upstream_git_commit"]):
        fail("Invalid upstream contract identity")
    fixtures = contract["fixtures"]
    if "Tests/Fixtures/make-sample.py" not in fixtures:
        fail("The upstream reader fixture must remain pinned")
    for path, expected in fixtures.items():
        if hashlib.sha256(blob(revision, path)).hexdigest() != expected:
            fail(f"Fixture hash mismatch: {path}")


def bundle_fields(revision):
    info = plistlib.loads(blob(revision, "Packaging/Info.plist"))
    if info.get("CFBundleIdentifier") != "si.idz.dpdf.macos":
        fail("Unexpected PDF reader bundle identifier")
    types = info.get("CFBundleDocumentTypes", [])
    if not any(entry.get("CFBundleTypeRole") == "Viewer" and
               "com.adobe.pdf" in entry.get("LSItemContentTypes", []) for entry in types):
        fail("PDF Finder registration declaration is missing")
    return info["CFBundleShortVersionString"], info["CFBundleVersion"]


def released_changelog(revision):
    sections = blob(revision, "CHANGELOG.md").decode("utf-8").split("\n## ")
    if len(sections) < 2 or not sections[1].startswith("Unreleased\n"):
        fail("The changelog must start with an Unreleased section")
    return sections[2:]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("revision")
    parser.add_argument("--base")
    args = parser.parse_args()
    public_paths(args.revision)
    check_contract(args.revision)
    fields = bundle_fields(args.revision)
    released = released_changelog(args.revision)
    if args.base:
        if fields != bundle_fields(args.base) or released != released_changelog(args.base):
            fail("Ordinary pull requests cannot change released versions or changelog sections")
    print(f"Public tree policy passed for {args.revision}")


if __name__ == "__main__":
    main()
