#!/usr/bin/env python3
"""Single-body packs: shared runtime + geek feature pack.

Each pack is built twice from identical content:
  .acpack  solid LZMA: "ACPACK1\n" + u32be manifest len +
           JSON manifest {files:[{path,size,sha256}]} +
           xz stream of concatenated file contents.
           Decoded on device by Compression COMPRESSION_LZMA
           with per-file sha256 verification (RuntimePack).
  .zip     deflate-9 fallback of the same entries.
Runtime pack: java-runtime/** + template-assets/**
(libANGLE/cacert/cacerts/shizuku/SKIA-LICENSE).
Geek pack: geek/ContainerTemplate (geek template binary).
Usage: make-packs.py <geek-template-binary>
Prints JSON with sizes/sha256 for constant sync.
"""
import hashlib
import json
import lzma
import os
import sys
import zipfile

ROOT = os.path.dirname(os.path.abspath(__file__))
STAMP = "android-container-1.0.0-0e04bc77"


def collect_runtime():
    entries = []  # (arcname, abspath)
    jr = os.path.join(ROOT, "Template/java-runtime")
    for dp, _dn, fn in os.walk(jr):
        for f in fn:
            full = os.path.join(dp, f)
            rel = os.path.relpath(full, jr)
            entries.append((f"java-runtime/{rel}", full))
    tpl = os.path.join(ROOT, "Template.app")
    for name in ["libANGLE-shared.dylib", "cacert.pem",
                 "shizuku-compat.dex", "SKIA-LICENSE.txt"]:
        entries.append((f"template-assets/{name}",
                        os.path.join(tpl, name)))
    cacerts = os.path.join(tpl, "cacerts")
    for dp, _dn, fn in os.walk(cacerts):
        for f in fn:
            full = os.path.join(dp, f)
            rel = os.path.relpath(full, cacerts)
            entries.append((f"template-assets/cacerts/{rel}",
                            full))
    return sorted(entries)


def collect_geek(binary):
    return [("geek/ContainerTemplate", binary)]


def build(entries, manifest_name, manifest_obj, out_base):
    files = []
    blobs = []
    for arc, full in entries:
        data = open(full, "rb").read()
        files.append({"path": arc, "size": len(data),
                      "sha256": hashlib.sha256(data)
                      .hexdigest()})
        blobs.append(data)
    manifest = {"version": "1.0.0", "stamp": STAMP,
                "files": files}
    manifest.update(manifest_obj)
    mdata = json.dumps(manifest, sort_keys=True,
                       separators=(",", ":")).encode()
    filters = [{"id": lzma.FILTER_LZMA2,
                "preset": 9, "dict_size": 32 << 20}]
    comp = lzma.compress(b"".join(blobs),
                         format=lzma.FORMAT_XZ,
                         check=lzma.CHECK_CRC32,
                         filters=filters)
    acpack = (b"ACPACK1\n" + len(mdata).to_bytes(4, "big")
              + mdata + comp)
    ac_path = out_base + ".acpack"
    open(ac_path, "wb").write(acpack)
    zip_path = out_base + ".zip"
    with zipfile.ZipFile(zip_path, "w",
                         zipfile.ZIP_DEFLATED,
                         compresslevel=9) as z:
        for (arc, _full), data in zip(entries, blobs):
            info = zipfile.ZipInfo(arc,
                                   date_time=(2026, 12, 21,
                                              0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            z.writestr(info, data)
        info = zipfile.ZipInfo(
            manifest_name, date_time=(2026, 12, 21, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        info.external_attr = 0o644 << 16
        z.writestr(info, mdata)
    result = {}
    for label, path in [("acpack", ac_path),
                        ("zip", zip_path)]:
        data = open(path, "rb").read()
        result[label] = {
            "path": path, "bytes": len(data),
            "sha256": hashlib.sha256(data).hexdigest()}
    result["files"] = len(files)
    result["rawBytes"] = sum(f["size"] for f in files)
    return result


def main():
    geek_binary = sys.argv[1]
    out = {}
    out["runtime"] = build(
        collect_runtime(), "runtime-manifest.json",
        {"kind": "runtime"},
        os.path.join(ROOT, "AndroidContainerRunPack-1.0.0"))
    out["geek"] = build(
        collect_geek(geek_binary), "geek-manifest.json",
        {"kind": "geek"},
        os.path.join(ROOT, "AndroidContainerGeek-1.0.0"))
    print(json.dumps(out, indent=2))


if __name__ == "__main__":
    main()
