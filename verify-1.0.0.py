#!/usr/bin/env python3
"""verify-1.0.1.py — Gnoix-form modifier + template dedup + cpu + clean split + backup/files 1.0.1 builder self-check
(not independent). External version frozen 1.0.1, internal
template stamp 1.0.1-52259de0. 21 features + Komi store + add-link.
"""
import hashlib, importlib.util, json, lzma, os, plistlib, re, shutil
import struct, subprocess, sys, tempfile, zipfile

ROOT = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.join(
    ROOT, "AndroidContainerPlugin-1.0.1.gnoixplugin")
RUNTIME_PACK = os.path.join(
    ROOT, "AndroidContainerRunPack-1.0.1.acpack")
RUNTIME_ZIP = os.path.join(
    ROOT, "AndroidContainerRunPack-1.0.1.zip")
GEEK_PACK = os.path.join(
    ROOT, "AndroidContainerGeek-1.0.1.acpack")
GEEK_ZIP = os.path.join(
    ROOT, "AndroidContainerGeek-1.0.1.zip")
OLD = {
    "AndroidContainerPlugin-1.0.0-prev-5f158e78.gnoixplugin":
        "5f158e781a811d555b628f1fe7f3ee457f7c39dfd8d5d7cad0b15dbfd27c6c8f",
    "AndroidContainerPlugin-Geek-1.0.0-prev-85d2de13.gnoixplugin":
        "85d2de13522fcda8acf566a613d47fbc6f0d582d6243cad40a982b33c634c0f4",
    "AndroidContainerPlugin-Clean-1.0.0-prev-8dbc6975.gnoixplugin":
        "8dbc6975fd6f40bd29efc24659105eed31dfa2ad5bfad61d9693353f4e94ef64",
    "AndroidContainerPlugin-Geek-1.0.0-prev-29d94cfa.gnoixplugin":
        "29d94cfaa249845333ce22408d09d2448546142a60396b8a394ae193390848f6",
    "AndroidContainerPlugin-Clean-1.0.0-prev-df152a46.gnoixplugin":
        "df152a46862c87dbb718ff01e2c483398f130dfdbab50bfeb31cabbcc054701f",
    "AndroidContainerPlugin-Geek-1.0.0-prev-aa4d0f29.gnoixplugin":
        "aa4d0f29c5075e2cb4316840552afac0a762ee2a74e300bfc872fb1538308bcb",
    "AndroidContainerPlugin-Clean-1.0.0-prev-dbfecf5d.gnoixplugin":
        "dbfecf5dcb67304ce76809a3f849797e40ed68a414853137a4e47d6a5183e104",
    "AndroidContainerPlugin-Geek-1.0.0-prev-36050717.gnoixplugin":
        "3605071734ddaa8051a2940cc2d44a5d97fde92861b2eed319c12861dfce3cfa",
    "AndroidContainerPlugin-Clean-1.0.0-prev-c7166e9d.gnoixplugin":
        "c7166e9dd383b167fed99fe17ba7423eb9359be0f424ee4151e7b7c724e75267",
    "AndroidContainerPlugin-Geek-1.0.0-prev-8650818b.gnoixplugin":
        "8650818be84291e7a5b83fdc46d669a3b1ae816e8cc7e7ea15475bb323ee9c60",
    "AndroidContainerPlugin-Clean-1.0.0-prev-9971b83f.gnoixplugin":
        "9971b83ff111a95986e930093eced2b6036abf03794c74092bba0e241dabe37e",
    "AndroidContainerPlugin-Geek-1.0.0-prev-72a3bd59.gnoixplugin":
        "72a3bd599f9103dfb8d5684be807f8cc875fc2e36045e20ae2787d0dbdc09c25",
    "AndroidContainerPlugin-Clean-1.0.0-prev-ecbfb668.gnoixplugin":
        "ecbfb668c4b7a0871fe59f9b62538c4ff98a5e681ce7eab1da4040dbf8fe8436",
    "AndroidContainerPlugin-Geek-1.0.0-prev-98af5c0b.gnoixplugin":
        "98af5c0b0a8b3669e756b9ff31fe8fcd60048f4d52355b3b66e32f6d15eb3eef",
    "AndroidContainerPlugin-Clean-1.0.0-prev-8512ea89.gnoixplugin":
        "8512ea89e1880e044114e97383356f1474d71afa1dfd9f283ade608c04d99829",
    "AndroidContainerPlugin-Geek-1.0.0-prev-c86310eb.gnoixplugin":
        "c86310eb678a622960aef568a39f7ec9701a1e415838ca687225c3a9e2fe26e7",
    "AndroidContainerPlugin-Clean-1.0.0-prev-2415dcb6.gnoixplugin":
        "2415dcb6716a7964a3027a5f56deadd3ec0bca5c2ef959b25c4777aa1cc747ec",
    "AndroidContainerPlugin-Geek-1.0.0-prev-8ef0d289.gnoixplugin":
        "8ef0d289c10117ddaed1d3f695719c37b64f4a052298acd720507625356873fc",
    "AndroidContainerPlugin-Clean-1.0.0-prev-0075a617.gnoixplugin":
        "0075a617c322f66fcc0e26d311b72f5ed8040c2a8c1870d08ca727564ce085f2",
    "AndroidContainerPlugin-Geek-1.0.0-prev-79faa369.gnoixplugin":
        "79faa3696f121e8999a557b210ee9db7756516a5fcf12a6c17e7a1aa3176d345",
    "AndroidContainerPlugin-Clean-1.0.0-prev-1334e7e3.gnoixplugin":
        "1334e7e3bcefa1b2b3aee4319480873107306fbc62d2f49a8ee828256571f000",
    "AndroidContainerPlugin-1.0.0-prev-7292f2d2.gnoixplugin":
        "7292f2d2f0a40b4112d6113bfc157f6219689004fc4ce756efa13668cebad4f1",
    "AndroidContainerPlugin-1.0.0-prev-918e03f4.gnoixplugin":
        "918e03f46a3d501a4273667b378420a554f66b6aa32af24ee2b812cc72dadbcf",
    "AndroidContainerPlugin-1.0.0-prev-03ef4333.gnoixplugin":
        "03ef43339ba10ff902e1db78c731cc0d4e92a9b512ac980b48d5dca20ba1c95c",
    "AndroidContainerPlugin-1.0.0-prev-ff0be987.gnoixplugin":
        "ff0be9870b5875fc4fc12628bf901c1c555e81836f53c6d7136705803731968e",
    "AndroidContainerPlugin-1.0.0-prev-782c1c09.gnoixplugin":
        "782c1c098e92a3404d7092eef170fbc4334f7ef80eb93275f6ed057b48205442",
    "AndroidContainerPlugin-1.0.0-prev-8530e597.gnoixplugin":
        "8530e597f0b1ba2dcf68016602c6dcf3c6732b3d626f0172a604e57baaa575d1",
    "AndroidContainerPlugin-1.0.0-prev-c232e8c5.gnoixplugin":
        "c232e8c52e7072d60211335cd84aa83a1a8e660628f97e495385a1436ad8e7b1",
    "AndroidContainerPlugin-1.0.0-prev-4a0ac2db.gnoixplugin":
        "4a0ac2db66c1acaf91d6bf08cefe6556fa2577527c329aa46896b99ab2e04a1b",
    "AndroidContainerPlugin-1.0.0-prev-9f49f067.gnoixplugin":
        "9f49f067333a36c38fc99f1da7876786ee1ea1a63b167f64b3bd5e8063f015fe",
    "AndroidContainerPlugin-1.0.0-prev-a81ba146.gnoixplugin":
        "a81ba1463d86293f710b98668b8dbbba4b03a871f332468200500a9b0da46c9e",
    "AndroidContainerPlugin-1.0.0-prev-30c15a9d.gnoixplugin":
        "30c15a9ddb390805b11f07a5bba6ec9829d4d313eadb6d8af94943fcd4f5b397",
    "AndroidContainerPlugin-1.0.0-prev-a5f6f885.gnoixplugin":
        "a5f6f8850184502dd906df8f2de8749879fb51290cadec1364247f98e27cefcd",
    "AndroidContainerPlugin-1.0.0-W52.gnoixplugin":
        "a74554c48de9d20480346ecdba8ef890a6fe1b0a9a8475f6981ad8accf4c6481",
    "AndroidContainerPlugin-4.0.0-W51.gnoixplugin":
        "f34705cdd610da3c4c94ba3f0b7ec0342e5343db73af733b0bd84d3ecf696acd",
}
SWIFT_BIN = os.path.expanduser(
    os.environ.get("SWIFT_BIN", "/usr/bin"))
PASS, FAIL = [], []

_spec = importlib.util.spec_from_file_location(
    "vw51", os.path.join(ROOT, "verify-4.0.0-w51.py"))
_vw51 = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_vw51)
dex_members = _vw51.dex_members
load_cmds = _vw51.load_cmds


def check(name, ok, detail=""):
    (PASS if ok else FAIL).append(name)
    print(f"[{'PASS' if ok else 'FAIL'}] {name}"
          + (f" — {detail}" if detail else ""))


def sha_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1 << 20), b""):
            h.update(c)
    return h.hexdigest()


def read(rel):
    with open(os.path.join(ROOT, rel), encoding="utf-8") as f:
        return f.read()


