#!/usr/bin/env python3
"""Resolve every relative Markdown link and image in the repository's documentation.

Usage:
    python scripts/check-links.py [--root DIR] [file ...]

The root defaults to the repository root, worked out from this script's own location,
so the check gives the same answer from any working directory. Files are given relative
to that root; with none, the default set is README.md, CONTRIBUTING.md, SECURITY.md and
every .md under docs/, bench/, agent/ and deck/.

Absolute URLs (http, https, mailto, data) are skipped: this answers "does the file this
points at exist on disk", nothing more. Anchors are stripped before the file is resolved,
and an anchor-only link (#section) is checked against the headings of its own file.

Exit code 1 if anything is missing.
"""
import argparse
import io
import os
import re
import sys

DEFAULT_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_DIRS = ("docs", "bench", "agent", "deck")
DEFAULT_FILES = ("README.md", "CONTRIBUTING.md", "SECURITY.md")

LINK = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
HEADING = re.compile(r"^#{1,6}\s+(.*)$", re.M)


def slug(text):
    text = re.sub(r"`|\*|_", "", text).strip().lower()
    text = re.sub(r"[^a-z0-9\s-]", "", text)
    return re.sub(r"\s+", "-", text)


def default_targets(root):
    out = list(DEFAULT_FILES)
    for d in DEFAULT_DIRS:
        p = os.path.join(root, d)
        if not os.path.isdir(p):
            continue
        for name in sorted(os.listdir(p)):
            if name.endswith(".md"):
                out.append(os.path.join(d, name).replace("\\", "/"))
    seen, uniq = set(), []
    for f in out:
        if f not in seen and os.path.isfile(os.path.join(root, f)):
            seen.add(f)
            uniq.append(f)
    return uniq


def check(root, files):
    bad = 0
    checked = 0
    for rel in files:
        path = os.path.join(root, rel)
        if not os.path.isfile(path):
            print("MISSING INPUT   %s" % rel)
            bad += 1
            continue
        text = io.open(path, encoding="utf-8").read()
        anchors = {slug(h) for h in HEADING.findall(text)}
        base = os.path.dirname(path)
        for target in LINK.findall(text):
            if target.startswith(("http://", "https://", "mailto:", "data:")):
                continue
            checked += 1
            if target.startswith("#"):
                if slug(target[1:]) not in anchors:
                    print("MISSING ANCHOR  %s -> %s" % (rel, target))
                    bad += 1
                continue
            filepart = target.split("#", 1)[0]
            if not filepart:
                continue
            resolved = os.path.normpath(os.path.join(base, filepart))
            if not os.path.exists(resolved):
                print("MISSING FILE    %s -> %s" % (rel, target))
                bad += 1
    print("checked %d relative links in %d files, %d broken" % (checked, len(files), bad))
    return bad


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=DEFAULT_ROOT,
                    help="repository root (default: the parent of this script's directory)")
    ap.add_argument("files", nargs="*",
                    help="Markdown files relative to the root (default: the documentation set)")
    args = ap.parse_args(argv[1:])
    root = os.path.abspath(args.root)
    files = args.files or default_targets(root)
    return 1 if check(root, files) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
