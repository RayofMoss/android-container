#!/usr/bin/env python3
"""Content-hash build identifier (no w-version anywhere).

The 8-hex id is embedded as the log `src=` token and in the
template stamp `android-container-1.0.1-<id>` (+ `-clean`).
Template update detection compares that stamp, so any source
change produces a new id and installed apps update in place;
an old stamp (any previous format) simply compares unequal
and triggers the same in-place update, never a reinstall.

Hash inputs: plugin/template/engine/overlay sources, the zh
store table and java-runtime/SHA256SUMS.txt. Self-references
are normalised out before hashing so embedding the id does
not change it: `src=<id>`, `src=overlay-<id>`, subsystem tags
`<name>-<id>:`, version/stamp strings `1.0.1-<id>`, the
runtime pack hash/size constants (the pack contains the
overlay dex, which contains the id) and the back-guard line
of SHA256SUMS.txt (same reason). Legacy `wNN` forms of the
same tokens normalise identically, so the id computed before
the token swap equals the id after it.
"""
import hashlib
import os
import re
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))
DIRS = [
    "Sources/AndroidContainerPlugin",
    "Sources/HuskEngine",
    "Template/Sources",
    "Template/back-guard-overlay/src",
]
FILES = [
    "zh-translations/store-descriptions-zh.json",
    "Template/java-runtime/SHA256SUMS.txt",
]
ID = r"(?:w[0-9]+|[0-9a-f]{8})"
NORMALISE = [
    (re.compile(r"src=overlay-" + ID), "src=overlay-@"),
    (re.compile(r"src=" + ID), "src=@"),
    (re.compile(r"\b(gpu-skia|present|choreo|display)-"
                + ID + r":"), r"\1-@:"),
    (re.compile(r"(?:4\.0\.0-w[0-9]+|1\.0\.[0-9]+-[0-9a-f]{8})"),
     "@ver"),
    # PluginVersion.buildID literal (update-check identity).
    (re.compile(r'(buildID = ")[0-9a-f]{8}"'), r"\1@\""),
    # Runtime pack constants: pack embeds the id via the dex.
    (re.compile(r'(expectedSHA256 =\s*\n\s*")[0-9a-f]{64}"'),
     r'\1@"'),
    (re.compile(r"expectedBytes = [0-9_]+"),
     "expectedBytes = @"),
    (re.compile(r'(fallbackZipSHA256 =\s*\n\s*")[0-9a-f]{64}"'),
     r'\1@"'),
    (re.compile(r"fallbackZipBytes = [0-9_]+"),
     "fallbackZipBytes = @"),
    # Overlay dex hash line: dex embeds the id.
    (re.compile(r"^[0-9a-f]{64}( +./back-guard-overlay\.dex)$",
                re.M), r"@\1"),
]


def normalised(text):
    for pat, repl in NORMALISE:
        text = pat.sub(repl, text)
    return text


TEMPLATE_DIRS = [
    "Sources/HuskEngine",
    "Template/Sources",
    "Template/back-guard-overlay/src",
]


def build_id(root=ROOT, dirs=None):
    h = hashlib.sha256()
    paths = []
    for d in (dirs or DIRS):
        for dp, _dn, fn in os.walk(os.path.join(root, d)):
            for f in fn:
                paths.append(os.path.relpath(
                    os.path.join(dp, f), root))
    paths += FILES
    for rel in sorted(paths):
        with open(os.path.join(root, rel),
                  encoding="utf-8", errors="strict") as fh:
            text = fh.read()
        h.update(rel.encode())
        h.update(b"\0")
        h.update(normalised(text).encode())
        h.update(b"\0")
    return h.hexdigest()[:8]


def template_id(root=ROOT):
    """Stamp id for template/runtime/geek pack only.

    Plugin-only changes keep the same template stamp, so
    installed apps are not template-updated and the geek
    pack stays byte-identical: a body-only update stays
    body-only (incremental update)."""
    return build_id(root, TEMPLATE_DIRS)


if __name__ == "__main__":
    if "--template" in sys.argv:
        print(template_id())
    else:
        print(build_id())
    sys.exit(0)