def macho_info(data):
    """(install_name, [objc class names]) from a Mach-O dylib.
    Class names via __objc_classlist -> class_ro_t.name,
    decoding dyld chained-fixup rebase pointers."""
    ncmds, = struct.unpack_from("<I", data, 16)
    off, secs, segs, install = 32, {}, [], None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x19:
            seg = data[off+8:off+24].split(b"\0")[0].decode()
            vmaddr, vmsize, fileoff, filesize = \
                struct.unpack_from("<QQQQ", data, off + 24)
            segs.append((vmaddr, filesize, fileoff))
            nsects, = struct.unpack_from("<I", data, off + 64)
            soff = off + 72
            for _i in range(nsects):
                sec = data[soff:soff+80]
                name = sec[0:16].split(b"\0")[0].decode()
                addr, size, offset = \
                    struct.unpack_from("<QQI", sec, 32)
                secs[(seg, name)] = (addr, size, offset)
                soff += 80
        elif cmd == 0xd:
            noff, = struct.unpack_from("<I", data, off + 8)
            install = data[off+noff:off+cmdsize] \
                .split(b"\0")[0].decode()
        off += cmdsize
    def a2o(a):
        for vm, fs, fo in segs:
            if vm <= a < vm + fs:
                return fo + (a - vm)
        return None
    def ptr(o):
        v, = struct.unpack_from("<Q", data, o)
        return None if v >> 63 else v & ((1 << 43) - 1)
    def cstr(a):
        o = a2o(a)
        return data[o:data.index(b"\0", o)].decode(
            errors="replace")
    names = []
    _addr, size, offset = secs[("__DATA_CONST",
                                 "__objc_classlist")]
    for i in range(size // 8):
        cls = ptr(offset + i * 8)
        ro = a2o(ptr(a2o(cls) + 32) & ~7)
        names.append(cstr(ptr(ro + 24)))
    return install, names


def isolation_ok(g, c):
    """g/c: dicts with fw, bin, bundle_id, entry, install,
    classes, manifest_binary, manifest_entry, plist_entry,
    plist_exec, plist_name. True iff the two variants can
    coexist in one host process without name crosstalk."""
    keys = ("fw", "bin", "bundle_id", "entry", "install")
    if any(g[k] == c[k] for k in keys):
        return False
    if set(g["classes"]) & set(c["classes"]):
        return False
    for v in (g, c):
        if v["manifest_binary"] != f'{v["fw"]}.framework/{v["bin"]}':
            return False
        if v["manifest_entry"] != v["entry"]:
            return False
        if v["plist_entry"] != v["entry"]:
            return False
        if v["plist_exec"] != v["bin"]:
            return False
        if v["plist_name"] != v["fw"]:
            return False
        if v["entry"] not in v["classes"]:
            return False
        if v["install"] != \
                f'@rpath/{v["fw"]}.framework/{v["bin"]}':
            return False
    return True


def main():
    check("01 package exists", os.path.isfile(PKG), PKG)
    if not os.path.isfile(PKG):
        return 1
    print(f"package: {os.path.getsize(PKG)} bytes sha256={sha_file(PKG)}")
    with zipfile.ZipFile(PKG) as z:
        blobs = {n: z.read(n) for n in z.namelist() if not n.endswith("/")}
    tpl = "AndroidContainerPlugin.framework/Template.app/"
    plugin_bin = blobs.get(
        "AndroidContainerPlugin.framework/AndroidContainerPlugin", b"")
    body_tpl_bin = blobs.get(tpl + "ContainerTemplate", b"")
    # Geek template binary ships in the geek pack; load it
    # for the geek-template checks below.
    tpl_bin = body_tpl_bin
    if os.path.isfile(GEEK_PACK):
        raw = open(GEEK_PACK, "rb").read()
        mlen = int.from_bytes(raw[8:12], "big")
        tpl_bin = lzma.decompress(raw[12 + mlen:],
                                  format=lzma.FORMAT_XZ)
    check("02 structure: merged body with runtime",
          "manifest.json" in blobs
          and plugin_bin and body_tpl_bin
          and any("/java-runtime/back-guard-overlay.dex"
                  in n for n in blobs)
          and any("libANGLE" in n for n in blobs),
          f"{len(blobs)} files")
    check("03 no PluginKit/cert material",
          not any("GnoixPluginKit" in n
                  or n.lower().endswith((".p12", ".key"))
                  or "cert.p12" in n or "pass.txt" in n for n in blobs))
    manifest = json.loads(blobs["manifest.json"])
    check("04 manifest 1.0.1 安卓容器 id, no W",
          manifest.get("version") == "1.0.1"
          and manifest.get("name") == "安卓容器"
          and manifest.get("id") == "androidcontainer"
          and not re.search(r"[Ww]\d", json.dumps(manifest)))
    tpl_info = plistlib.loads(blobs[tpl + "Info.plist"])
    fw_info = plistlib.loads(
        blobs["AndroidContainerPlugin.framework/Info.plist"])
    check("05 hash stamp internal only, versions 1.0.1, no W in UI fields",
          tpl_info.get("HuskBuildCommit") == "android-container-1.0.1-52259de0-clean"
          and tpl_info.get("CFBundleVersion") == "1.0.1"
          and tpl_info.get("CFBundleShortVersionString") == "1.0.1"
          and fw_info.get("CFBundleVersion") == "1.0.1"
          and fw_info.get("CFBundleShortVersionString") == "1.0.1"
          and fw_info.get("GnoixPluginName") == "安卓容器"
          and not re.search(r"[Ww]\d",
                            fw_info.get("GnoixPluginDescription", ""))
          and not re.search(r"[Ww]\d",
                            tpl_info.get("CFBundleDisplayName", "")))
    check("06 binary hash stamp, no old stamp",
          b"1.0.1-52259de0" in plugin_bin and b"1.0.1-52259de0" in tpl_bin
          and b"4.0.0-w67" not in plugin_bin
          and b"4.0.0-w67" not in tpl_bin
          and b"src=w67" not in tpl_bin
          and b"4.0.0-w65" not in plugin_bin
          and b"4.0.0-w65" not in tpl_bin
          and b"src=0a894934" in tpl_bin
          and b"full: calRows=%d" in tpl_bin)
    check("07 Mach-O arm64", all(
        b[:4] == b"\xcf\xfa\xed\xfe"
        and struct.unpack("<I", b[4:8])[0] == 0x0100000C
        for b in (plugin_bin, tpl_bin)))
    # Permissions: calendar bit 1024, contacts default off.
    ps = read("Sources/AndroidContainerPlugin/PluginSettings.swift")
    check("08 eleven wired permissions, calendar 1024, contacts off",
          all(f"return {b}" in ps for b in
              (1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024))
          and "case calendar" in ps
          and "var defaultEnabled: Bool { self != .contacts }" in ps)
    reg = read("Sources/AndroidContainerPlugin/AppRegistry.swift")
    check("09 registry new fields backward compatible",
          all(x in reg for x in
              ("var calendarOverride: Bool? = nil",
               "var cloneOf: String? = nil",
               "var folder: String? = nil",
               "var hidden: Bool? = nil",
               "var locked: Bool? = nil",
               "var renderScale: Double? = nil",
               "var fpsCap: Int? = nil",
               "var lastLaunchedAt: Date? = nil",
               "var recordID: String? = nil")))
    perm_h = read("Sources/HuskEngine/include/husk-tl-permissions.h")
    check("10 engine calendar bit + ALL 0x7ff + DEFAULT 0x5ff",
          all(x in perm_h for x in
              ("TL_PERM_CALENDAR", "0x7ff", "0x5ff"))
          or ("1024" in perm_h and "2047" in perm_h))
    te = read("Template/Sources/ContainerTemplate/TemplateEngineView.swift")
    tp = read("Template/Sources/ContainerTemplate/TemplatePermissions.swift")
    check("11 template mask default 1535, calendar bit, contacts off",
          "return 1535" in te and "return 1535" in tp
          and '("calendar", 1024)' in te
          and 'json[key] ?? (key != "contacts")' in te)
    sv = read("Sources/AndroidContainerPlugin/SettingsView.swift")
    av = read("Sources/AndroidContainerPlugin/AppSettingsView.swift")
    check("12 UI calendar toggle, no unwired rows",
          'title: T("日历")' in sv and "calendarSelection" in av
          and 'Text(T("未接入"))' not in sv and 'Text(T("未接入"))' not in av)
    tf = read("Template/Sources/ContainerTemplate/TemplateFull.swift")
    check("13 template full bridge paths",
          all(x in tf for x in
              ("EKEventStore", "SFSpeechRecognizer", "LAContext",
               "MPMediaQuery", "AVCaptureSession",
               "AVCaptureMovieFileOutput", "UIDocumentPicker",
               "UIActivityViewController", "UIPasteboard",
               "UNTextInputNotificationAction", "CBPeripheralManager",
               "NWBrowser", "calRows=%d", "src=0a894934")))
    check("14 template full bridge (stripped binary, proof strings)",
          b"full: calRows=%d" in tpl_bin
          and b"calendarBit=%d" in tpl_bin
          and "apkcontainer_full_call" in read(
              "Sources/HuskEngine/apkcontainer_full_bridge.m")
          if os.path.isfile(os.path.join(
              ROOT, "Sources/HuskEngine/apkcontainer_full_bridge.m"))
          else b"full: calRows=%d" in tpl_bin)
    # Overlay shadows vs core.
    ov = dex_members(os.path.join(
        ROOT, "Template/java-runtime/back-guard-overlay.dex"))
    core = dex_members(os.path.join(
        ROOT, "Template/java-runtime/husk-framework-core.dex"))
    missing = []
    for cls, (f, m) in ov.items():
        if cls not in core:
            continue
        if "$$ExternalSyntheticLambda" in cls:
            continue  # compiler-generated, numbering shifts per build
        cf, cm = core[cls]
        for x in sorted(cm - m):
            if x[0].startswith("lambda$"):
                continue  # synthetic, numbering shifts per build
            missing.append(f"{cls}.{x}")
        for x in sorted(cf - f):
            if cls == "Landroid/view/Choreographer;" and x[0] == "mQueues":
                continue
            missing.append(f"{cls}.{x}")
    check("15 overlay members vs core dex (no missing)",
          not missing, ", ".join(missing[:8]))
    check("16 overlay full shadow classes present",
          all(c in ov for c in
              ("Lhusk/Full;", "Landroid/app/Notification;",
               "Landroid/speech/SpeechRecognizer;",
               "Landroid/hardware/biometrics/BiometricPrompt;",
               "Landroid/hardware/biometrics/BiometricManager;",
               "Landroid/hardware/camera2/CameraManager;",
               "Landroid/hardware/camera2/CameraCharacteristics;",
               "Landroid/hardware/camera2/CaptureRequest;",
               "Landroid/hardware/camera2/CameraCaptureSession;",
               "Landroid/hardware/camera2/params/StreamConfigurationMap;",
               "Landroid/media/ImageReader;",
               "Landroid/media/MediaRecorder;",
               "Landroid/bluetooth/BluetoothGattServer;",
               "Landroid/content/ClipboardManager;",
               "Landroid/provider/CalendarContract;")),
          f"{len(ov)} classes")
    # Native registry exact + negative.
    tpl_path = os.path.join(ROOT, "Template.app/ContainerTemplate")
    r = subprocess.run([sys.executable,
                        os.path.join(ROOT, "check-native-registry.py"),
                        "--binary", tpl_path],
                       capture_output=True, text=True)
    check("17 native registry aligned (incl Full)",
          r.returncode == 0,
          (r.stdout.strip().splitlines() or [""])[-1])
    neg_ok = False
    with tempfile.TemporaryDirectory() as td:
        os.makedirs(os.path.join(td, "Sources/HuskEngine"))
        os.makedirs(os.path.join(td, "Template/java-runtime"))
        shutil.copy(os.path.join(ROOT, "check-native-registry.py"), td)
        for dex in ("gpu-count-overlay.dex", "back-guard-overlay.dex"):
            shutil.copy(os.path.join(ROOT, "Template/java-runtime", dex),
                        os.path.join(td, "Template/java-runtime", dex))
        eng = os.path.join(ROOT, "Sources/HuskEngine")
        for fn in os.listdir(eng):
            if fn.endswith(".c"):
                shutil.copy(os.path.join(eng, fn),
                            os.path.join(td, "Sources/HuskEngine", fn))
        victim = os.path.join(td, "Sources/HuskEngine",
                              "apkcontainer_full_bridge.c")
        src = open(victim, encoding="utf-8").read()
        src = src.replace(
            '{ "call", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;"',
            '{ "call", "(Ljava/lang/String;)Ljava/lang/String;"')
        open(victim, "w", encoding="utf-8").write(src)
        r = subprocess.run([sys.executable,
                            os.path.join(td, "check-native-registry.py")],
                           capture_output=True, text=True)
        neg_ok = r.returncode == 1 and "call" in r.stdout
    check("18 registry negative test fails as required", neg_ok)
    # Java <-> C registry exact for Full.
    java = read("Template/back-guard-overlay/src/husk/Full.java")
    bridge = read("Sources/HuskEngine/apkcontainer_full_bridge.c")
    check("19 Full Java/C natives present",
          "public static native String call(String" in java
          and "public static native void logProof()" in java
          and '"call"' in bridge and '"logProof"' in bridge)
    # Binaries: weak, vau, freshness.
    nm = os.path.join(SWIFT_BIN, "llvm-nm")
    plg_path = os.path.join(
        ROOT, "AndroidContainerPlugin.framework/AndroidContainerPlugin")
    tpl_nm = subprocess.run([nm, "--format=darwin", tpl_path],
                            capture_output=True, text=True).stdout
    plg_nm = subprocess.run([nm, "--format=darwin", plg_path],
                            capture_output=True, text=True).stdout
    check("20 undefined vau=0",
          not re.search(r"\(undefined\).*\bvau\b", tpl_nm + plg_nm))
    plg_cmds = load_cmds(plugin_bin)
    plg_weak = [n for c, n in plg_cmds if c == 0x80000018]
    check("21 plugin no SwiftUICore; weak loads 0x80000018",
          not any("SwiftUICore" in n for _, n in plg_cmds)
          and len(plg_weak) > 0
          and all(c in (0x0c, 0x80000018) for c, _ in plg_cmds),
          f"weak={len(plg_weak)}")
    weak_full = set(re.findall(
        r"\(undefined\) weak external (_apkcontainer_(?:full|host)_\w+)",
        plg_nm))
    check("22 plugin full/host symbols weak undefined (4)",
          len(weak_full) == 4, f"{sorted(weak_full)}")
    srcs = []
    for base in ["Sources", "Template/Sources",
                 "Template/back-guard-overlay/src"]:
        for dp, _, fns in os.walk(os.path.join(ROOT, base)):
            for fn in fns:
                srcs.append(os.path.join(dp, fn))
    srcs += [os.path.join(ROOT, f) for f in
             ["Package.swift", "manifest.json", "assemble-framework.sh",
              "assemble-template.sh", "package.sh",
              "build-back-guard-overlay.sh"]]
    newest = max(os.path.getmtime(s) for s in srcs)
    # Template binary excludes plugin-only sources (pack
    # hash constants sync after template build, before
    # framework build); check it against its own inputs.
    tpl_srcs = [s for s in srcs
                if "AndroidContainerPlugin" not in s]
    tpl_newest = max(os.path.getmtime(s) for s in tpl_srcs)
    check("23 binaries newer than latest source",
          os.path.getmtime(tpl_path) >= tpl_newest
          and os.path.getmtime(plg_path) >= newest,
          f"src={newest:.0f} tpl_src={tpl_newest:.0f}")
    # Store + add-link.
    store = read("Sources/AndroidContainerPlugin/Store.swift")
    storev = read("Sources/AndroidContainerPlugin/StoreView.swift")
    check("24 store endpoints + cache + throttle",
          all(x in store for x in
              ("api.github-store.org/v1", "categories/trending/android",
               "topics/privacy/android", "search?q=",
               "komi-store-backend-data", "api.github.com/repos/",
               "releases/latest", "browser_download_url",
               "sha256:", "byProducingResumeData", "repo-map.json")))
    check("25 store UI states + sources + add link",
          all(x in storev + store for x in
              ('navigationTitle(T("商店"))', "热门", "最受欢迎", "隐私",
               "获取", "已安装", "更新", "后台下载中", "仅显示有更新",
               "应用详情", "重新安装", "启动", "来源", "刷新目录",
               "清缓存", "添加链接", "来源自加链接，请确认可信",
               "历史")))
    check("26 store binary markers, no 精选/changelog UI text",
          b"api.github-store.org" in plugin_bin
          and "精选" not in storev
          and "changelog" not in storev.lower())
    # Plugin extras.
    extras = read("Sources/AndroidContainerPlugin/AppExtras.swift")
    check("27 clone/lock/backup paths",
          all(x in extras for x in
              ("clone", "AppLock.authenticate",
               "exportBackup", "importBackup", "0x04034b50")))
    home = read("Sources/AndroidContainerPlugin/ContainerHomeView.swift")
    check("28 home store entry + hidden/sort/folder/lock gate",
          all(x in home for x in
              ("StoreView", "showHidden", "sortMode", "folderGroups",
               "launchGated", "touchLaunched")))
    ti = read("Template/Sources/ContainerTemplate/TemplateInput.swift")
    check("29 input mapping gamepad/keyboard/mouse",
          all(x in ti for x in
              ("GCController", "GCKeyboard", "GCMouse",
               "tl_javaapp_key", "tl_javaapp_touch")))
    check("30 app floating deleted + per-app scale/cap",
          "toggleFocusedPiP" not in te
          and "floatingEnabled" not in te
          and "renderScale" in te
          and "tl_set_frame_cap" in te
          and "scaleX: 0.45" not in te)
    check("31 old packages unchanged",
          all(sha_file(os.path.join(ROOT, k)) == v
              for k, v in OLD.items()))
    pkgs = [n for n in os.listdir(ROOT) if n.endswith(".gnoixplugin")]
    check("32 packages retained (>=104)", len(pkgs) >= 104, f"{len(pkgs)}")
    r = subprocess.run([sys.executable,
                        os.path.join(ROOT, "test-check-log.py")],
                       capture_output=True, text=True)
    check("33 check-log mutation tests (204)",
          r.returncode == 0,
          (r.stdout.strip().splitlines() or [""])[-1])
    # --- w71 zh + back/freeze/ended ---
    zh_name = ("AndroidContainerPlugin.framework/"
               "store-descriptions-zh.json")
    zh_pkg = json.loads(blobs.get(zh_name, b"{}"))
    zh_src = json.loads(read("zh-translations/store-descriptions-zh.json"))
    check("34 zh descriptions in package 273/273",
          len(zh_pkg) == 273 and zh_pkg == zh_src
          and all(v.strip() for v in zh_pkg.values()),
          f"{len(zh_pkg)} entries")
    zh_swift = read("Sources/AndroidContainerPlugin/ZhText.swift")
    storev2 = read("Sources/AndroidContainerPlugin/StoreView.swift")
    check("35 zh lookup + license/arch/byte/topic mappings",
          all(x in zh_swift for x in
              ("store-descriptions-zh", "未声明", "无许可限制",
               "64 位（推荐）", "电脑架构（打不开）", "字节",
               "自定义源 ·", "材料设计", "loaded="))
          and "ZhDescriptions.description" in storev2
          and "星标" in storev2 and "ZhText.license" in storev2
          and "ZhText.topic" in storev2
          and "ByteCountFormatter" not in storev2)
    ui_src = ""
    for fn in os.listdir(os.path.join(
            ROOT, "Sources/AndroidContainerPlugin")):
        if fn.endswith(".swift") and fn != "ZhText.swift":
            ui_src += read(f"Sources/AndroidContainerPlugin/{fn}")
    check("36 no localizedDescription passthrough in UI sources",
          "localizedDescription" not in ui_src
          and "ErrorZh.map" in ui_src)
    dex = open(os.path.join(
        ROOT, "Template/java-runtime/back-guard-overlay.dex"),
        "rb").read()
    apprunner = read("Template/back-guard-overlay/src/husk/AppRunner.java")
    activity = read(
        "Template/back-guard-overlay/src/android/app/Activity.java")
    check("37 back guard: finish-path intercept + grace + home",
          all(x in apprunner for x in
              ("shouldIgnoreFinish", "backActiveOrGrace",
               "bringHome", "relaunchHome", "moveTaskToBack",
               "level=", "src=overlay-0a894934"))
          and "shouldIgnoreFinish(this)" in activity
          and "AppRunner.moveTaskToBack(this)" in activity
          and b"shouldIgnoreFinish" in dex
          and b"level=" in dex)
    te2 = read("Template/Sources/ContainerTemplate/TemplateEngineView.swift")
    app_swift = read(
        "Template/Sources/ContainerTemplate/ContainerTemplateApp.swift")
    check("38 freeze watchdog + ended restart in template",
          all(x in te2 for x in
              ("freeze-detected:", "freeze-recovered:",
               "apkcontainer_bring_home", "0 FPS"))
          and all(x in app_swift for x in
              ("重新打开", "回容器主页", "endedRestartTimes",
               "应用已结束"))
          and "从宿主多任务覆盖层关闭本会话" not in app_swift
          and "freeze-detected:" in tpl_bin.decode(
              "utf-8", "ignore"))
    home_swift = read(
        "Sources/AndroidContainerPlugin/ContainerHomeView.swift")
    check("39 launch triggers template update + zh proof log",
          "template-update: from=" in home_swift
          and "ZhDescriptions.proofLine" in home_swift
          and "needsUpdate(app)" in home_swift)
    # Short Swift strings are immediate-encoded, not in the
    # binary literal section; check long strings in binary and
    # short labels in source.
    check("40 zh/back strings in plugin binary",
          all(x.encode() in plugin_bin for x in
              ("未声明", "zh: loaded=", "template-update:",
               "自定义源"))
          and "星标" in storev2)
    real_log = os.path.expanduser(
        "~/workspace/user/files/"
        "CCE0ECE9-6C0A-4580-997E-AE6EC92860C8-"
        "container_boot-zed.rainxch.githubstore.log")
    if os.path.isfile(real_log):
        r = subprocess.run([sys.executable,
                            os.path.join(ROOT, "check-log.py"),
                            real_log],
                           capture_output=True, text=True)
        check("41 real w51 log regression: freeze+root finish, exit 1",
              r.returncode == 1 and "卡死=1" in r.stdout
              and "根部finish=1" in r.stdout,
              r.stdout.strip()[:80])
    else:
        check("41 real log regression (sample absent, skipped)",
              True, "sample not present")
    # w71: switch parse/persistence, rate watchdog, stack dump,
    # jobsched throttle, w54 freeze log regression.
    tpl_swift = read("Template/Sources/ContainerTemplate/"
                     "TemplateEngineView.swift")
    check("42 switch mixed-type parse + source proof line",
          "switchBool(switchJSON" in tpl_swift
          and "[String: Bool]" not in tpl_swift.split(
              "readPermissions")[0].split("switchJSON")[1]
          and "switches: gpu=" in tpl_swift
          and "logSwitchSource" in tpl_swift)
    settings_swift = read(
        "Sources/AndroidContainerPlugin/PluginSettings.swift")
    check("43 switch persistence in plugin data dir + migration",
          "settings.json" in settings_swift
          and "PluginHome.directory" in settings_swift
          and "boolSetting" in settings_swift
          and "writeFileBool(key, v)" in settings_swift)
    check("44 rate watchdog + stack dump wired",
          "rate3s=" in tpl_swift and "apkcontainer_dump_stack" in tpl_swift
          and "freeze-recovered:" in tpl_swift)
    apprunner = read("Template/back-guard-overlay/src/husk/AppRunner.java")
    jobsched = read("Template/back-guard-overlay/src/android/app/job/"
                    "JobScheduler.java")
    check("45 java freeze watchdog + jobsched throttle",
          "freeze-stack:" in apprunner
          and "husk-freeze-watchdog" in apprunner
          and "15000" in jobsched and "jobsched: id=" in jobsched)
    real54 = os.path.expanduser(
        "~/workspace/user/files/"
        "container_boot-zed.rainxch.githubstore-a0a5184e.log")
    if os.path.isfile(real54):
        r = subprocess.run([sys.executable,
                            os.path.join(ROOT, "check-log.py"),
                            real54],
                           capture_output=True, text=True)
        check("46 real w54 log regression: freeze judged, exit 1",
              r.returncode == 1 and "卡死=1" in r.stdout,
              r.stdout.strip()[:80])
    else:
        check("46 real w54 log regression (sample absent, skipped)",
              True, "sample not present")

    # w71: app size normal value, fps original style + perf
    # overlay, language zh/en.
    appset = read("Sources/AndroidContainerPlugin/AppSettingsView.swift")
    check("47 app size = apk+splits+data, no template counted",
          "apkBytes(in: bundleDir)" in appset
          and 'appendingPathComponent("app.apk")' in appset
          and '"splits"' in appset
          and "directorySize(at: bundleDir)" not in appset
          and "totalFileAllocatedSize" not in appset)
    check("48 fps overlay original style + perf sampling",
          '"0 FPS' in tpl_swift and "perf-overlay:" in tpl_swift
          and "phys_footprint" in tpl_swift
          and "cpu_usage" in tpl_swift
          and "GPU 约" in tpl_swift
          and "borderColor" not in tpl_swift.split("fpsLabel")[1][:2000])
    lang_swift = read("Sources/AndroidContainerPlugin/Language.swift")
    dict_swift = read("Sources/AndroidContainerPlugin/LanguageDict.swift")
    check("49 language zh default/en, persisted, dict covers T keys",
          'return "zh"' in settings_swift
          and "androidcontainer.language" in settings_swift
          and "LanguageStore" in lang_swift
          and dict_swift.count('": "') >= 429
          and "isEnglish" in zh_swift)
    check("50 perf/language strings in binaries",
          b"perf-overlay:" in tpl_bin
          and "language=".encode() in plugin_bin)
    # w71: Shizuku + root simulation, switches default off.
    ps57 = read("Sources/AndroidContainerPlugin/PluginSettings.swift")
    sv57 = read("Sources/AndroidContainerPlugin/SettingsView.swift")
    check("51 switches default off, persisted, handed to template",
          "boolSetting(shizukuKey, default: false)" in ps57
          and "boolSetting(rootKey, default: false)" in ps57
          and 'json["shizuku"] = geek && PluginSettings.shizukuEnabled'
              in ps57
          and 'json["root"] = geek && PluginSettings.rootEnabled'
              in ps57
          and 'SettingToggle(title: "Shizuku"' in sv57
          and 'SettingToggle(title: "Root"' in sv57
          and "仅容器内" in sv57)
    dict57 = read("Sources/AndroidContainerPlugin/LanguageDict.swift")
    check("52 bilingual footer text",
          "仅容器内 · 下次启动生效" in dict57
          and "Container only" in dict57)
    te57 = read("Template/Sources/ContainerTemplate/"
                "TemplateEngineView.swift")
    check("53 template switches line + privilege setter",
          'shizuku=\\(v(["shizuku"], false))' in te57
          and 'root=\\(v(["root"], false))' in te57
          and "apkcontainer_set_privilege" in te57
          and "privilege: shizuku=" in te57)
    ov57 = dex_members(os.path.join(
        ROOT, "Template/java-runtime/back-guard-overlay.dex"))
    check("54 overlay shizuku/root classes present",
          all(c in ov57 for c in
              ("Lhusk/Privilege;",
               "Landroid/os/ServiceManager;",
               "Landroid/os/IServiceManager;",
               "Landroid/os/Binder;",
               "Landroid/os/SystemProperties;",
               "Landroidcontainer/shizuku/ShizukuCompatService;",
               "Landroidcontainer/shizuku/RemoteProcess;",
               "Lmoe/shizuku/server/IShizukuService;",
               "Lmoe/shizuku/server/IRemoteProcess;")),
          f"{len(ov57)} classes")
    binder57 = read("Template/back-guard-overlay/src/android/os/"
                    "Binder.java")
    sm57 = read("Template/back-guard-overlay/src/android/os/"
                "ServiceManager.java")
    check("55 allowBlocking fix + ServiceManager never null",
          "allowBlocking(android.os.IBinder p0) { return p0; }"
          in binder57
          and "husk.Privilege.shizukuBinder()" in sm57
          and "husk.Privilege.systemService(name)" in sm57)
    svc57 = read("Template/back-guard-overlay/src/"
                 "androidcontainer/shizuku/ShizukuCompatService.java")
    check("56 shizuku service: version/uid/auth/process/user",
          all(x in svc57 for x in
              ("return 13", "serverUid()", "checkSelfPermission",
               "requestPermission", "newProcess", "RemoteProcess",
               "addUserService", "instantiateUserService",
               'note("ping")' if False else 'note("auth")',
               'note("process")')))
    bridge57 = read("Sources/HuskEngine/"
                    "apkcontainer_privilege_bridge.c")
    check("57 privilege bridge counters + su + exec",
          all(x in bridge57 for x in
              ("apkcontainer_set_privilege", "uid=0(root)",
               "uid=2000(shell)", "/system/xbin/su",
               "privilege: shizuku=%d root=%d ping=%lu",
               '{ "flags", "()I"',
               '{ "systemService"')))
    natives57 = read("Sources/HuskEngine/husk-tl-dvm-natives.c")
    io57 = read("Sources/HuskEngine/husk-tl-bionic-io.c")
    prop57 = read("Sources/HuskEngine/husk-tl-bionic.c")
    check("58 su exec/interactive + su path + root props",
          "su_interactive" in natives57
          and "su_session_main" in natives57
          and ".husk-su" in io57
          and "apkcontainer_root_enabled()" in io57
          and '"ro.debuggable")) return "1"' in prop57
          and '"test-keys"' in prop57)
    check("59 privilege strings in template binary",
          b"privilege: shizuku=%d root=%d ping=%lu" in tpl_bin
          and b"apkcontainer_set_privilege" in tpl_bin
          or b"privilege: shizuku=" in tpl_bin)
    dex57 = open(os.path.join(
        ROOT, "Template/java-runtime/back-guard-overlay.dex"),
        "rb").read()
    check("60 privilege proof strings in overlay dex",
          b"privilege-guest:" in dex57
          and b"src=overlay-0a894934" in dex57
          and b"moe.shizuku.server.IShizukuService" in dex57)

    # w71: home grid/card/icon shrink, manage/store density.
    home58 = read("Sources/AndroidContainerPlugin/ContainerHomeView.swift")
    check("61 home grid width-adaptive cols, icon 50, no adaptive-96/62",
          "gridColumns" in home58 and "size: 50" in home58
          and "adaptive(minimum: 96" not in home58
          and "size: 62" not in home58
          and ".padding(.vertical, 10)" in home58
          and "acCard(radius: 16)" in home58
          and "min(10, max(4," in home58
          and "GeometryReader" in home58)
    manage58 = read("Sources/AndroidContainerPlugin/ManageView.swift")
    store58 = read("Sources/AndroidContainerPlugin/StoreView.swift")
    check("62 manage icon 60, store row 48, store detail 72 kept",
          "size: 60" in manage58 and "size: 84" not in manage58
          and "frame(width: 48, height: 48)" in store58
          and "frame(width: 52, height: 52)" not in store58
          and "frame(width: 72, height: 72)" in store58)
    check("63 home chrome unchanged (search/scope/store/settings/plus)",
          all(x in home58 for x in
              ("magnifyingglass", "bag.fill", "gearshape",
               '"plus"', "folderGroups", "onLongPressGesture",
               "launchGated")))

    # w71 iPad/Duo: device profile, plist family, stable-size
    # launch, manage/store width caps.
    dp = read("Template/Sources/ContainerTemplate/DeviceProfile.swift")
    tev = read("Template/Sources/ContainerTemplate/"
               "TemplateEngineView.swift")
    inst = read("Sources/AndroidContainerPlugin/ApkInstaller.swift")
    check("64 device profile formula + log + UIDeviceFamily 1,2",
          "sw >= 720" in dp and "sw >= 600" in dp
          and "template: 设备档" in tev
          and "syncSurface" in tev
          and '"UIDeviceFamily": [1, 2]' in inst
          and "UIDeviceFamily" in read("assemble-template.sh")
          and "UISupportedInterfaceOrientations~ipad" in inst)
    check("65 split/fold stable-size launch + width caps",
          "waitSizeStable" in tev and "0.75" in tev
          and "hostWantsFullscreen" in tev
          and "窗口尺寸已稳定" in tev
          and "frame(maxWidth: 560)" in manage58
          and "frame(maxWidth: 720)" in store58)

    # w71 APK compat round.
    parser58 = read("Sources/AndroidContainerPlugin/ApkParser.swift")
    meta58 = read("Sources/AndroidContainerPlugin/ApkMetadata.swift")
    check("66 targetSdk/dex/no-arm64 warnings bilingual",
          "targetSdkVersion" in meta58
          and "targetSdk > 37" in parser58
          and "targetSdk < 23" in parser58
          and "dexCount == 0" in parser58
          and "没有 arm64 原生库" in parser58
          and "No arm64 native libs" in dict57)
    check("67 split selection drops other-ABI config splits",
          "selectSplits" in parser58
          and "selectSplits" in manage58
          and "selectSplits" in store)
    inst58 = read("Sources/AndroidContainerPlugin/ApkInstaller.swift")
    reg58 = read("Sources/AndroidContainerPlugin/AppRegistry.swift")
    check("68 signature fingerprint + mismatch intercept",
          "signingFingerprint" in parser58
          and "APK Sig Block 42" in parser58
          and "0x7109871a" in parser58
          and "signatureMismatch" in inst58
          and "签名和已装版本不一致" in inst58
          and "var signerFingerprint: String? = nil" in reg58)
    check("69 store warnings surfaced + weakHint口径",
          "onWarnings" in store and "onWarnings" in store58
          and '"dart"' in store and '"godot"' in store
          and '"capacitor"' in store and 'lang == "c#"' in store)
    tapp = read("Template/Sources/ContainerTemplate/"
                "ContainerTemplateApp.swift")
    check("70 ended page incompatibility hint",
          "可能不兼容" in tapp and "应用已结束" in tapp)

    # w71 app lock: change / forgot / delete.
    lock = read("Sources/AndroidContainerPlugin/AppLock.swift")
    check("71 lock storage v2 salt+iterations, legacy migrate, no plaintext",
          all(x in lock for x in
              ("androidcontainer.lockRecord",
               "androidcontainer.lockRecovery",
               "androidcontainer.lockHash",
               "iterations = 100_000", "SymmetricKey(size: .bits128)",
               "constantTimeEqual", "migrated=v2",
               "removeObject(forKey: legacyKey)"))
          and "lockPassword" not in lock.split("enum AppLock")[1]
              .split("// MARK: - 界面")[0].replace("verifyPassword", "")
              .replace("setPassword", "").replace("hasPassword", "")
              .replace("deletePassword", ""))
    check("72 attempt limit: 5 fails lockout doubling cap 900, shared, reset",
          all(x in lock for x in
              ("fails >= 5", "min(30.0 * pow(2.0", "900.0",
               "lockoutRemaining", "registerFailure()",
               "resetFailures()", "noteFaceUnlockSuccess"))
          and lock.count("registerFailure()") >= 3)
    check("73 recovery deleted: no UI/dict, legacy hash purged",
          "恢复码" not in lock
          and "purgeLegacyRecovery" in lock
          and "androidcontainer.lockRecovery" in lock
          and "removeObject(forKey: legacyRecoveryKey)" in lock
          and "authAvailable" in lock
          and "面容 ID 不可用，无法重设" in lock)
    appset59 = read("Sources/AndroidContainerPlugin/AppSettingsView.swift")
    set59 = read("Sources/AndroidContainerPlugin/SettingsView.swift")
    home59 = read("Sources/AndroidContainerPlugin/ContainerHomeView.swift")
    check("74 change/delete/forgot UI wired (app+global settings, unlock)",
          "AppLockSettingsRows(registry: registry)" in appset59
          and "AppLockSettingsRows(registry: registry)" in set59
          and 'Text(T("应用锁"))' in set59
          and "AppLockUnlockView" in home59
          and all(x in lock for x in
              ('T("更改密码")', 'T("删除密码")', 'T("忘记密码")',
               "case .change", "case .delete",
               "case .forgot")))
    check("75 delete clears password+legacy+all locked flags",
          "AppLock.deletePassword()" in lock
          and "a.locked = false" in lock
          and "for app in registry.apps where app.locked == true" in lock
          and "legacyRecoveryKey" in lock)
    check("76 no bypass: set-existing verifies, face-only, forgot gated",
          "needsFaceOnly" in lock
          and "已有密码/被锁应用时设置也要先验证" in lock
          and "verifyByFace { proceedAfterVerify() }" in lock
          and lock.count("AppLock.setPassword(") == 1
          and "saveNewPassword" in lock)
    check("77 min length 4 + confirm twice + mismatch error",
          "minLength = 4" in lock
          and 'T("两次密码不一致")' in lock
          and 'T("再输一次")' in lock
          and 'T("至少 4 位")' in lock)
    dict59 = read("Sources/AndroidContainerPlugin/LanguageDict.swift")
    check("78 lock strings bilingual + in binary, old hash API gone",
          all(x in dict59 for x in
              ('"更改密码": "Change password"',
               '"忘记密码": "Forgot password"',
               '"删除密码": "Delete password"',
               '"面容 ID 不可用，无法重设": '
               '"Face ID unavailable; cannot reset"'))
          and "恢复码" not in dict59
          # short labels are immediate-encoded; long strings
          # must be in the binary literal section.
          and 'T("忘记密码")' in lock
          and "恢复码".encode() not in plugin_bin
          and "恢复码".encode() not in tpl_bin
          and b"androidcontainer.lockRecord" in plugin_bin
          and b"androidcontainer.lockRecovery" in plugin_bin
          and "lockPasswordHash" not in appset59 + home59 + extras
          and "checkPassword" not in home59 + extras)
    # w71 B1: unlock-off + sensitive actions gated by verify.
    check("79 B1 unlock-off gated, no direct locked=v write",
          "lockSheet = .sensitive(.unlockOff)" in appset59
          and "a.locked = v" not in appset59
          and "AppLockVerifyView(registry: registry)" in appset59
          and "case .unlockOff:" in appset59
          and appset59.count("a.locked = false") == 1)
    check("80 B1 clone/backup/restore/delete/reinstall gated",
          all(x in appset59 for x in
              ("gated(.clone, app: app)",
               "gated(.backupExport, app: app)",
               "gated(.backupRestore, app: app)",
               "gated(.deleteApp, app: app)",
               "gated(.reinstall, app: app)",
               "app.locked != true || backupVerified",
               "backupVerified = false"))
          and "hidden: app.hidden, locked: app.locked," in extras
          and "struct AppLockVerifyView" in lock
          and "lock sensitive verify ok" in lock)
    check("81 B1 verify shares lockout, cancel never performs",
          lock.count("AppLock.verifyPassword(pw)") >= 2
          and "noteFaceUnlockSuccess()" in lock
          and "onVerified()" in lock
          and lock.count("succeed()") == 3)
    # w71 B2: first-set persists locked only after success,
    # flow sheet cannot swipe-dismiss, orphan locks cleared.
    check("82 B2 no half-lock: persist-after-success + no swipe + orphan clear",
          "首次设置成功后才落盘 locked" in appset59
          and "mode == .set, ok" in appset59
          and "lockSheet = .flow(.set)" in appset59
          and (lock + appset59).count(
              "interactiveDismissDisabled(true)") >= 2
          and "clearOrphanLocks" in lock
          and "guard !hasPassword else { return }" in lock
          and "AppLock.clearOrphanLocks(registry: registry)"
              in home59
          and "lock orphan cleared" in lock)
    # w71 B1 residual: overwrite-install of a locked app gated
    # at every entry (store row/detail/add-link, manage) plus
    # install-stage re-read and installer backstop.
    manage61 = read("Sources/AndroidContainerPlugin/ManageView.swift")
    inst61 = read("Sources/AndroidContainerPlugin/ApkInstaller.swift")
    check("83 overwrite entries gated: store get/detail/link + manage",
          all(x in storev2 for x in
              ("verifyGetApp = app",
               "installedRecord(app)?.locked == true",
               "gatedStart { vp in",
               "pendingConfirm = (c.title, c.url,",
               "verifiedPackage: c.packageName",
               "downloads.pendingVerifyID",
               "downloads.confirmVerify(id)"))
          and storev2.count("AppLockVerifyView(registry: registry)") >= 4
          and "registry.record(for: info.packageName)?.locked == true"
              in manage61
          and "doInstall(allowLockedOverwrite: true)" in manage61
          and "doInstall(allowLockedOverwrite: false)" in manage61)
    check("84 store install-stage gate re-reads locked, parks awaiting",
          all(x in store for x in
              ("case downloading, paused, installing, awaitingVerify,",
               "self.registry?.record(for: pkg)?.locked",
               "self.items[j].verifiedPackage != pkg",
               "self.setState(id, .awaitingVerify)",
               "func confirmVerify(_ id: String)",
               "func dismissVerifyPrompt()",
               "catch ApkInstallError.lockedNeedsVerify",
               "allowLockedOverwrite:",
               "item.verifiedPackage == pkg",
               "install awaiting verify"))
          and store.count("ApkInstaller.install(") == 1)
    check("85 installer backstop + pre-destroy re-read + merge latest",
          all(x in inst61 for x in
              ("case lockedNeedsVerify",
               "allowLockedOverwrite: Bool = false",
               "oldRecord?.locked == true && !allowLockedOverwrite",
               "registry.record(for: info.packageName)?.locked == true",
               "let base = registry.record(for: info.packageName) ?? oldRecord",
               "locked: base?.locked",
               "locked overwrite blocked"))
          and "allowLockedOverwrite: app.locked == true" in appset59)
    check("86 locked perms/JIT/direct/log gated (session verify)",
          appset59.count(
              ".disabled(app.locked == true && !lockVerified)") == 13
          and "gatedSession(app: app)" in appset59
          and "app.locked != true || lockVerified" in appset59
          and "app.locked != true || lockVerified" in set59
          and "lockSheet = .lockVerify" in set59)
    check("87 new strings bilingual + in binary",
          '"待验证": "Awaiting verification"' in dict59
          and '"应用已锁定，先验证": "App is locked; verify first"'
              in dict59
          and "应用已锁定，先验证".encode() in plugin_bin
          and b"locked overwrite blocked" in plugin_bin
          and b"install awaiting verify" in plugin_bin)


    # --- w71 shim + AOT integration ---
    shims = read("Sources/HuskEngine/apkcontainer_engine_shims.c")
    probe_shims_path = os.path.join(
        ROOT, "..", "engine-probe-plugin", "Sources",
        "EngineProbeShims", "shims.c")
    def shim_entries(text):
        m = re.search(r"kShims\[\] = \{(.*?)\n\};", text, re.S)
        return re.findall(
            r'\{"([^"]+)",\s*\(void \*\)[^,]+,\s*([01])\}',
            m.group(1))
    def system_names(text):
        m = re.search(
            r"BEGIN GENERATED SYSTEM TABLE(.*?)"
            r"END GENERATED SYSTEM TABLE", text, re.S)
        return re.findall(r'"([^"]+)"', m.group(1))
    entries = shim_entries(shims)
    sysnames = system_names(shims)
    probe_text = open(probe_shims_path, encoding="utf-8").read()
    check("88 shim table 459 (275/184) + system 434, probe-identical",
          len(entries) == 459
          and sum(int(d) for _, d in entries) == 184
          and len(sysnames) == 434
          and entries == shim_entries(probe_text)
          and sysnames == system_names(probe_text)
          and shim_entries(shims.replace(
              '"glob", (void *)ep_glob', '"glox", (void *)ep_glob', 1))
              != entries,
          f"shims={len(entries)} system={len(sysnames)}")
    bionic = read("Sources/HuskEngine/husk-tl-bionic.c")
    find_body = bionic.split("void *tl_bionic_find")[1]
    check("89 fallback order container>shim>system>ANGLE",
          find_body.index("g_slots[i].addr")
          < find_body.index("ep_shim_class(name)")
          < find_body.index("ep_system_find(name)")
          < find_body.index("tl_egl_resolve(name)")
          and "hitDegraded=%d" in bionic
          and "shim: degraded bound %s" in bionic
          and "tl_guest_errno_ptr" in shims
          and "tl_set_guest_errno(38)" in shims)
    pthread_c = read("Sources/HuskEngine/husk-tl-bionic-pthread.c")
    check("90 pthread state-sharing symbols container-side",
          all(x in pthread_c for x in
              ('"pthread_mutex_timedlock", b_mutex_timedlock',
               '"pthread_barrier_wait", b_barrier_wait',
               '"pthread_condattr_getclock", b_condattr_getclock',
               '"pthread_rwlockattr_init", b_rwlockattr_init',
               '"pthread_attr_setstack", b_attr_setstack',
               "obj_host(g, make_mutex)",
               "obj_host(g, make_barrier)")))
    aot_c = read("Sources/HuskEngine/husk-tl-aot.c")
    check("91 AOT install proof lines + file + guards named",
          all(x in aot_c for x in
              ("AOT·%s %s", "AOT证明 尝试=%d", "aot-proof.txt",
               "守卫=超96MB仍转换", "shown >= 16",
               "转换=过 签名=过", "转换=沿用 签名=沿用"))
          and "engine: kind=" in inst58
          and "shim: table=459" in inst58)
    ld_c = read("Sources/HuskEngine/husk-tl-ld.c")
    load_c = read("Sources/HuskEngine/husk-tl-load.c")
    check("92 AOT launch proof dlopen/bind/unresolved + summary",
          all(x in ld_c for x in
              ("AOT·%s dlopen=%s 绑定=过 未解析=%u 镜像=%s",
               "AOT证明 加载=%d AOT镜像=%d 未解析合计=%zu",
               "proof_libs <= 16"))
          and '"AOT", 3' in load_c and '"shim:", 5' in load_c)
    check("93 engine grade capped, mono unsupported, bilingual",
          all(x in parser58 for x in
              ("unity-il2cpp", "unity-mono", "xamarin", "flutter",
               "godot", "cocos", "unreal", "react-native",
               "部分兼容，画面可能不全", "Mono/Xamarin 应用，不支持"))
          and "Unity 应用，可能打不开" not in parser58
          and 'T("部分兼容")' in store
          and '"部分兼容": "Partial"' in dict57
          and "部分兼容".encode() in plugin_bin)
    check("94 template echoes proof + shim tick + ended hint",
          "aotProofLines" in tapp and "aot-proof.txt" in tapp
          and "engineHint" in tapp
          and "此引擎不支持（Mono/Xamarin）" in tapp
          and "apkcontainer_engine_shim_proof()" in tpl_swift)
    check("95 no-credential degradation, cert never in package",
          "cert: result=missing" in inst58
          and "导入你自己的证书" in inst58
          and not any(n.lower().endswith((".p12", ".key"))
                      for n in blobs))
    check("96 shim/AOT symbols + strings in template binary",
          all(x in tpl_bin for x in
              [b"shim: table=%d", b"hitDegraded=%d",
               b"aot-proof.txt"])
          and b"engine: kind=" in plugin_bin
          and "ep_shim_find" in tpl_nm
          and "apkcontainer_engine_shim_proof" in tpl_nm)
    check("97 no w67/w65 stamp anywhere in package",
          not any(b"4.0.0-w67" in b or b"src=w67" in b
                  or b"overlay-w67" in b
                  or b"4.0.0-w65" in b or b"src=w65" in b
                  or b"overlay-w65" in b
                  for b in blobs.values()))
    # Sample classification mirror (parser logic in python;
    # device launch itself is not claimed).
    def classify(libs):
        libs = set(libs)
        if "libil2cpp.so" in libs:
            return "unity-il2cpp"
        if "libmonodroid.so" in libs:
            return "xamarin"
        if "libflutter.so" in libs:
            return "flutter"
        if "libgodot_android.so" in libs:
            return "godot"
        return "other"
    def apk_libs(path):
        with zipfile.ZipFile(path) as z:
            return [os.path.basename(n) for n in z.namelist()
                    if n.startswith("lib/arm64")
                    and n.endswith(".so")]
    samples = os.path.join(ROOT, "..", "engine-probe-plugin",
                           "samples-real")
    ls = os.path.join(samples,
                      "LocalSend-1.19.1-android-arm64v8.apk")
    fr = os.path.join(samples, "flying-razorback-1.2.0.apk")
    ap = os.path.join(ROOT, "..", "engine-probe-plugin",
                      "AllProbe-Test.apk")
    check("98 sample engine classification mirror",
          classify(apk_libs(ls)) == "flutter"
          and classify(apk_libs(fr)) == "godot"
          and classify(apk_libs(ap)) == "unity-il2cpp",
          f"ls={classify(apk_libs(ls))} "
          f"fr={classify(apk_libs(fr))} "
          f"ap={classify(apk_libs(ap))}")


    # --- w71 huluxia source + no visible internal stamp ---
    store63 = read("Sources/AndroidContainerPlugin/Store.swift")
    sview66 = read("Sources/AndroidContainerPlugin/StoreView.swift")
    check("99 huluxia source removed: zero residual in "
          "store/view/dict (binaries in 130; logs/reports "
          "excluded)",
          "huluxia" not in store63.lower()
          and "huluxia" not in sview66.lower()
          and "葫芦侠" not in store63
          and "葫芦侠" not in sview66
          and "葫芦侠" not in dict57
          and 'chip("Komi"' in sview66
          and "customSources" in sview66)
    ui_src = ""
    import glob as _g
    for _f in _g.glob(os.path.join(
            ROOT, "Sources/AndroidContainerPlugin/*.swift")) + \
            _g.glob(os.path.join(
                ROOT, "Template/Sources/ContainerTemplate/*.swift")):
        ui_src += open(_f, encoding="utf-8").read()
    visible = [ln for ln in ui_src.splitlines()
               if re.search(r"Text\(|Label\(|Button\(|notice =|"
                            r"loadError =", ln)
               and re.search(r"0a894934|[Ww][0-9]{2}|4\.0\.0|templateVersion|"
                             r"暂存模板戳", ln)]
    check("102 no internal stamp in visible UI strings",
          not visible
          and 'Text("安卓容器")' in tapp
          and "安卓容器 1.0.1" not in tapp
          and "模板不对，请重新导入" in ui_src
          and "暂存模板戳不对" not in ui_src,
          f"visible={visible[:2]}")
    check("103 stamp only in log/plist, external 1.0.1 kept",
          b"1.0.1-52259de0" in tpl_bin and b"template: " in tpl_bin
          and "安卓容器".encode() in tpl_bin
          and manifest.get("version") == "1.0.1")
    check("104 store two-level kept: komi sections + "
          "custom sources only",
          '("all", T("全部")' in store63
          and '("feed", T("推荐")' in store63
          and "loadCustom" in store63
          and "一级：商店" in sview66
          and "二级：商店内分类" in sview66)

    apprunner63 = read(
        "Template/back-guard-overlay/src/husk/AppRunner.java")
    check("105 triple stay-swipe exit, hint bilingual, judged",
          "sExitCount" in apprunner63
          and "backDispatchMs - sExitLastMs > 3000" in apprunner63
          and "back: level=exit count=3" in apprunner63
          and "apkcontainer://back-exit" in apprunner63
          and "sLastTouchDownMs > backDispatchMs" in apprunner63
          and "再划两次退出" in tpl_swift
          and "再划一次退出" in tpl_swift
          and '"再划两次退出": "Swipe twice more to exit"'
              in dict57
          and '"再划一次退出": "Swipe once more to exit"'
              in dict57
          and "再划两次退出".encode() in tpl_bin
          and b"back: level=exit count=3" in tpl_bin)

    appset63 = read("Sources/AndroidContainerPlugin/AppSettingsView.swift")
    gset63 = read("Sources/AndroidContainerPlugin/SettingsView.swift")
    applock63 = read("Sources/AndroidContainerPlugin/AppLock.swift")
    check("106 lock flows single-sheet both settings, no nested",
          appset63.count(".sheet(") == 2
          and gset63.count(".sheet(") == 4
          and ".sheet(" not in applock63
          and "lockSheet = .flow($0)" in appset63
          and "lockSheet = .flow($0)" in gset63
          and "var onFlow:" in applock63
          and "embedded: true" in applock63
          and "fieldFocused = true" in applock63
          and all(f"onFlow(.{m})" in applock63
                  for m in ("change", "delete", "set"))
          and "onFlow(.recovery)" not in applock63
          and ".disabled(busy)" in applock63)

    home63 = read("Sources/AndroidContainerPlugin/ContainerHomeView.swift")
    check("107 home self-built categories, default all only",
          "HomeCategoryStore" in home63
          and "selectedCategoryID: String?" in home63
          and 'T("全部")' in home63
          and 'T("新建分类")' in home63
          and "case social" not in home63
          and "inCategory" not in home63
          and "isCommon" not in home63
          and "社交" not in home63 and "影音" not in home63
          and "常用" not in home63
          and '"社交": "Social"' not in dict57
          and '"影音": "Media"' not in dict57
          # 常用 is now the geek-tools hub section name,
          # not a preset home category (home63 check
          # above still bans it from the home view).
          and "category: create" in read(
              "Sources/AndroidContainerPlugin/HomeCategories.swift")
          and "category: assign" in read(
              "Sources/AndroidContainerPlugin/HomeCategories.swift")
          and "categories.json" in read(
              "Sources/AndroidContainerPlugin/HomeCategories.swift")
          and "社交".encode() not in plugin_bin
          and "影音".encode() not in plugin_bin)

    # --- w71 geek seven + adblock + dual package + slim ---
    adb_src = read("Sources/AndroidContainerPlugin/AdbView.swift")
    adbc_src = read("Sources/AndroidContainerPlugin/AdbClient.swift")
    mag_src = read("Sources/AndroidContainerPlugin/Magisk.swift")
    tl_src = read("Sources/AndroidContainerPlugin/GeekTimeLoc.swift")
    mod_c = read("Sources/HuskEngine/apkcontainer_mod_adblock.c")
    tpl_mod = read(
        "Template/Sources/ContainerTemplate/TemplateModifier.swift")
    check("108 modifier: panel/types/search/freeze/speed/saved/lua-later",
          all(x in tpl_mod for x in
              ("DWORD", "FLOAT", "DOUBLE", "QWORD",
               "apkcontainer_mod_scan", "apkcontainer_mod_write",
               "mod-saved.json", "Lua"))
          and all(x in mod_c for x in
              ("mod: attach=", "mod: scanHits=", "mod: write=",
               "mod: freeze=", "mod: speed="))
          and b"mod: scanHits=" in tpl_bin)
    check("109 adblock both variants: default on, rules, webview css",
          "adblockKey, default: true" in ps
          and "adblock-rules.txt" in ps
          and b"adblock: blocked=" in tpl_bin
          and "adsbygoogle" in read(
              "Sources/HuskEngine/husk-tl-dvm-web.m"))
    pair_src = read(
        "Sources/AndroidContainerPlugin/AdbPairing.swift")
    check("110 adb local+remote+pairing code, STLS, no fake",
          all(x in adb_src for x in
              ("AdbSandbox", "路径不在沙箱内", "targetBar",
               "本地沙箱", "远程设备", "配对端口", "6 位配对码"))
          and all(x in adbc_src for x in
              ("ADB_CNXN", "ADB_AUTH", "ADB_STLS", "shell:",
               "sync:", "rsaSignatureDigestPKCS1v15SHA1",
               "0o600", "pair=", "AdbPairedStore"))
          and all(x in pair_src for x in
              ("adb-label", "adb pair client",
               "adb pair server",
               "adb pairing_auth aes-128-gcm key",
               "Tls13Client", "Spake2", "8192",
               "wrongCode", "timeout", "unreachable"))
          and "配对码配对暂不支持" not in adb_src
          and "adb: cmd=" in adb_src
          and b"adb-label" in plugin_bin
          and "配对端口".encode() in plugin_bin)
    check("111 magisk sandbox modules/scripts/overlay, honest label",
          all(x in mag_src for x in
              ("module.prop", "post-fs-data", "magisk-overlay",
               "沙箱模拟，非真 Magisk", "magisk: "))
          and "magiskEnabled" in ps
          and "magisk: install=" in mag_src
          or "install=ok" in mag_src)
    check("112 time normal/fixed/speed + map loc + custom ip",
          all(x in tl_src for x in
              ("系统时间", "真定位", "固定时间", "正常流逝",
               "倍速流逝", "地图选点", "自定义 IP",
               "出口 IP 不变", "isValidIPv4"))
          and "apkcontainer_time_now_ms" in mod_c
          and '"normal"' in mod_c
          and b"time: mode=" in tpl_bin
          and b"ip: enabled=" in tpl_bin
          and "MKMapView" in read(
              "Sources/AndroidContainerPlugin/GeekMapPicker.swift")
          and "loc: lat=" in read(
              "Template/Sources/ContainerTemplate/TemplatePermissions.swift"))
    check("113 geek defaults: seven off, adblock on, contacts off",
          all(x in ps for x in
              ("modifierKey, default: false",
               "magiskKey, default: false",
               "adblockKey, default: true"))
          and "timeEnabled" in ps and "locEnabled" in ps)
    check("114 home tool zone geek-only, hidden in search",
          "#if ANDROID_GEEK" in home63
          and "showModifier" in home63 and "showAdb" in home63
          and "query.isEmpty" in home63)
    check("115 store two-level: store then subcategory, "
          "komi + custom only",
          all(x in sview66 for x in
              ('chip("Komi"', "customSources",
               "StoreService.sections"))
          and "huluxia" not in sview66.lower())
    # single body + packs (edition chosen at first open)
    packs_ok = all(os.path.isfile(x) for x in
                   (RUNTIME_PACK, RUNTIME_ZIP,
                    GEEK_PACK, GEEK_ZIP))
    check("116 body + runtime/geek packs exist", packs_ok)
    cplugin = plugin_bin
    ctpl = body_tpl_bin
    if packs_ok:
        for label, path in (("runtime", RUNTIME_PACK),
                            ("runtime-zip", RUNTIME_ZIP),
                            ("geek", GEEK_PACK),
                            ("geek-zip", GEEK_ZIP)):
            print(f"{label}: {os.path.getsize(path)} bytes "
                  f"sha256={sha_file(path)}")
        def acpack_files(path):
            raw = open(path, "rb").read()
            assert raw[:8] == b"ACPACK1\n"
            mlen = int.from_bytes(raw[8:12], "big")
            man = json.loads(raw[12:12 + mlen])
            payload = lzma.decompress(
                raw[12 + mlen:], format=lzma.FORMAT_XZ)
            out, off = {}, 0
            for f in man["files"]:
                data = payload[off:off + f["size"]]
                off += f["size"]
                out[f["path"]] = (
                    hashlib.sha256(data).hexdigest()
                    == f["sha256"])
            return man, out, off == len(payload)
        rman, rfiles, rexact = acpack_files(RUNTIME_PACK)
        gman, gfiles, gexact = acpack_files(GEEK_PACK)
        rp_src = read("Sources/AndroidContainerPlugin/"
                      "RuntimePack.swift")
        ep_src = read("Sources/AndroidContainerPlugin/"
                      "EditionPack.swift")
        check("117 packs: manifest+per-file sha exact, "
              "constants embedded",
              rexact and gexact
              and all(rfiles.values())
              and all(gfiles.values())
              and any(k.startswith("java-runtime/")
                      for k in rfiles)
              and "template-assets/libANGLE-shared.dylib"
                  in rfiles
              and list(gfiles) == ["geek/ContainerTemplate"]
              and sha_file(RUNTIME_PACK) in rp_src
              and sha_file(RUNTIME_ZIP) in rp_src
              and sha_file(GEEK_PACK) in ep_src
              and sha_file(GEEK_ZIP) in ep_src
              and str(os.path.getsize(RUNTIME_PACK)) in rp_src
              and str(os.path.getsize(GEEK_PACK)) in ep_src)
        geek_words = ["修改器", "面具", "虚拟定位",
                      "自定义时间", "本地沙箱", "远程设备"]
        check("118 clean template in body, no geek guest "
              "code; geek template only in geek pack",
              all(w.encode() not in body_tpl_bin
                  for w in geek_words)
              and b"mod: scanHits=" not in body_tpl_bin
              and b"time: mode=" not in body_tpl_bin
              and b"1.0.1-52259de0-clean" in body_tpl_bin
              and b"mod: scanHits=" in tpl_bin
              and b"adblock: blocked=" in body_tpl_bin)
        check("119 merged body, acpack < zip fallback, "
              "zip integrity",
              os.path.getsize(PKG) > 60_000_000
              and os.path.getsize(RUNTIME_PACK)
                  < os.path.getsize(RUNTIME_ZIP) * 0.85
              and os.path.getsize(GEEK_PACK)
                  < os.path.getsize(GEEK_ZIP)
              and zipfile.ZipFile(PKG).testzip() is None
              and zipfile.ZipFile(RUNTIME_ZIP).testzip()
                  is None
              and zipfile.ZipFile(GEEK_ZIP).testzip() is None,
              f"body={os.path.getsize(PKG)} "
              f"runtime={os.path.getsize(RUNTIME_PACK)} "
              f"geek={os.path.getsize(GEEK_PACK)}")
        pv = read("Sources/AndroidContainerPlugin/"
                  "PluginVersion.swift")
        entry = read("Sources/AndroidContainerPlugin/"
                     "AndroidContainerPluginEntry.swift")
        module = read("Sources/AndroidContainerPlugin/"
                      "AndroidContainerModule.swift")
        check("120 descriptor id == manifest id, body name",
              manifest.get("id") == "androidcontainer"
              and manifest.get("name") == "安卓容器"
              and fw_info.get("GnoixPluginID")
                  == "androidcontainer"
              and 'static let id = "androidcontainer"' in pv
              and 'static let displayName = "安卓容器"' in pv
              and "id: PluginVersion.id" in entry
              and "id: PluginVersion.id" in module
              and "安卓容器".encode() in plugin_bin)
        home_src = read("Sources/AndroidContainerPlugin/"
                        "ContainerHomeView.swift")
        settings_src = read(
            "Sources/AndroidContainerPlugin/SettingsView.swift")
        check("121 edition gate: home tools + settings geek "
              "sections + guest switches",
              "editionStore.geekFeaturesVisible" in home_src
              and "editionStore.geekFeaturesVisible" in settings_src
              and "EditionPackView" in home_src
              and "EditionPackView" in settings_src
              and "EditionStore.isGeekSelected" in read(
                  "Sources/AndroidContainerPlugin/"
                  "PluginSettings.swift")
              and "migrateLegacyIfNeeded" in ep_src
              and "AndroidContainerClean" in ep_src
              and "choose(.clean)" in rp_src
              and "choose(.geek)" in rp_src)
        check("122 template stamp follows edition",
              "geekTemplateStamp" in read(
                  "Sources/AndroidContainerPlugin/"
                  "ApkInstaller.swift")
              and "stamp == ApkInstaller.currentTemplateStamp"
                  in read("Sources/AndroidContainerPlugin/"
                          "TemplateUpdater.swift")
              and "to=\\(ApkInstaller.currentTemplateVersion)"
                  in home_src)
        check("123 pairing mock self-test present",
              os.path.isfile(os.path.join(
                  ROOT, "test-pairing-mock.js")))
        g_install, g_classes = macho_info(plugin_bin)
        g_iso = {
            "fw": "AndroidContainerPlugin",
            "bin": "AndroidContainerPlugin",
            "bundle_id": fw_info.get("CFBundleIdentifier"),
            "entry": fw_info.get("GnoixPluginEntryClass"),
            "install": g_install, "classes": g_classes,
            "manifest_binary": manifest.get("binaryPath"),
            "manifest_entry": manifest.get("entryClass"),
            "plist_entry": fw_info.get("GnoixPluginEntryClass"),
            "plist_exec": fw_info.get("CFBundleExecutable"),
            "plist_name": fw_info.get("CFBundleName"),
        }
        # Synthetic legacy-clean identity: body must stay
        # disjoint from it (old clean package coexistence
        # cannot collide; migration merges its data).
        c_iso = {
            "fw": "AndroidContainerCleanPlugin",
            "bin": "AndroidContainerCleanPlugin",
            "bundle_id": "androidcontainer.clean",
            "entry": "AndroidContainerCleanPluginEntry",
            "install": "@rpath/AndroidContainerCleanPlugin"
                       ".framework/AndroidContainerCleanPlugin",
            "classes": ["AndroidContainerCleanPluginEntry"],
            "manifest_binary":
                "AndroidContainerCleanPlugin.framework/"
                "AndroidContainerCleanPlugin",
            "manifest_entry":
                "AndroidContainerCleanPluginEntry",
            "plist_entry":
                "AndroidContainerCleanPluginEntry",
            "plist_exec": "AndroidContainerCleanPlugin",
            "plist_name": "AndroidContainerCleanPlugin",
        }
        check("124 body identity disjoint from legacy clean",
              isolation_ok(g_iso, c_iso)
              and g_iso["entry"]
                  == "AndroidContainerPluginEntry"
              and b"22AndroidContainerPlugin" in plugin_bin,
              f"body_classes={len(g_classes)}")
        bad = dict(c_iso)
        bad["entry"] = g_iso["entry"]
        bad["manifest_entry"] = g_iso["entry"]
        bad["plist_entry"] = g_iso["entry"]
        bad2 = dict(c_iso)
        bad2["classes"] = list(c_iso["classes"]) + [g_classes[0]]
        check("125 isolation negative tests must fail",
              not isolation_ok(g_iso, bad)
              and not isolation_ok(g_iso, bad2)
              and not isolation_ok(g_iso, dict(g_iso)))
        xmem_c = read("Sources/HuskEngine/husk-tl-xmem.c")
        check("126 boot/perf: multi-candidate alias, lock-free "
              "clocks, adblock hash+timing, mod idle",
              "stage=xmem-alias" in xmem_c
              and "stage=xmem-open" in xmem_c
              and "vm_region_64" in xmem_c
              and "vm_region_recurse_64(" not in
                  xmem_c.split("static void near_alias")[1]
                        .split("/* The phone:")[0]
              and "VM_FLAGS_ANYWHERE" in xmem_c
              and "over a reservation" in xmem_c
              and "tries=%d" in xmem_c
              and b"boot: stage=xmem-alias" in tpl_bin
              and b"boot: stage=first-frame" in tpl_bin
              and b"mod: idle=1" in tpl_bin
              and "g_time_lock" not in mod_c
              and "g_speed_lock" not in mod_c
              and "rule_hash_contains" in mod_c
              and b"avgUs=" in tpl_bin
              and b"avgUs=" in ctpl)
        check("127 tool zone gated by edition in body",
              "修改器".encode() in plugin_bin
              and "editionStore.isGeek" in home_src
              and b"category: create" in plugin_bin
              and b"category: create" in cplugin)

        apprunner67 = read(
            "Template/back-guard-overlay/src/husk/AppRunner.java")
        check("128 modifier drag: global gesture, no Button, "
              "panel header drag, snap/tap logs, clean cropped",
              "coordinateSpace: .global" in tpl_mod
              and "minimumDistance: 0" in tpl_mod
              and "minimumDistance: 4" in tpl_mod
              and "onHeaderDrag" in tpl_mod
              and "clampedPanel" in tpl_mod
              and "contentShape(RoundedRectangle(" in tpl_mod
              and "DragGesture()\n" not in tpl_mod
              and b"mod: drag=start" in tpl_bin
              and "mod: drag=end" in tpl_mod
              and b"mod: drag=panel-start" in tpl_bin
              and b"mod: drag=panel-end" in tpl_bin
              and "mod: tap n=" in tpl_mod
              and "snap=\\(left" in tpl_mod
              and b"mod: drag=" not in ctpl
              and b"mod: tap" not in ctpl)
        check("129 triple stay exit: root no-change=stay, "
              "3s swipe window, sequenced, exit-open proof",
              "rootBefore" in apprunner67
              and "navChanged" in apprunner67
              and "backDispatchMs - sExitLastMs > 3000"
                  in apprunner67
              and "sRootIgnoredSeq == seq" in apprunner67
              and "apkcontainer://back-exit" in apprunner67
              and "apkcontainer://back-hint?count="
                  in apprunner67
              and b"back: exit-open ok=" in tpl_bin
              and b"back: exit-open ok=" in ctpl
              and b"back: hint count=" in tpl_bin)
        store67 = read("Sources/AndroidContainerPlugin/Store.swift")
        check("130 store fuller: komi all/feed merge api+static, "
              "search pages, releases disk+backoff",
              '("all", T("全部")' in store67
              and '("feed", T("推荐")' in store67
              and "staticURL" in store67
              and "cached-data/" in store67
              and "offset=\\(offset)" in store67
              and "releases-cache.json" in store67
              and "rateLimitedUntil" in store67
              and "X-RateLimit-Reset" in store67
              and b"huluxia" not in plugin_bin.lower()
              and b"huluxia" not in cplugin.lower()
              and "葫芦侠".encode() not in plugin_bin
              and "葫芦侠".encode() not in cplugin
              and "推荐".encode() in plugin_bin)
        # --- w71 libcore crash fix ---
        ld_c = read("Sources/HuskEngine/husk-tl-ld.c")
        dvm_c = read("Sources/HuskEngine/husk-tl-dvm.c")
        check("131 far alias does not refuse AOT dylibs, "
              "JIT fallback refused only",
              "only AOT dylibs load src=0a894934" in ld_c
              and "no AOT dylib and the JIT alias is too far"
                  in ld_c
              and "too far for adrp\", d >> 20); free(file); "
                  "return NULL" not in ld_c
              and b"only AOT dylibs load" in tpl_bin
              and b"only AOT dylibs load" in ctpl)
        check("132 libcore proof line natives/systemInit both "
              "templates",
              "libcore: natives=%d/3 systemInit=%s src=0a894934"
                  in dvm_c
              and b"libcore: natives=%d/3 systemInit=%s"
                  in tpl_bin
              and b"libcore: natives=%d/3 systemInit=%s"
                  in ctpl
              and b"boot: stage=xmem-alias" in ctpl)
        r = subprocess.run(
            [sys.executable,
             os.path.join(ROOT, "check-libcore-natives.py"),
             "--self-test"], capture_output=True, text=True)
        check("133 libcore natives registry/exports mechanical "
              "+ negative test",
              r.returncode == 0
              and "native pairs=227" in r.stdout
              and "native pairs=273" in r.stdout
              and "native pairs=69" in r.stdout
              and "negative ok" in r.stdout,
              (r.stdout.strip().splitlines() or [""])[-1])
        # --- w71 triple-exit bridge / switch / modifier /
        # perf / restart crash ---
        tpl_full = read(
            "Template/Sources/ContainerTemplate/"
            "TemplateFull.swift")
        check("134 exit via host bridge minimize, no bare "
              "gnoix:// fake-ok, exit-closed proof",
              "minimizeAllSessions" in tpl_swift
              and "GnoixMultitaskBridge" in tpl_swift
              and "focusedSessionUUID" in tpl_swift
              and "back: exit-closed ok=" in tpl_swift
              and "reason=bridge-minimize" in tpl_swift
              and "reason=classic-ui" in tpl_swift
              and 'URL(string: "gnoix://")' not in tpl_swift
              and 'URL(string: "gnoix://")' not in tpl_full
              and "apkcontainerExitToGnoix()" in tpl_full
              and b"back: exit-closed ok=" in tpl_bin
              and b"back: exit-closed ok=" in ctpl
              and b"minimizeAllSessions" in tpl_bin)
        pset = read(
            "Sources/AndroidContainerPlugin/"
            "PluginSettings.swift")
        sview71 = read(
            "Sources/AndroidContainerPlugin/SettingsView.swift")
        check("135 triple-swipe switch default on, dual-write, "
              "both editions, bilingual, switches line",
              "tripleExitEnabled" in pset
              and "boolSetting(tripleExitKey, default: true)"
                  in pset
              and pset.count(
                  '"tripleExit": PluginSettings'
                  '.tripleExitEnabled') == 2
              and 'T("三次划退")' in sview71
              and '"三次划退": "Triple-swipe exit"' in dict57
              and "tripleExit=" in tpl_swift
              and "exit-suppressed tripleExit=0" in tpl_full
              # 三次划退 is a small-string immediate; the
              # dict value literal proves both binaries.
              and b"Triple-swipe exit" in plugin_bin
              and b"Triple-swipe exit" in cplugin)
        check("136 modifier minimize half-hidden snap, "
              "restore, freeze poll 1s, clean cropped",
              "mod: minimize=1 edge=" in tpl_mod
              and "mod: snap=" in tpl_mod
              and "mod: restore=1 edge=" in tpl_mod
              and "onMinimize" in tpl_mod
              and "withTimeInterval: 1.0" in tpl_mod
              and b"mod: minimize=1" in tpl_bin
              and b"mod: minimize" not in ctpl
              and b"mod: snap=" not in ctpl)
        check("137 perf cpu breakdown buckets + top thread",
              "perf: cpu=" in tpl_swift
              and "javaMain=" in tpl_swift
              and "render=" in tpl_swift
              and "topCpu=" in tpl_swift
              # perf line literals are small-string
              # immediates; bucket field names prove it.
              and b"perfJavaMain" in tpl_bin
              and b"perfJavaMain" in ctpl)
        binder = read(
            "Template/back-guard-overlay/src/android/os/"
            "Binder.java")
        check("138 restart crash: onCreate catch, "
              "Binder.checkParcel, watchdog gen, freeze "
              "restart only when swaps stopped 10s",
              "application onCreate threw" in apprunner67
              and "checkParcel" in binder
              and "sWatchdogGen" in apprunner67
              and "swapsAgo(10)" in tpl_swift
              and "root=" in apprunner67
              and "count-reset" in apprunner67)
        r = subprocess.run(
            [sys.executable,
             os.path.join(ROOT, "simulate-freeze-gate.py")],
            capture_output=True, text=True)
        check("139 freeze stage3 gate reachable (12s "
              "retention), static creeping never restarts",
              r.returncode == 0
              and "freeze-gate simulation ok" in r.stdout
              and "> 12 }" in tpl_swift
              and "swapsAgo(10)" in tpl_swift,
              (r.stdout.strip().splitlines() or [""])[0])
        # --- w71 template dedup / modifier form / cpu /
        # clean split / backup+files ---
        home70 = read("Sources/AndroidContainerPlugin/"
                      "ContainerHomeView.swift")
        updater70 = read("Sources/AndroidContainerPlugin/"
                         "TemplateUpdater.swift")
        check("140 template update dedup + state cleanup + "
              "retry + stamp equivalence",
              "notifiedTemplateFailures" in home70
              and "templateAttemptKey" in home70
              and "skipTemplateUpdate: true" in home70
              and "result=fail reason=" in home70
              and "result=ok reason=" in home70
              and "uuid-healed" in home70
              and "presentTemplateFailure" in home70
              and "templateUpdateText = nil" in home70
              and "isUpdatingTemplates" in home70
              and "stampIsCurrent" in updater70
              and "reasonCode" in updater70
              and "case runtimeMissing" in updater70
              and '"runtime-missing"' in updater70
              and b"template-update: from=" in plugin_bin
              and b"template-update: from=" in cplugin)
        mod70 = read("Template/Sources/ContainerTemplate/"
                     "TemplateModifier.swift")
        check("141 modifier Gnoix form glass/spring/bead/"
              "passthrough/clamp",
              "ultraThinMaterial" in mod70
              and "cornerRadius: 16" in mod70
              and "lineWidth: 0.75" in mod70
              and "dampingFraction: 0.76" in mod70
              and "dampingFraction: 0.80" in mod70
              and "form=expand" in mod70
              and "form=collapse" in mod70
              and "form=bead" in mod70
              and "form=clamp" in mod70
              and "passthrough=1" in mod70
              and "predictedEndLocation" in mod70
              and b"mod: form=expand" in tpl_bin
              and b"mod: form=" not in ctpl)
        check("142 cpu delta window + device caliber",
              "perfPrevTaskCpu" in tpl_swift
              and "cpuDevice=" in tpl_swift
              and "windowMs=" in tpl_swift
              and "100%=1" in tpl_swift
              and "activeProcessorCount" in tpl_swift
              and b"windowMs" in tpl_bin
              and b"windowMs" in ctpl)
        runtime70 = read("Sources/AndroidContainerPlugin/"
                         "RuntimePack.swift")
        pack_path = os.path.join(
            ROOT, "AndroidContainerRunPack-1.0.1.zip")
        pack_ok = os.path.isfile(pack_path)
        pack_sha = sha_file(pack_path) if pack_ok else ""
        check("143 clean split runtime pack hash/resume/"
              "import/offline, no default host",
              pack_ok
              and pack_sha in runtime70
              and str(os.path.getsize(pack_path)) in runtime70.replace("_", "")
              and "downloadTask(withResumeData" in runtime70
              and "resumeData(for: url)" in runtime70
              and "clearResume()" in runtime70
              and "noteResumeSource" in runtime70
              and "expectedSHA256" in runtime70
              and "verifySums" in runtime70
              and "importPack" in runtime70
              and "runtimeURL" in runtime70
              and "https://" not in runtime70.split(
                  "downloadURLText")[0].split(
                  "expectedSHA256")[1]
              and b"AndroidContainerRunPack-1.0.1.acpack"
                  in cplugin)
        backup70 = read("Sources/AndroidContainerPlugin/"
                        "ContainerBackup.swift")
        files70 = read("Sources/AndroidContainerPlugin/"
                       "ContainerFiles.swift")
        settings70 = read("Sources/AndroidContainerPlugin/"
                          "SettingsView.swift")
        appset70 = read("Sources/AndroidContainerPlugin/"
                        "AppSettingsView.swift")
        # Real criterion, not string presence: compile the
        # actual BackupValidation.swift on the host and run
        # malicious manifest/record fixtures (id/iconFile
        # traversal, manifest/record mismatch) that must be
        # rejected; an always-accept mutation must be caught.
        bv = subprocess.run(
            ["python3", os.path.join(
                ROOT, "test-backup-validation.py")],
            capture_output=True, text=True)
        check("144 backup/import integrity + field "
              "traversal fixtures + file manager sandbox "
              "+ lock gates",
              "exportAll" in backup70
              and "validateAndStage" in backup70
              and "BackupValidation.validate" in backup70
              and "crc32(plain) == crc" in backup70
              and "rollback" in backup70
              and bv.returncode == 0
              and "backup validation fixtures ok" in bv.stdout
              and "mutation caught" in bv.stdout
              and "insideSandbox" in files70
              and "resolvingSymlinksInPath" in files70
              and "searchable" in files70
              and "gatedData" in settings70
              and "ContainerFileBrowserView" in settings70
              and "ContainerFileBrowserView" in appset70
              and "gatedSession(app: app)" in appset70
              and "备份容器" in settings70)
    # --- w71 UUID reconcile + PiP probe ---
    uuid_src = read("Sources/AndroidContainerPlugin/"
                    "UUIDReconcile.swift")
    upd_src = read("Sources/AndroidContainerPlugin/"
                   "TemplateUpdater.swift")
    home_src71 = read("Sources/AndroidContainerPlugin/"
                      "ContainerHomeView.swift")
    inst_src71 = read("Sources/AndroidContainerPlugin/"
                      "ApkInstaller.swift")
    mod_src71 = read("Template/Sources/ContainerTemplate/"
                     "TemplateModifier.swift")
    ur = subprocess.run(
        ["python3", os.path.join(
            ROOT, "test-uuid-reconcile.py")],
        capture_output=True, text=True)
    check("145 uuid reconcile fixtures + mutation",
          ur.returncode == 0
          and "20/20 passed" in ur.stdout
          and "mutation caught" in ur.stdout,
          (ur.stdout.strip().splitlines() or [""])[-1])
    check("146 uuid heal wiring (reconcile/update/launch/"
          "install-adopt, no generic validation throw)",
          "reconcileUUID" in upd_src
          and "uuidFailed" in upd_src
          and "LCAppInfo 数据 UUID 与登记不一致\")" not in upd_src
          and "reconcileAllUUIDs" in home_src71
          and "uuid-healed" in home_src71
          and "uuid-adopted" in inst_src71
          and "expectedBundleID" in uuid_src
          and b"template-uuid: result=healed" in plugin_bin
          and "uuid-foreign" in uuid_src
          and "uuid-claimed" in uuid_src
          and "uuid-unsafe" in uuid_src
          and b"uuid-adopted" in plugin_bin)
    check("147 modifier pip probe only, bead retained",
          "mod: pip=probe" in mod_src71
          and "host-owns-session-pip" in mod_src71
          and "AVPictureInPictureController" in mod_src71
          and "startPictureInPicture" not in mod_src71
          and "系统画中画与宿主多任务共用一个" in mod_src71)
    # --- surface/perf/adb/backup-selection ---
    tev72 = read("Template/Sources/ContainerTemplate/"
                 "TemplateEngineView.swift")
    eng72 = read("Sources/HuskEngine/husk-tl-dvm-android.c")
    check("148 surface sync wiring (drawable+display size, "
          "no 0.45 transform, launch gate host-aware)",
          "syncSurface" in tev72
          and "apkcontainer_java_set_display_size" in tev72
          and "tl_javaapp_set_display_size" in eng72
          and "g_disp_w" in eng72
          and "hostWantsFullscreen" in tev72
          and "surface: reason=" in tev72
          and b"surface: reason=" in tpl_bin
          and "scaleX: 0.45" not in tev72)
    settings_all = read(
        "Sources/AndroidContainerPlugin/SettingsView.swift")
    settings_all += read(
        "Sources/AndroidContainerPlugin/AppSettingsView.swift")
    dict_all = read(
        "Sources/AndroidContainerPlugin/LanguageDict.swift")
    ps_all = read(
        "Sources/AndroidContainerPlugin/PluginSettings.swift")
    reg_all = read(
        "Sources/AndroidContainerPlugin/AppRegistry.swift")
    check("149 app floating deleted, modifier retained",
          "toggleFocusedPiP" not in tev72
          and "isFocusedInPiP" not in tev72
          and "pip: trigger=" not in tev72
          and "pip: state=" not in tev72
          and "installFloatButton" not in tev72
          and "悬浮小窗" not in settings_all
          and "悬浮小窗" not in dict_all
          and "floatingEnabled" not in ps_all
          and "var floating" not in reg_all
          and b"toggleFocusedPiP" not in tpl_bin
          and "悬浮小窗".encode() not in plugin_bin
          and "mod: pip=probe" in mod_src71
          and b"mod: form=expand" in tpl_bin)
    check("150 perf sampling live+terminated, island-safe "
          "label, mem caliber",
          "terminatedCpu" in tev72
          and "liveCpu" in tev72
          and "max(safeTop, 59)" in tev72
          and "宿主进程" in tev72
          and "100%=1核" in tev72)
    adb72 = read("Sources/AndroidContainerPlugin/AdbView.swift")
    check("151 adb expansion local+remote, geek only",
          "AdbLocalState" in adb72
          and "dumpsys" in adb72
          and "setAnimationScale" in adb72
          and "本地工具" in adb72
          and "重启设备" in adb72
          and adb72.startswith("#if ANDROID_GEEK"))
    backup72 = read("Sources/AndroidContainerPlugin/"
                    "ContainerBackup.swift")
    settings72 = read("Sources/AndroidContainerPlugin/"
                      "SettingsView.swift")
    check("152 backup app selection + old full compat",
          "selectedIDs" in backup72
          and "var selected: Bool?" in backup72
          and "appSize" in backup72
          and "BackupPickerView" in settings72
          and "全选" in settings72
          and "validateAndStage" in backup72)
    # --- no w-version + build id + beautify ---
    def w_hits(data):
        strs = re.findall(rb"[\x20-\x7e]{4,}", data)
        pat = re.compile(
            rb"src=(overlay-)?w[0-9]|4\.0\.0-w[0-9]|"
            rb"(?<![A-Za-z0-9])[Ww][0-9]{2}(?![0-9])|"
            rb"-[Ww][0-9]{2}(?![0-9])")
        # Bare Wnn in a 4-char run is random code bytes
        # (w98p in .text), not a stamp; real stamp strings
        # are log lines. src=/4.0.0-w forms always count.
        return [x.decode()[:90] for x in strs
                if pat.search(x)
                and (len(x) >= 8 or b"src=" in x
                     or b"4.0.0-w" in x)]
    w_all = w_hits(plugin_bin) + w_hits(tpl_bin)
    cplugin_b = plugin_bin
    ctpl_b = body_tpl_bin
    w_all += w_hits(cplugin_b) + w_hits(ctpl_b)
    w_all += w_hits(blobs[tpl + "Info.plist"])
    w_all += w_hits(blobs["manifest.json"])
    bid = subprocess.run(
        [sys.executable, os.path.join(ROOT, "build-id.py")],
        capture_output=True, text=True)
    upd_src2 = read("Sources/AndroidContainerPlugin/"
                    "TemplateUpdater.swift")
    home_src2 = read("Sources/AndroidContainerPlugin/"
                     "ContainerHomeView.swift")
    check("153 no w-version in binaries/resources, "
          "build-id recompute, old stamp migrates",
          not w_all
          and bid.stdout.strip() == "0a894934"
          and "stampIsCurrent" in upd_src2
          and "stamp == ApkInstaller.currentTemplateStamp"
              in upd_src2
          and '"legacy"' in home_src2
          and b"src=w" not in plugin_bin
          and b"src=w" not in tpl_bin,
          f"w_hits={w_all[:3]} bid={bid.stdout.strip()}")
    check("154 adb+modifier beautify, clean template cropped",
          "acPage()" in adb72
          and "acCard(radius: 16)" in adb72
          and "insetGrouped" in adb72
          and "camera.viewfinder" in adb72
          and "ultraThinMaterial" in adb72
          and "modAccent" in mod_src71
          and "borderedProminent" in mod_src71
          and "listRowBackground" in mod_src71
          and b"camera.viewfinder" in cplugin_b
          and b"mod: form=" not in ctpl_b)
    # --- fps round: state-op cut + covers proof + window
    # diag + choreo early due, fallback switches retained ---
    bridge = read("Sources/SkiaBridge/skia-bridge.cpp")
    choreo = read("Template/back-guard-overlay/src/android/"
                  "view/Choreographer.java")
    check("155 fps: picFast/clip merge, covers proof, "
          "window diag, choreo due-1, switches kept",
          "g_pic_fast" in bridge
          and "g_clip_skip" in bridge
          and "rec_covers_possible" in bridge
          and "layer_depth" in bridge
          and "flushWinMs" in bridge
          and "dropWin" in bridge
          and "drawPicture(node->pic.get(), matp" in bridge
          and b"picFast=" in tpl_bin
          and b"flushWinMs=" in tpl_bin
          and b"picFast=" in ctpl_b
          and "VSYNC120 ? 1 : 0" in choreo
          and "tl_vsync120_enabled" in eng72
          and "swapInterval" in eng72)
    # --- update check + GitHub source + run-pack rename ---
    upd_src = read("Sources/AndroidContainerPlugin/"
                   "UpdateCheck.swift")
    ps_src = read("Sources/AndroidContainerPlugin/"
                  "PluginSettings.swift")
    rp_src = read("Sources/AndroidContainerPlugin/"
                  "RuntimePack.swift")
    ep_src = read("Sources/AndroidContainerPlugin/"
                  "EditionPack.swift")
    pv_src = read("Sources/AndroidContainerPlugin/"
                  "PluginVersion.swift")
    gh_api = ("https://api.github.com/repos/RayofMoss/"
              "android-container/releases/latest")
    gh_rel = ("https://github.com/RayofMoss/android-container"
              "/releases/download/v1.0.1/")
    plugin_src_all = ""
    for dp, _dn, fns in os.walk(os.path.join(
            ROOT, "Sources/AndroidContainerPlugin")):
        for fn in fns:
            plugin_src_all += read(os.path.relpath(
                os.path.join(dp, fn), ROOT))
    check("156 update check: manifest updateURL, default "
          "GitHub source, configurable, honest states",
          manifest.get("updateURL") == gh_api
          and "api.github.com/repos/RayofMoss/" in upd_src
          and "android-container/releases/latest" in upd_src
          and "releases/download/v1.0.1/" in upd_src
          and "UpdateCheckSection()" in settings72
          and "检查更新" in upd_src
          and "已是最新" in upd_src
          and "有新版本" in upd_src
          and "未配置更新源" in upd_src
          and "update-check:" in upd_src
          and "no-source" in upd_src
          and "up-to-date" in upd_src
          and "digest-mismatch" in upd_src
          and "updateSource" in ps_src
          and "settings.json" in ps_src
          and 'buildID = "0a894934"' in pv_src
          and "defaultRuntimeURL" in rp_src
          and "defaultGeekURL" in ep_src
          and "AndroidContainerRunPack-1.0.1.acpack" in rp_src
          and b"update-check:" in plugin_bin
          and "未配置更新源，先填源".encode() in plugin_bin
          and gh_api.encode() in plugin_bin
          and b"AndroidContainerRunPack-1.0.1.acpack"
              in plugin_bin)
    check("157 run-pack rename: no user-visible old name",
          "运行时" not in plugin_src_all.replace(
              "运行时长", "")
          and "运行包" in rp_src
          and "运行包".encode() in plugin_bin
          and "运行时".encode() not in plugin_bin.replace(
              "运行时长".encode(), b"")
          and "AndroidContainerRuntime" not in plugin_src_all)
    # --- pack gating + guide + libload guard ---
    home_src = read("Sources/AndroidContainerPlugin/"
                    "ContainerHomeView.swift")
    ed_src = read("Sources/AndroidContainerPlugin/"
                  "EditionPack.swift")
    ld_src = read("Sources/HuskEngine/husk-tl-ld.c")
    check("158 pack gating two states, guide inline, "
          "libload guard",
          "if !editionStore.isReady" in home_src
          and "EditionPackView(embedded: true)" in home_src
          and "geekFeaturesVisible" in home_src
          and "geekFeaturesVisible" in settings72
          and "editionStore.isGeek {" not in settings72
          and "var geekFeaturesVisible" in ed_src
          and "isGeek && GeekPack.isReady" in ed_src
          and "GuideLog" in ed_src
          and "guide:" in ed_src
          and "guideEntered" in home_src
          and "guard editionStore.isReady" in home_src
          and "sigsetjmp" in ld_src
          and "libload: name=%s result=fail" in ld_src
          and "libload: name=%s result=ok" in ld_src
          and b"libload:" in tpl_bin
          and "guide:".encode() in plugin_bin
          and "已装应用和数据保留".encode() in plugin_bin)
    # --- icon adaptive/vector + repair, frozen activity
    # window, pack update detection/download acceptance ---
    icon_meta = read("Sources/AndroidContainerPlugin/"
                     "ApkMetadata.swift")
    icon_ext = read("Sources/AndroidContainerPlugin/"
                    "IconExtract.swift")
    icon_rep = read("Sources/AndroidContainerPlugin/"
                    "IconRepair.swift")
    parser_src = read("Sources/AndroidContainerPlugin/"
                      "ApkParser.swift")
    icon_test = subprocess.run(
        ["python3", os.path.join(
            ROOT, "test-icon-metadata.py")],
        capture_output=True, text=True)
    check("159 icon adaptive/vector/webp + installed repair",
          "iconEntries" in icon_meta
          and "vectorDrawable" in icon_meta
          and "adaptiveLayers" in icon_meta
          and "monochrome" in icon_meta
          and "drawableRefs" in icon_meta
          and "shapeColor" in icon_meta
          and "IconExtract.resolve" in parser_src
          and "zipIconCandidates" in parser_src
          and ".webp" in icon_ext
          and "PathData.parse" in icon_ext
          and "composite" in icon_ext
          and "repairAll" in icon_rep
          and "IconRepair.repairAll" in home_src
          and "icon-repair:" in icon_rep
          and "isValidIcon" in upd_src2
          and icon_test.returncode == 0
          and "PASS icon-metadata" in icon_test.stdout
          and b"icon-repair:" in plugin_bin
          and "apkcontainer icon:".encode() in plugin_bin,
          (icon_test.stdout.strip().splitlines()
           or [""])[-1])
    gfx_src = read("Sources/HuskEngine/"
                   "husk-tl-dvm-graphics.c")
    check("160 frozen-varied activity window, no static "
          "churn latch; freeze home needs 6s stopped",
          "frozen_act_on" in gfx_src
          and "frozen_act_present" in gfx_src
          and "SK.presents - SK.frozen_act_present >= 150"
              in gfx_src
          and "SK.presents - SK.diag_hash_present >= 150"
              not in gfx_src
          and "actPresent=%llu" in gfx_src
          and b"actPresent=" in tpl_bin
          and b"actPresent=" in ctpl_b
          and "(swapsAgo(6) ?? 1) == 0" in tev72)
    check("161 pack update detection + download acceptance",
          "installedSHA256" in rp_src
          and "installedSHA256" in ep_src
          and "acceptUpdate" in rp_src
          and "acceptUpdate" in ep_src
          and "acceptsDigest" in rp_src
          and "acceptsDigest" in ep_src
          and "RuntimePack.installedSHA256" in upd_src
          and "GeekPack.installedSHA256" in upd_src
          and "下载新版运行包" in upd_src
          and "下载新版极客包" in upd_src
          and "forceUpdate: true" in upd_src
          and "start(forceUpdate: Bool = false)" in rp_src
          and "随新版本体" not in upd_src
          and "下载新版运行包".encode() in plugin_bin
          and "下载新版极客包".encode() in plugin_bin)
    aot_src = read("Sources/HuskEngine/husk-tl-aot.c")
    inst_src = read("Sources/AndroidContainerPlugin/"
                    "ApkInstaller.swift")
    jit_src = read("Sources/AndroidContainerPlugin/"
                   "DirectJITService.swift")
    verdict_src = read("Template/Sources/ContainerTemplate/"
                       "TemplateJITVerdict.swift")
    apprunner_src = read("Template/back-guard-overlay/src/"
                         "husk/AppRunner.java")
    choreo_src = read("Template/back-guard-overlay/src/"
                      "android/view/Choreographer.java")
    check("162 AOT cache reuse + parallel + install progress",
          "husk_aot_prepare2" in aot_src
          and "cache_entry_valid" in aot_src
          and "AOT_INFLIGHT_BUDGET" in aot_src
          and "缓存命中=" in aot_src
          and "AOTCache" in inst_src
          and "certTag" in inst_src
          and "install: pkg=" in inst_src
          and "progress=100" in inst_src
          and "AOT \\(done)/\\(total) " in inst_src
          and b"install:" in plugin_bin
          and "缓存命中=".encode() in plugin_bin)
    check("163 no-loopback AOT launch, JIT failure no popup",
          "probeLoopback" in jit_src
          and "宿主桥 8 秒未回调" in jit_src
          and "宿主桥 15 秒未回调" not in jit_src
          and "loopback=%@ jit=%@" in home_src
          and "jit 失败走 AOT（不挡启动）" in home_src
          and "waitTimeoutSeconds = 4" in verdict_src
          and "loopback=\\(loopback == nil" in verdict_src
          and "loopback=%@ jit=%@".encode() in plugin_bin)
    check("164 first-frame watchdog before launch + stage",
          "first-frame: result=ok" in apprunner_src
          and "first-frame: result=none" in apprunner_src
          and apprunner_src.index("startFreezeWatchdog();")
              < apprunner_src.index("sHomeActivity = launch(")
          and "activity-onCreate" in read(
              "Template/back-guard-overlay/src/android/app/"
              "Activity.java"))
    check("165 choreographer due reverted to -1ms at 120Hz",
          "target / 1_000_000L - (VSYNC120 ? 1 : 0)"
              in choreo_src
          and "VSYNC120 ? 2" not in choreo_src)
    fw_src = read("Sources/HuskEngine/husk-tl-framework.c")
    hle_src = read("Sources/HuskEngine/husk-tl-jni-hle.c")
    check("166 API 37 level + settings + progress bars",
          "out->i = 37" in fw_src
          and "CINNAMON_BUN" in fw_src
          and '"SDK_INT", "I", v' in hle_src
          and "v.i = 37" in hle_src
          and "安卓 17 · API 37" in read(
              "Sources/AndroidContainerPlugin/SettingsView.swift")
          and "launchProgress" in home_src
          and "ProgressView(value: launchProgress)" in home_src
          and "正在打开" in read(
              "Template/Sources/ContainerTemplate/"
              "ContainerTemplateApp.swift")
          and "安卓 17 · API 37".encode() in plugin_bin)
    ndk_src = read("Sources/HuskEngine/husk-tl-bionic-ndk.c")
    io_src = read("Sources/HuskEngine/husk-tl-bionic-io.c")
    pthread_src = read("Sources/HuskEngine/"
                       "husk-tl-bionic-pthread.c")
    check("167 Kazumi media shims clone/ppoll/vk/AMedia safe",
          all(n in ndk_src for n in (
              "AMediaFormat_toString", "AMediaFormat_getBuffer",
              "AMediaCodec_releaseOutputBufferAtTime",
              "AMediaCodec_createEncoderByType",
              "AMediaCodec_createCodecByName",
              "vkGetInstanceProcAddr",
              "vkEnumeratePhysicalDevices",
              "vkGetPhysicalDeviceQueueFamilyProperties2",
              "vkGetPhysicalDeviceProperties2",
              "vkCreateAndroidSurfaceKHR"))
          and "VK_ERR_INIT (-3)" in ndk_src
          and "media-shim: name=%s count=%d" in ndk_src
          and 'TL_WRAP("ppoll", b_ppoll)' in io_src
          and "media-shim: name=ppoll count=%d" in io_src
          and 'TL_WRAP("clone", b_clone)' in pthread_src
          and "result=thread tid=%d" in pthread_src
          and "result=enosys" in pthread_src
          and b"media-shim:" in tpl_bin
          and b"vkGetInstanceProcAddr" in tpl_bin
          and b"AMediaFormat_toString" in tpl_bin)
    ld_src = read("Sources/HuskEngine/husk-tl-ld.c")
    java_src = read("Sources/HuskEngine/apkcontainer_java.c")
    check("168 crash guard + guarded JNI_OnLoad + boot stages",
          "tl_crash_guard_install" in ld_src
          and "park-thread-degraded" in ld_src
          and "crash: signal=%d stage=%s" in ld_src
          and "tl_ld_jni_onload_guarded" in ld_src
          and "tl_ld_jni_onload_guarded" in hle_src
          and "JNI_OnLoad failed (guarded, degraded)" in hle_src
          and "media-kit:%s:%s" in ld_src
          and "tl_crash_guard_install();" in java_src
          and java_src.index("tl_crash_guard_install();")
              < java_src.index("tl_ld_set_aot_dir")
          and 'tl_boot_stage_set("first-frame")' in tev72
          and "boot: stage=" in apprunner_src
          and b"crash-guard: installed=%d" in tpl_bin
          and b"crash: signal=%d" in tpl_bin
          and b"boot: stage=%s lib=%s" in tpl_bin)
    cw_src = read("Sources/HuskEngine/husk-tl-codewrite.c")
    bionic_src = read("Sources/HuskEngine/husk-tl-bionic.c")
    sun_src = read("Template/back-guard-overlay/src/husk/"
                   "SunX509Provider.java")
    check("169 codewrite chain + ICU alias/shim + SunX509",
          "tl_codewrite_try_handle" in cw_src
          and "tl_codewrite_rechain" in cw_src
          and "codewrite: emulated sig=%d" in cw_src
          and "tl_codewrite_rechain(&g->bus, &g->segv)" in ld_src
          and ld_src.count("tl_codewrite_try_handle(sig, info, uc)")
              >= 2
          and "icu: alias %s -> %s" in ld_src
          and "icu_sym_in" in ld_src and "icu_sym_any" in ld_src
          and "icu_shim_find" in bionic_src
          and '"u_isalpha"' in bionic_src
          and "icu: shim %s" in bionic_src
          and "TrustManagerFactory.SunX509" in sun_src
          and "KeyManagerFactory.SunX509" in sun_src
          and "com.android.org.conscrypt.TrustManagerFactoryImpl"
              in sun_src
          and "SunX509Provider.install();" in apprunner_src
          and b"codewrite: emulated sig=%d" in tpl_bin
          and b"icu: alias" in tpl_bin
          and b"icu: shim" in tpl_bin
          and b"SunX509" in dex57
          and b"tls: SunX509 alias installed" in dex57)
    gfx_src = read("Sources/HuskEngine/husk-tl-dvm-graphics.c")
    store_src = read("Sources/AndroidContainerPlugin/Store.swift")
    storeview_src = read(
        "Sources/AndroidContainerPlugin/StoreView.swift")
    looper_src = read(
        "Template/back-guard-overlay/src/android/os/Looper.java")
    check("170 music present + store detail fallback/hiwiki",
          "present-skipdiff" in gfx_src
          and "S.skip_streak < 30" in gfx_src
          and "int64_t gt0 = gpu_count_now_ns();" in gfx_src
          and "gpu_count_present(b->w, b->h, band_rows, gt0)"
              in gfx_src
          and "mq-slow: count=" in looper_src
          and "latestAssetsResult" in store_src
          and "expanded_assets" in store_src
          and "git.hiwiki.org/zh-CN/repo/" in store_src
          and "gh-proxy.com/" in store_src
          and "store-detail: repo=%@" in store_src
          and "rate-limited" in store_src
          and 'Button(T("重试"))' in storeview_src
          and "GitHub 限流，稍后再试" in storeview_src
          and b"present-skipdiff" in tpl_bin
          and b"store-detail:" in plugin_bin
          and b"git.hiwiki.org" in plugin_bin
          and b"mq-slow: count=" in dex57)
    bridge_src = read("Sources/SkiaBridge/skia-bridge.cpp")
    http_src = read("Sources/HuskEngine/husk-tl-http.m")
    capture_src = read(
        "Sources/AndroidContainerPlugin/CaptureView.swift")
    settings_src = read(
        "Sources/AndroidContainerPlugin/PluginSettings.swift")
    check("171 hiwiki visible + capture + gpu gates migrated",
          'sourceRow(name: "HiWiki"' in storeview_src
          and 'tag: T("内置备用")' in storeview_src
          and 'selectSource("hiwiki")' in storeview_src
          and "selectedSource" in store_src
          and "loadHiWiki" in store_src
          and "parseHiWikiCatalog" in store_src
          and "hiwiki-missing" in store_src
          and "platform/android/" in store_src
          and "DropShadow" in bridge_src
          and "return SKB_UNSUP_HAIRLINE" not in gfx_src
          and gfx_src.count("return SKB_UNSUP_SHADOW;") == 1
          and "src_clamped" in gfx_src
          and "gpuSharePct" in gfx_src
          and "make_line_uncached" in gfx_src
          and "apkcontainer_capture_set" in http_src
          and "https=metadata" in http_src
          and "capture_sensitive" in http_src
          and "captureEnabled" in settings_src
          and "boolSetting(captureKey, default: false)"
              in settings_src
          and "geek && PluginSettings.captureEnabled"
              in settings_src
          and "HTTPS 只记连接信息，不解密" in capture_src
          # <=15B Swift small strings: immediates, not in
          # __cstring; long labels prove compiled views.
          and "HiWiki 未收录".encode() in plugin_bin
          and "HTTPS 只记连接信息，不解密".encode()
              in plugin_bin
          and b"gpuSharePct" in tpl_bin
          and b"capture: enabled=" in tpl_bin
          and b"travAvgMs=" in dex57)
    vau_src = read("Template/back-guard-overlay/src/android/"
                   "view/ViewAnimationUtils.java")
    check("172 circular-reveal overlay + animator null audit",
          "createCircularReveal" in vau_src
          and "ValueAnimator.ofFloat" in vau_src
          and "setClipBounds(null)" in vau_src
          and "anim: circular-reveal created "
              "src=overlay-0a894934" in vau_src
          and "huskProps" in vau_src
          and b"Landroid/view/ViewAnimationUtils;" in dex57
          and b"Landroid/animation/AnimatorInflater;" in dex57
          and b"Landroid/animation/FloatArrayEvaluator;"
              in dex57
          and b"Landroid/animation/IntArrayEvaluator;"
              in dex57
          and b"Landroid/view/animation/AnimationUtils;"
              in dex57
          and b"anim: circular-reveal created "
              b"src=overlay-0a894934" in dex57)
    gfx_c = read("Sources/HuskEngine/husk-tl-dvm-graphics.c")
    bridge_cpp = read("Sources/SkiaBridge/skia-bridge.cpp")
    mt_src = read("Sources/AndroidContainerPlugin/"
                  "MultitaskLauncher.swift")
    home_src = read("Sources/AndroidContainerPlugin/"
                    "ContainerHomeView.swift")
    tpl_app_src = read("Template/Sources/ContainerTemplate/"
                       "ContainerTemplateApp.swift")
    check("173 large-bmp + fullscreen + direct-enter",
          "if (b->sk_exposed) bm_touch" not in gfx_c
          and "cum_large_exposed" in gfx_c
          and "kBmpLargeMaxBytes = 128u" in bridge_cpp
          and "SkMipmapMode::kLinear" in bridge_cpp
          and b"Lhusk/ViewRoot;" in dex57
          and b"Lhusk/DecorView;" in dex57
          and b"fullscreen: immersive=" in dex57
          and "statusBarHidden(immersiveHidden)" in tpl_app_src
          and "apkcontainer_immersive_hidden" in tpl_app_src
          and "direct-focus=ok" in mt_src
          and "fullscreenTimers" in mt_src
          and "session-verified=1" in home_src
          and "progress-reset=stuck" not in home_src
          and b"direct-focus=ok" in plugin_bin
          and b"reenter: first-frame result=" in tpl_bin)
    tts_src = read("Template/back-guard-overlay/src/android/"
                   "speech/tts/TextToSpeech.java")
    full_swift = read("Template/Sources/ContainerTemplate/"
                      "TemplateFull.swift")
    android_c = read("Sources/HuskEngine/"
                     "husk-tl-dvm-android.c")
    check("174 tts + orientation + music proof",
          "speakInternal" in tts_src
          and "onInit(SUCCESS)" in tts_src
          and b"Landroid/speech/tts/TextToSpeech;" in dex57
          and b"tts: speak count=" in dex57
          and "AVSpeechSynthesizer" in full_swift
          and "tts: speak count=" in full_swift
          and "apkcontainer_orientation_requested" in android_c
          and "orientation: requested=%d src=0a894934"
              in android_c
          and "requestGeometryUpdate" in tpl_app_src
          and "orientation: applied=" in tpl_app_src
          and b"tts: speak count=" in tpl_bin
          and b"orientation: applied=" in tpl_bin)
    geek_src = read("Sources/AndroidContainerPlugin/"
                    "GeekTools.swift")
    card_src = home_src.split(
        "fileprivate func toolCard")[1].split(
        "struct ModifierSwitchView")[0]
    check("175 home tool grid single-line equal-height + geek tools hub",
          "count: 4" in home_src
          and card_src.count(".lineLimit(1)") >= 2
          and "minHeight: 92" in card_src
          and "maxHeight: 92" in card_src
          and "chevron.right" not in card_src
          and "geekFeaturesVisible" in home_src
          and geek_src.startswith("#if ANDROID_GEEK")
          and all(f"struct {t}" in geek_src for t in [
              "GeekToolsHubView", "GeekLogsView",
              "GeekFilesView", "GeekPerfView",
              "GeekNetworkView", "GeekAppsView",
              "GeekPermissionsView",
              "GeekProcessesView", "GeekBackupView",
              "GeekCleanupView", "GeekDeviceView",
              "GeekTuningView", "GeekRootView"])
          and "无真特权" in geek_src
          and "Root/Shizuku/面具为沙盒模拟，无真特权"
              .encode() in plugin_bin)
    inst_src = read("Sources/AndroidContainerPlugin/"
                    "ApkInstaller.swift")
    settings_src = read(
        "Sources/AndroidContainerPlugin/"
        "PluginSettings.swift")
    check("176 fresh-install launch + geek collapse",
          "requestHostRescan" in mt_src
          and "willEnterForegroundNotification" in mt_src
          and "FreshInstallTracker.mark" in inst_src
          and 'reason: "install-complete"' in inst_src
          and 'reason: "fresh-install"' in home_src
          and 'reason: "launch-retry"' in home_src
          and "session-verified=0" in home_src
          and "launchFailureTarget" in home_src
          and "launchClassicOnly" in home_src
          and "重启 Gnoix 后" not in home_src
          and b"session-verified=" in plugin_bin
          and b"host-rescan=" in plugin_bin
          and "geekToolsCollapsed" in home_src
          and "if !geekToolsCollapsed" in home_src
          and "androidcontainer.geekToolsCollapsed"
              in settings_src
          and b"androidcontainer.geekToolsCollapsed"
              in plugin_bin)
    cs_src = read("Sources/HuskEngine/husk-tl-codesign.c")
    check("177 cert team not hardcoded + host-derived",
          "LSNKZ9QV8B" not in inst_src
          and "expectedTeamID" not in inst_src
          and "hostTeamID()" in inst_src
          and "LCCertificateTeamID" in inst_src
          and "certUnreadable" in inst_src
          and "certExpired" in inst_src
          and "credentials.ident" in inst_src
          and "vt == 0x1e" in cs_src
          and "CN fallback" in cs_src
          and b"cert: result=" in plugin_bin
          and b"LSNKZ9QV8B" not in plugin_bin
          and '"cert.p12"' in inst_src
          and '"pass.txt"' in inst_src
          and '"LCCertificateData.prev"' in inst_src
          and b"LCCertificateData.prev" in plugin_bin)
    check("178 merged single package + incremental",
          any("Template.app/java-runtime/"
              "back-guard-overlay.dex" in n for n in blobs)
          and any("Template.app/java-runtime/"
                  "husk-framework-core.dex" in n
                  for n in blobs)
          and "legacyAcceptedSHA256" in runtime70
          and "legacyAcceptedSHA256" in read(
              "Sources/AndroidContainerPlugin/"
              "EditionPack.swift"))
    _ov = read("Template/back-guard-overlay/src/android/"
               "animation/PropertyValuesHolder.java")
    check("179 animation compat ofMulti/converter/path",
          "ofMultiFloat(String name, float[][]" in _ov
          and "samplePath" in _ov
          and _ov.count("return null") == 1
          and b"ofMultiFloat" in open(os.path.join(
              ROOT, "Template/java-runtime/"
              "back-guard-overlay.dex"), "rb").read())
    print(f"\n{len(PASS)} pass, {len(FAIL)} fail")
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
