#!/usr/bin/env python3
"""Mutation tests for check-log.py."""
import subprocess
import sys
import tempfile
import os

PERM = ("perm: mask=1535 cam=0 mic=0 loc=0 notif=0 photos=0 "
        "contacts=0 calendar=1 motion=0 bluetooth=0 req=2 grant=1 "
        "deny=0 locFix=0 notifPosted=1 micSamples=0 photo=0 pick=0 "
        "btState=5 btFound=0 btConn=0 btGatt=0 ctQuery=0 ctRows=0 "
        "ctWrite=0 calendarBit=1 src=0a894934")
FULL = ("full: calRows=12 calWrites=1 speech=2 speechErr=0 bioOk=1 "
        "bioFail=0 mediaRows=30 mediaExp=1 camFrames=90 camPhoto=1 "
        "rec=1 video=1 share=1 docPick=2 docCreate=1 clipSet=1 "
        "clipGet=1 clipChanged=1 notifAct=1 notifActPosted=1 "
        "btSrv=3 advDropped=1 input=5 status=4 localNet=1 "
        "tracking=2 src=0a894934")
GUEST = ("full-guest: status calls=9 calRows=12 speech=2 bio=1 "
         "media=30 camFrames=90 share=1 doc=3 clip=2 notifAct=1 "
         "btSrv=3 status=4 mask=1535 src=overlay-0a894934")
ZH = "zh: loaded=273 hit=12 miss=1 src=0a894934"
UPD = ("template-update: from=legacy to=1.0.1-52259de0 "
       "result=ok reason=none notice=0 src=0a894934")
BACK = "back: level=stay inner=2 home=1 stay=1 stack=1 src=overlay-0a894934"
HINT1 = "back: hint count=1 src=0a894934"
SW = ("switches: gpu=1/file skia=0/file vsync120=1/file "
      "fpsOverlay=0/file shizuku=1/file root=1/file "
      "modifier=1/file adblock=1/file "
      "tripleExit=1/file src=0a894934")
MOD = ["mod: enabled=1 src=0a894934",
       "mod: attach=1 pid=123 regions=40 writableMB=512 src=0a894934",
       "mod: scanHits=3 type=0 mode=0 truncated=0 src=0a894934",
       "mod: write=ok addr=0x1000 size=4 ok=1 fail=0 src=0a894934",
       "mod: freeze=1 writes=5 fails=0 src=0a894934",
       "mod: speed=2.00 src=0a894934",
       "mod: form=bead radius=16 border=0.75 shadow=14 alpha=0.80 passthrough=1 src=0a894934",
       "mod: form=expand edge=right radius=16 springMs=360 damping=0.76 src=0a894934",
       "mod: tap n=1 open=1 src=0a894934",
       "mod: drag=panel-start n=1 src=0a894934",
       "mod: drag=panel-end n=1 x=210 y=430 src=0a894934",
       "mod: form=collapse edge=right radius=16 durationMs=190 src=0a894934",
       "mod: tap n=2 open=0 src=0a894934",
       "mod: drag=start n=1 src=0a894934",
       "mod: drag=end n=1 snap=left x=16 y=520 src=0a894934",
       "mod: drag=start n=2 src=0a894934",
       "mod: drag=end n=2 snap=right x=424 y=300 src=0a894934",
       "adblock: enabled=1 blocked=0 checked=0 src=0a894934",
       "adblock: blocked=2 checked=9 host=ads.example.com src=0a894934",
       "adb: cmd=shell target=remote result=ok total=1 src=0a894934",
       "adb: connect=192.168.1.10:5555 result=ok total=2 src=0a894934",
       "time: mode=speed offset=3600000 speed=2.00 src=0a894934",
       "loc: lat=39.9042 lng=116.4074 count=1 src=0a894934",
       "magisk: install=ok id=demo files=3 src=0a894934",
       "magisk: overlay=2 src=0a894934"]
PRIV = ("privilege: shizuku=1 root=1 ping=3 auth=2 process=1 "
        "su=2 attach=1 userService=1 src=0a894934")
GPRIV = ("privilege-guest: shizuku=1 root=1 sm=1 "
         "shizukuPing=1 src=overlay-0a894934")
SHIM = ("shim: table=459 real=275 degraded=184 system=434 "
        "hitReal=3 hitDegraded=1 hitSystem=2 src=0a894934")
DEG = "shim: degraded bound glob src=0a894934"
ENG = "engine: kind=native grade=部分 render=partial src=0a894934"
AOTI = "AOT·libsqliteJni.so 转换=过 签名=过 大小=512KiB src=0a894934"
AOTP = ("AOT证明 尝试=1 转换签名=1 缓存命中=0 缓存未命中=1 "
        "跳过=0 超96MB=0 并行=1 逐库行=1/16 src=0a894934")
INSTALL = ("install: pkg=com.example totalMs=1200 unpackMs=300 "
           "aotMs=700 convertMs=500 signMs=150 registerMs=100 "
           "cacheHit=0 cacheMiss=1 parallel=1 libs=1 "
           "progress=100 src=0a894934")
LAUNCH_NOLB = ("plugin: launch 多任务=开 JIT=开 链=多任务 "
               "jitWait=否 loopback=无 jit=跳过 reqID=ABC12345")
AOTL = "AOT·libsqliteJni.so dlopen=过 绑定=过 未解析=0 镜像=AOT src=0a894934"
AOTS = "AOT证明 加载=1 AOT镜像=1 未解析合计=0 src=0a894934"
LIBCORE = "libcore: natives=3/3 systemInit=ok src=0a894934"
BOOT = ("boot: stage=xmem-alias ms=12 gaps=9 tries=3 "
        "deltaMiB=256 result=ok src=0a894934")
SURF = ("surface: reason=launch w=1179 h=2556 scale=3.00 "
        "origin=0,0 window=393x852 render=1179x2556 "
        "fullscreen=1 result=ok src=0a894934")
GUARD = ("crash-guard: installed=1 signals=4 stage=java-boot "
         "src=0a894934")
BASE = [ZH, UPD, "template: 1.0.1-52259de0 启动", BOOT, GUARD,
        LIBCORE, SURF,
        AOTI, AOTP, INSTALL, LAUNCH_NOLB, ENG,
        SHIM, PERM, FULL, GUEST, BACK, SW, PRIV, GPRIV,
        DEG, AOTL, AOTS] + MOD
OFF = [ln.replace("modifier=1/file", "modifier=0/file")
         .replace("adblock=1/file", "adblock=0/file")
         .replace("shizuku=1/file", "shizuku=0/file")
         .replace("root=1/file", "root=0/file")
         .replace(PRIV, "privilege: shizuku=0 root=0 ping=0 "
                        "auth=0 process=0 su=0 attach=0 "
                        "userService=0 src=0a894934")
         .replace(GPRIV, "privilege-guest: shizuku=0 root=0 "
                         "sm=1 shizukuPing=0 src=overlay-0a894934")
       for ln in BASE
       if not any(k in ln for k in
                  ("scanHits", "mod: write", "mod: freeze",
                   "mod: speed", "mod: attach", "mod: drag",
                   "mod: tap", "mod: form", "blocked=2"))]
OFF = OFF + ["mod: enabled=0 src=0a894934",
             "adblock: enabled=0 blocked=0 checked=0 src=0a894934"]
FROZEN = [
    "input: enq session=1 seq=31 phase=0 enq=31 poll=915 frames=63",
    "input: enq session=1 seq=34 phase=5 enq=34 poll=2241 frames=65",
]
HEALTHY = [
    "input: enq session=1 seq=31 phase=0 enq=31 poll=915 frames=63",
    "input: enq session=1 seq=40 phase=2 enq=40 poll=2241 frames=160",
]


def run(lines):
    with tempfile.NamedTemporaryFile("w", suffix=".log",
                                     delete=False) as fh:
        fh.write("\n".join(lines) + "\n")
        path = fh.name
    try:
        r = subprocess.run([sys.executable, "check-log.py", path],
                           capture_output=True, text=True)
        return r.returncode
    finally:
        os.unlink(path)


def mutate(lines, old, new):
    return [ln.replace(old, new) for ln in lines]


# >16 truncation fixtures: shown lines cap at 16, summary
# counts stay full (install 尝试=20: shown 15 过 + 1 跳过,
# unshown 3 ready + 1 skipped; launch 加载=20: shown
# 15 AOT + 1 JIT, AOT镜像=18 within shown+unshown).
INSTALL16 = [f"AOT·lib{i}.so 转换=过 签名=过 大小=512KiB src=0a894934"
             for i in range(15)] + [
    "AOT·libskip.so 转换=跳过非arm64 签名=无 大小=64KiB src=0a894934",
    "AOT证明 尝试=20 转换签名=18 缓存命中=0 缓存未命中=18 "
    "跳过=2 超96MB=0 并行=4 逐库行=16/16 src=0a894934",
    INSTALL.replace("cacheMiss=1", "cacheMiss=18")
           .replace("parallel=1", "parallel=4")
           .replace("libs=1", "libs=20")]
LAUNCH16 = [f"AOT·lib{i}.so dlopen=过 绑定=过 未解析=0 镜像=AOT src=0a894934"
            for i in range(15)] + [
    "AOT·libjit.so dlopen=未用 绑定=过 未解析=0 镜像=JIT src=0a894934",
    "AOT证明 加载=20 AOT镜像=18 未解析合计=0 src=0a894934"]
DEG16 = [f"shim: degraded bound sym{i} src=0a894934" for i in range(16)]
SKIP_LINE = "AOT·libskip.so 转换=跳过非arm64 签名=无 大小=64KiB src=0a894934"
FAIL_LINE = "AOT·libfail.so 转换=失败 签名=无 大小=64KiB src=0a894934"


def with_install2(extra):
    lines = mutate(mutate(mutate(BASE, "尝试=1", "尝试=2"),
                          "跳过=0", "跳过=1"),
                   "逐库行=1/16", "逐库行=2/16")
    return lines + [extra]


CLEAN = [ln.replace("template: 1.0.1-52259de0 启动",
                     "template: 1.0.1-52259de0-clean 启动")
           .replace("to=1.0.1-52259de0 result=",
                    "to=1.0.1-52259de0-clean result=")
           .replace(" shizuku=0/file root=0/file"
                    " modifier=0/file", "")
         for ln in OFF
         if not ln.startswith("mod:")
         and not ln.startswith("privilege: shizuku=")]

CASES = [
    ("ok exercised", BASE, 0),
    ("w67 crash shape in w71 session",
     BASE + ["java: libcore's natives did not all load",
             "javaapp main thread ended NoClassDefFoundError: "
             "java/lang/System failed to initialise",
             "ended: reason=crash-before-frame swaps=0 src=0a894934"], 1),
    ("w67 crash shape old stamp",
     ["template: 4.0.0-w67 启动",
      "java: libcore's natives did not all load",
      "ended: reason=crash-before-frame swaps=0 src=w67"], 1),
    ("libcore natives 2/3",
     mutate(BASE, "natives=3/3", "natives=2/3"), 1),
    ("libcore systemInit fail",
     mutate(BASE, "systemInit=ok", "systemInit=fail"), 1),
    ("libcore line missing",
     [ln for ln in BASE if not ln.startswith("libcore:")], 1),
    ("libcore forged src",
     mutate(BASE, "systemInit=ok src=0a894934",
            "systemInit=ok src=w67"), 1),
    ("xmem-alias tries absurd",
     mutate(BASE, "tries=3", "tries=9999"), 1),
    ("xmem-alias far kept but libcore ok (AOT path)",
     mutate(mutate(BASE, "deltaMiB=256 result=ok",
                   "deltaMiB=256 result=far-alias-kept"),
            "deltaMiB=256", "deltaMiB=409600"), 0),
    ("frozen tail no heal", BASE + FROZEN, 1),
    ("frozen tail healed", BASE + FROZEN + [
        "freeze-detected: stage=1 action=redraw swaps=65 rate3s=2 inputs=3 src=0a894934",
        "freeze-recovered: stage=1 swaps=90 rate2s=25 src=0a894934"], 0),
    ("healthy tail", BASE + HEALTHY, 0),
    ("no switches line",
     [ln for ln in BASE if not ln.startswith("switches:")], 1),
    ("privilege off ok", OFF, 0),
    ("shizuku off leak",
     mutate(BASE, "shizuku=1/file", "shizuku=0/file"), 1),
    ("root off su leak",
     mutate(BASE, "root=1/file", "root=0/file"), 1),
    ("shizuku on no ping",
     mutate(BASE, "ping=3", "ping=0"), 1),
    ("sm not 1", mutate(BASE, "sm=1", "sm=0"), 1),
    ("no privilege line",
     [ln for ln in BASE if not ln.startswith("privilege:")], 1),
    ("no privilege-guest line",
     [ln for ln in BASE if "privilege-guest" not in ln], 1),
    ("switch source missing",
     mutate(BASE, "shizuku=1/file", "shizuku=1"), 1),
    ("privilege switch mismatch",
     mutate(BASE, "privilege: shizuku=1", "privilege: shizuku=0"), 1),
    ("iservicemanager npe", BASE + [
        "Caused by: java.lang.NullPointerException: Attempt to "
        "invoke interface method "
        "'android/os/IServiceManager.getService"
        "(Ljava/lang/String;)Landroid/os/IBinder;' on a null "
        "object reference"], 1),
    ("old w59 log", mutate(mutate(BASE, "0a894934", "w59"), "52259de0", "w59"), 2),
    ("old w58 log", mutate(mutate(BASE, "0a894934", "w58"), "52259de0", "w58"), 2),
    ("old w57 log", mutate(mutate(BASE, "0a894934", "w57"), "52259de0", "w57"), 2),
    ("no stamp", BASE[3:], 2),
    ("unexercised", [ZH, UPD, BASE[2], GUARD, LIBCORE,
                     PERM.replace("req=2", "req=0")
                         .replace("notifPosted=1", "notifPosted=0"),
                     "full: " + " ".join(
                         f"{k}=0" for k in
                         ["calRows", "calWrites", "speech", "speechErr",
                          "bioOk", "bioFail", "mediaRows", "mediaExp",
                          "camFrames", "camPhoto", "rec", "video",
                          "share", "docPick", "docCreate", "clipSet",
                          "clipGet", "clipChanged", "notifAct",
                          "notifActPosted", "btSrv", "advDropped",
                          "input", "status", "localNet", "tracking"])
                     + " src=0a894934",
                     GUEST, BACK, SW, PRIV, GPRIV, SHIM, DEG, ENG, AOTI, AOTP, INSTALL, LAUNCH_NOLB, AOTL, AOTS] + MOD, 3),
    ("mask out of range", mutate(BASE, "mask=1535", "mask=4095"), 1),
    ("calendarBit mismatch",
     mutate(BASE, "calendarBit=1", "calendarBit=0"), 1),
    ("contacts leak", mutate(BASE, "ctRows=0", "ctRows=5"), 1),
    ("calendar leak",
     mutate(mutate(BASE, "mask=1535", "mask=511"),
            "calendarBit=1", "calendarBit=0"), 1),
    ("missing full field", mutate(BASE, "camFrames=90 ", ""), 1),
    ("negative counter", mutate(BASE, "input=5", "input=-1"), 1),
    ("no guest line", [ln for ln in BASE if "full-guest" not in ln], 1),
    ("no full line", [ZH, UPD, BASE[2], PERM, GUEST], 1),
    ("perm src wrong", mutate(BASE, "src=0a894934", "src=w52"), 1),
    ("no zh line", [ln for ln in BASE if not ln.startswith("zh:")], 1),
    ("zh loaded wrong", mutate(BASE, "loaded=273", "loaded=12"), 1),
    ("no template-update", [ln for ln in BASE
                            if "template-update" not in ln], 1),
    ("freeze unresolved", BASE + [
        "freeze-detected: stage=1 action=redraw swaps=94 inputs=3 frozenSec=9 src=0a894934"], 1),
    ("freeze recovered", BASE + [
        "freeze-detected: stage=1 action=redraw swaps=94 inputs=3 frozenSec=9 src=0a894934",
        "freeze-recovered: stage=1 swaps=120 src=0a894934"], 0),
    ("root finish unguarded", [ln for ln in BASE
                               if "back: level" not in ln] + [
        "I/Husk: the last activity finishes"], 1),
    ("root finish guarded", BASE + [
        "I/Husk: the last activity finishes",
        "I/Husk: back: root finish ignored, home kept level=stay stack=1 src=overlay-0a894934"], 0),
    ("ended limit missing", BASE + [
        "ended: reason=shown restart=3 limit=0 src=0a894934"], 1),
    ("ended limit ok", BASE + [
        "ended: reason=shown restart=3 limit=1 src=0a894934"], 0),
    ("no shim line",
     [ln for ln in BASE if not ln.startswith("shim: table")], 1),
    ("shim table wrong", mutate(BASE, "table=459", "table=458"), 1),
    ("shim degraded wrong",
     mutate(BASE, "degraded=184", "degraded=0"), 1),
    ("degraded hit unnamed",
     [ln for ln in BASE if "degraded bound" not in ln], 1),
    ("engine grade inflated",
     mutate(BASE, "grade=部分", "grade=基线"), 1),
    ("xamarin not unsupported",
     mutate(mutate(BASE, "kind=native", "kind=xamarin"),
            "grade=部分", "grade=部分"), 1),
    ("xamarin unsupported ok",
     mutate(mutate(BASE, "kind=native", "kind=xamarin"),
            "grade=部分", "grade=不支持"), 0),
    ("flutter partial ok",
     mutate(BASE, "kind=native", "kind=flutter"), 0),
    ("aot unresolved negative",
     mutate(BASE, "未解析=0", "未解析=-1"), 1),
    ("aot dlopen invalid",
     mutate(BASE, "dlopen=过", "dlopen=maybe"), 1),
    ("aot dlopen image mismatch",
     mutate(BASE, "镜像=AOT", "镜像=JIT"), 1),
    ("aot summary undercount",
     mutate(mutate(BASE, "未解析=0 镜像", "未解析=5 镜像"),
            "未解析合计=0", "未解析合计=2"), 1),
    ("no aot proof",
     [ln for ln in BASE if "AOT证明" not in ln], 1),
    ("engine no launch line",
     [ln for ln in BASE if "dlopen=" not in ln
      and "加载=" not in ln], 3),
    ("old w61 log", mutate(mutate(BASE, "0a894934", "w61"), "52259de0", "w61"), 2),
    ("old freeze log", [
        "template: 4.0.0-w51 启动",
        "fps: 滚动 2 秒峰值 0 swaps=94",
        "fps: 滚动 2 秒峰值 0 swaps=94",
        "fps: 滚动 2 秒峰值 0 swaps=94",
        "I/Husk: the last activity finishes"], 1),
    # --- independent-verify BLOCKED items: forged proof lines
    # that used to exit 0, plus legitimate-zero/truncation
    # positives that must not be false-killed.
    ("install arithmetic forged 99/3/0",
     mutate(mutate(BASE, "尝试=1", "尝试=99"),
            "转换签名=1", "转换签名=3"), 1),
    ("install perlib 99/16",
     mutate(BASE, "逐库行=1/16", "逐库行=99/16"), 1),
    ("install perlib shown mismatch",
     mutate(mutate(mutate(BASE, "尝试=1", "尝试=2"),
                   "转换签名=1", "转换签名=2"),
            "逐库行=1/16", "逐库行=2/16"), 1),
    ("install composition forged",
     mutate(mutate(BASE, "转换签名=1", "转换签名=0"),
            "跳过=0", "跳过=1"), 1),
    ("launch summary forged 99/99 shown1",
     mutate(mutate(BASE, "加载=1", "加载=99"),
            "AOT镜像=1", "AOT镜像=99"), 1),
    ("launch loaded2 shown1",
     mutate(mutate(BASE, "加载=1", "加载=2"),
            "AOT镜像=1", "AOT镜像=2"), 1),
    ("launch images0 shown aot1",
     mutate(BASE, "AOT镜像=1", "AOT镜像=0"), 1),
    ("oversize no guard tag",
     mutate(BASE, "大小=512KiB", "大小=200000KiB"), 1),
    ("oversize guard but count0",
     mutate(BASE, "大小=512KiB src=0a894934",
            "大小=200000KiB 守卫=超96MB仍转换 src=0a894934"), 1),
    ("guard tag on small lib",
     mutate(mutate(BASE, "大小=512KiB src=0a894934",
                   "大小=512KiB 守卫=超96MB仍转换 src=0a894934"),
            "超96MB=0", "超96MB=1"), 1),
    ("java grade inflated",
     mutate(mutate(BASE, "kind=native", "kind=java"),
            "grade=部分", "grade=能跑"), 1),
    ("java grade unsupported forged",
     mutate(mutate(BASE, "kind=native", "kind=java"),
            "grade=部分", "grade=不支持"), 1),
    ("shim hits zero but named",
     mutate(mutate(mutate(BASE, "hitReal=3", "hitReal=0"),
                   "hitDegraded=1", "hitDegraded=0"),
            "hitSystem=2", "hitSystem=0"), 1),
    ("shim hitDegraded3 named1",
     mutate(BASE, "hitDegraded=1", "hitDegraded=3"), 1),
    ("shim named over cap17",
     mutate([ln for ln in BASE if "degraded bound" not in ln],
            "hitDegraded=1", "hitDegraded=17")
     + DEG16 + ["shim: degraded bound sym16 src=0a894934"], 1),
    ("install summary missing",
     [ln for ln in BASE if "尝试=" not in ln], 1),
    ("install proof file absent line only",
     mutate(BASE, AOTP,
            "AOT证明 无安装证明文件（旧容器，更新模板后有） src=0a894934"), 1),
    ("aot sign mismatch",
     mutate(BASE, "转换=过 签名=过", "转换=过 签名=无"), 1),
    ("launch unresolved sum undercount",
     [ln for ln in BASE if "dlopen=" not in ln and "加载=" not in ln]
     + ["AOT·liba.so dlopen=过 绑定=过 未解析=2 镜像=AOT src=0a894934",
        "AOT·libb.so dlopen=过 绑定=过 未解析=3 镜像=AOT src=0a894934",
        "AOT证明 加载=2 AOT镜像=2 未解析合计=4 src=0a894934"], 1),
    ("java baseline ok",
     mutate(mutate(BASE, "kind=native", "kind=java"),
            "grade=部分", "grade=基线"), 0),
    ("java gms partial ok",
     mutate(BASE, "kind=native", "kind=java"), 0),
    ("install reuse ok",
     mutate(BASE, "转换=过 签名=过", "转换=沿用 签名=沿用"), 0),
    ("install skip non-arm64 ok", with_install2(SKIP_LINE), 0),
    ("install convert fail counted skip ok",
     with_install2(FAIL_LINE), 0),
    ("oversize with guard ok",
     mutate(mutate(BASE, "大小=512KiB src=0a894934",
                   "大小=200000KiB 守卫=超96MB仍转换 src=0a894934"),
            "超96MB=0", "超96MB=1"), 0),
    ("boundary 98304KiB no guard ok",
     mutate(BASE, "大小=512KiB", "大小=98304KiB"), 0),
    ("boundary 98304KiB guard ok",
     mutate(mutate(BASE, "大小=512KiB src=0a894934",
                   "大小=98304KiB 守卫=超96MB仍转换 src=0a894934"),
            "超96MB=0", "超96MB=1"), 0),
    ("install over16 truncation ok",
     [ln for ln in BASE if ln not in (AOTI, AOTP)] + INSTALL16, 0),
    ("launch over16 truncation ok",
     [ln for ln in BASE if ln not in (AOTL, AOTS)] + LAUNCH16, 0),
    ("shim hitDegraded20 named16 ok",
     mutate([ln for ln in BASE if "degraded bound" not in ln],
            "hitDegraded=1", "hitDegraded=20") + DEG16, 0),
    ("shim zero degraded no named ok",
     mutate([ln for ln in BASE if "degraded bound" not in ln],
            "hitDegraded=1", "hitDegraded=0"), 0),
    ("shim all hits zero no named ok",
     mutate(mutate(mutate(
         [ln for ln in BASE if "degraded bound" not in ln],
         "hitReal=3", "hitReal=0"),
         "hitDegraded=1", "hitDegraded=0"),
         "hitSystem=2", "hitSystem=0"), 0),
    ("perf cpu0 gpu0 ok", BASE + [
        "帧率显示开关开 src=0a894934",
        "perf-overlay: cpu=0 memMB=512 gpuEst=0 samples=1 src=0a894934"], 0),
    ("install zero libs jit launch ok",
     mutate(mutate(mutate(mutate(mutate(
         [ln for ln in BASE if ln != AOTI],
         "尝试=1", "尝试=0"),
         "转换签名=1", "转换签名=0"),
         "逐库行=1/16", "逐库行=0/16"),
         "dlopen=过 绑定=过 未解析=0 镜像=AOT",
         "dlopen=未用 绑定=过 未解析=0 镜像=JIT"),
         "AOT镜像=1", "AOT镜像=0"), 0),
    ("launch jit ok",
     mutate(mutate(BASE,
                   "dlopen=过 绑定=过 未解析=0 镜像=AOT",
                   "dlopen=未用 绑定=过 未解析=0 镜像=JIT"),
            "AOT镜像=1", "AOT镜像=0"), 0),
    ("launch unresolved sum exact ok",
     [ln for ln in BASE if "dlopen=" not in ln and "加载=" not in ln]
     + ["AOT·liba.so dlopen=过 绑定=过 未解析=2 镜像=AOT src=0a894934",
        "AOT·libb.so dlopen=过 绑定=过 未解析=3 镜像=AOT src=0a894934",
        "AOT证明 加载=2 AOT镜像=2 未解析合计=5 src=0a894934"], 0),
    ("launch running summaries ok",
     BASE + ["AOT·libb.so dlopen=过 绑定=过 未解析=0 镜像=AOT src=0a894934",
             "AOT证明 加载=2 AOT镜像=2 未解析合计=0 src=0a894934"], 0),
    ("triple swipe exit ok", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: hint count=1 src=0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: hint count=2 src=0a894934",
        "back: level=exit count=3 src=overlay-0a894934",
        "back: level=exit count=3 src=0a894934",
        "back: exit-open ok=1 reason=bridge-minimize src=0a894934",
        "back: exit-closed ok=1 reason=bridge-minimize src=0a894934"], 0),
    ("triple exit no open fail", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: hint count=1 src=0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: hint count=2 src=0a894934",
        "back: level=exit count=3 src=overlay-0a894934"], 1),
    ("triple exit open fail", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: hint count=1 src=0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: hint count=2 src=0a894934",
        "back: level=exit count=3 src=overlay-0a894934",
        "back: exit-open ok=0 reason=bridge-minimize-still-focused src=0a894934"], 1),
    ("hint mismatch fail", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: hint count=2 src=0a894934"], 1),
    ("hint missing fail", BASE + [
        "back: level=stay count=1 src=overlay-0a894934"], 1),
    ("exit without counts", BASE + [
        "back: level=exit count=3 src=overlay-0a894934"], 1),
    ("exit count wrong", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: level=exit count=2 src=overlay-0a894934"], 1),
    ("stay count only ok", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: hint count=1 src=0a894934"], 0),
    ("stay1 inner stay2 exit fail", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: level=inner stack=2 src=overlay-0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: level=exit count=3 src=overlay-0a894934"], 1),
    ("stay1 stay1 stay2 exit fail", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: level=stay count=1 src=overlay-0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: level=exit count=3 src=overlay-0a894934"], 1),
    ("stay1 home stay2 exit fail", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: level=home stack=1 src=overlay-0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: level=exit count=3 src=overlay-0a894934"], 1),
    ("adblock blocked>checked fail",
     mutate(BASE, "blocked=2 checked=9", "blocked=20 checked=9"),
     1),
    ("adblock count backwards fail", BASE + [
        "adblock: blocked=1 checked=10 host=x.example.com src=0a894934"],
     1),
    ("adblock off but blocked fail",
     mutate(BASE, "adblock=1/file", "adblock=0/file"), 1),
    ("modifier on no attach fail",
     [ln for ln in BASE if "mod: attach" not in ln], 1),
    ("modifier off scan leak fail",
     mutate(BASE, "modifier=1/file", "modifier=0/file"), 1),
    ("mod speed invalid fail",
     mutate(BASE, "mod: speed=2.00", "mod: speed=3.00"), 1),
    ("mod scanHits nonnumeric fail",
     mutate(BASE, "scanHits=3", "scanHits=many"), 1),
    ("adb total repeat fail", BASE + [
        "adb: cmd=pm target=local result=ok total=1 src=0a894934"], 1),
    ("adb result invalid fail",
     mutate(BASE, "result=ok total=1", "result=maybe total=1"),
     1),
    ("recovery word in log fail",
     BASE + ["lock 恢复码生成 src=0a894934"], 1),
    ("no adblock line fail",
     [ln for ln in BASE if "adblock:" not in ln], 1),
    ("scanHits over cap fail",
     mutate(BASE, "scanHits=3", "scanHits=100001"), 1),
    ("scanHits at cap ok",
     mutate(BASE, "scanHits=3", "scanHits=100000"), 0),
    ("write ok but ok=0 fail",
     mutate(BASE, "ok=1 fail=0", "ok=0 fail=0"), 1),
    ("freeze writes regression fail",
     BASE + ["mod: freeze=1 writes=3 fails=0 src=0a894934"], 1),
    ("freeze writes stable ok",
     BASE + ["mod: freeze=1 writes=5 fails=0 src=0a894934"], 0),
    ("adb total jump fail",
     mutate(BASE, "total=2", "total=9"), 1),
    ("adb pair ok", BASE + [
        "adb: pair=192.168.1.10:37129 result=ok total=3 src=0a894934"], 0),
    ("adb pair fail reason ok", BASE + [
        "adb: pair=192.168.1.10:37129 result=fail "
        "reason=wrong-code total=3 src=0a894934"], 0),
    ("adb pair fail no reason", BASE + [
        "adb: pair=192.168.1.10:37129 result=fail total=3 src=0a894934"], 1),
    ("clean session ok", CLEAN, 0),
    ("clean geek switch leak fail",
     mutate(CLEAN, "adblock=0/file",
            "shizuku=1/file adblock=0/file"), 1),
    ("clean mod line leak fail",
     CLEAN + ["mod: enabled=0 src=0a894934"], 1),
    ("drag no snap fail",
     mutate(BASE, "snap=left ", ""), 1),
    ("drag snap left x wrong fail",
     mutate(BASE, "snap=left x=16", "snap=left x=90"), 1),
    ("drag snap right x wrong fail",
     mutate(BASE, "snap=right x=424", "snap=right x=44"), 1),
    ("drag end without start fail",
     [ln for ln in BASE if "mod: drag=start n=1" not in ln], 1),
    ("drag start without end fail",
     [ln for ln in BASE
      if "mod: drag=end n=2" not in ln], 1),
    ("drag count jump fail",
     mutate(BASE, "mod: drag=start n=2",
            "mod: drag=start n=5"), 1),
    ("drag count backwards fail", BASE + [
        "mod: drag=start n=1 src=0a894934",
        "mod: drag=end n=1 snap=left x=16 y=520 src=0a894934"], 1),
    ("panel drag end without start fail",
     [ln for ln in BASE
      if "drag=panel-start" not in ln], 1),
    ("tap inside drag fail", BASE + [
        "mod: drag=start n=3 src=0a894934",
        "mod: tap n=3 open=1 src=0a894934",
        "mod: drag=end n=3 snap=left x=16 y=520 src=0a894934"], 1),
    ("tap count jump fail",
     mutate(BASE, "mod: tap n=2", "mod: tap n=9"), 1),
    ("drag coord out of bounds fail",
     mutate(BASE, "snap=left x=16 y=520",
            "snap=left x=16 y=10"), 1),
    ("drag off leak fail",
     mutate(BASE, "modifier=1/file", "modifier=0/file"), 1),
    ("no drag unexercised",
     [ln for ln in BASE if "mod: drag" not in ln], 3),
    ("no panel drag unexercised",
     [ln for ln in BASE if "drag=panel" not in ln], 3),
    ("drag third ok", BASE + [
        "mod: drag=start n=3 src=0a894934",
        "mod: drag=end n=3 snap=right x=424 y=200 src=0a894934"], 0),
    ("fake exit-open no reason fail", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: hint count=1 src=0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: hint count=2 src=0a894934",
        "back: level=exit count=3 src=overlay-0a894934",
        "back: exit-open ok=1 src=0a894934"], 1),
    ("bridge exit no closed fail", BASE + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: hint count=1 src=0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: hint count=2 src=0a894934",
        "back: level=exit count=3 src=overlay-0a894934",
        "back: exit-open ok=1 reason=bridge-minimize src=0a894934"], 1),
    ("triple off suppressed ok",
     mutate(BASE, "tripleExit=1/file", "tripleExit=0/file") + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: hint count=1 tripleExit=0 src=0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: hint count=2 tripleExit=0 src=0a894934",
        "back: level=exit count=3 src=overlay-0a894934",
        "back: exit-suppressed tripleExit=0 src=0a894934"], 0),
    ("triple off but opened fail",
     mutate(BASE, "tripleExit=1/file", "tripleExit=0/file") + [
        "back: level=stay count=1 src=overlay-0a894934",
        "back: hint count=1 tripleExit=0 src=0a894934",
        "back: level=stay count=2 src=overlay-0a894934",
        "back: hint count=2 tripleExit=0 src=0a894934",
        "back: level=exit count=3 src=overlay-0a894934",
        "back: exit-open ok=1 reason=bridge-minimize src=0a894934",
        "back: exit-closed ok=1 reason=bridge-minimize src=0a894934"], 1),
    ("perf buckets ok", BASE + [
        "perf: cpu=240 cpuDevice=40 cores=6 windowMs=1000 javaMain=110 render=80 host=10 aux=5 "
        "other=35 threads=42 top=main topCpu=110 fps=100 src=0a894934"], 0),
    ("perf buckets fake fail", BASE + [
        "perf: cpu=240 cpuDevice=40 cores=6 windowMs=1000 javaMain=10 render=10 host=0 aux=0 "
        "other=0 threads=42 top=main topCpu=10 fps=100 src=0a894934"], 1),
    ("mod minimize snap restore ok", BASE + [
        "mod: minimize=1 edge=left x=16 y=520 src=0a894934",
        "mod: snap=left edge=left x=16 y=520 src=0a894934",
        "mod: restore=1 edge=left x=44 src=0a894934"], 0),
    ("mod minimize not edge fail", BASE + [
        "mod: minimize=1 edge=left x=90 y=520 src=0a894934"], 1),
    ("app-oncreate threw ok", BASE + [
        "boot: stage=app-oncreate result=threw "
        "src=overlay-0a894934"], 0),
    ("app-oncreate forged result fail", BASE + [
        "boot: stage=app-oncreate result=ok "
        "src=overlay-0a894934"], 1),
    ("app-oncreate no result fail", BASE + [
        "boot: stage=app-oncreate ms=3 src=overlay-0a894934"], 1),
    ("template fail notice once ok",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=aot notice=1"), 0),
    ("template fail duplicate notice fail",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=aot notice=1") + [
         "template-update: from=legacy to=1.0.1-52259de0 "
         "result=fail reason=aot notice=1 src=0a894934"], 1),
    ("template fail no reason fail",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=none notice=1"), 1),
    ("template old result word fail",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=updated"), 1),
    ("template bogus reason fail",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=bogus notice=1"), 1),
    ("template runtime-missing reason ok",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=runtime-missing notice=1"), 0),
    ("mod form expand bad damping fail",
     mutate(BASE, "damping=0.76", "damping=0.20"), 1),
    ("mod form bead no passthrough fail",
     mutate(BASE, "passthrough=1", "passthrough=0"), 1),
    ("mod form missing collapse unexercised",
     [ln for ln in BASE if "form=collapse" not in ln], 3),
    ("perf cpuDevice wrong fail", BASE + [
        "perf: cpu=240 cpuDevice=240 cores=6 windowMs=1000 "
        "javaMain=110 render=80 host=10 aux=5 other=35 "
        "threads=42 top=main topCpu=110 fps=100 src=0a894934"], 1),
    ("perf window fake fail", BASE + [
        "perf: cpu=240 cpuDevice=40 cores=6 windowMs=50 "
        "javaMain=110 render=80 host=10 aux=5 other=35 "
        "threads=42 top=main topCpu=110 fps=100 src=0a894934"], 1),
    ("w71 uuid healed ok",
     ["template-uuid: result=healed kind=uuid src=0a894934"]
     + mutate(BASE, "result=ok reason=none",
              "result=ok reason=uuid-healed"), 0),
    ("w71 uuid healed case ok",
     ["template-uuid: result=healed kind=case src=0a894934"]
     + mutate(BASE, "result=ok reason=none",
              "result=ok reason=uuid-healed"), 0),
    ("w71 uuid healed forged fail",
     mutate(BASE, "result=ok reason=none",
            "result=ok reason=uuid-healed"), 1),
    ("w71 uuid healed after upd fail",
     mutate(BASE, "result=ok reason=none",
            "result=ok reason=uuid-healed")
     + ["template-uuid: result=healed kind=uuid src=0a894934"], 1),
    ("w71 uuid healed bad kind fail",
     ["template-uuid: result=healed kind=magic src=0a894934"]
     + mutate(BASE, "result=ok reason=none",
              "result=ok reason=uuid-healed"), 1),
    ("w71 uuid foreign fail reason ok",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=uuid-foreign notice=1"), 0),
    ("w71 uuid claimed fail reason ok",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=uuid-claimed notice=1"), 0),
    ("w71 uuid missing fail reason ok",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=uuid-missing notice=1"), 0),
    ("w71 old uuid-mismatch reason fail",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=uuid-mismatch notice=1"), 1),
    ("w71 fail uuid-healed contradiction fail",
     mutate(BASE, "result=ok reason=none notice=0",
            "result=fail reason=uuid-healed notice=1"), 1),
    ("old w71 uuid validation failure shape exit1",
     mutate(mutate(BASE, "0a894934", "w71"),
            "result=ok reason=none notice=0",
            "result=fail reason=validation notice=1"), 1),
    ("mod pip probe ok", BASE + [
        "mod: pip=probe supported=1 "
        "reason=host-owns-session-pip src=0a894934"], 0),
    ("mod pip claimed window fail", BASE + [
        "mod: pip=started supported=1 "
        "reason=host-owns-session-pip src=0a894934"], 1),
    ("mod pip bad supported fail", BASE + [
        "mod: pip=probe supported=2 "
        "reason=host-owns-session-pip src=0a894934"], 1),
    ("surface mismatch small drawable fail",
     mutate(BASE, "w=1179 h=2556", "w=531 h=1278"), 1),
    ("surface result mismatch fail",
     mutate(BASE, "result=ok src=0a894934",
            "result=mismatch src=0a894934"), 1),
    ("surface missing fail",
     [ln for ln in BASE if "surface:" not in ln], 1),
    ("surface fullscreen origin nonzero fail",
     mutate(BASE, "origin=0,0", "origin=0,120"), 1),
    ("surface resize ok", BASE + [
        "surface: reason=resize w=1179 h=2556 scale=3.00 "
        "origin=0,0 window=393x852 render=531x1278 "
        "fullscreen=1 result=ok src=0a894934"], 0),
    ("app pip residual fail", BASE + [
        "pip: trigger=button bridge=1 result=called "
        "wasInPiP=0 toggles=1 src=0a894934",
        "pip: state=entered inPiP=1 src=0a894934",
        "pip: state=restored inPiP=0 src=0a894934",
        "surface: reason=pip-restore w=1179 h=2556 "
        "scale=3.00 origin=0,0 window=393x852 "
        "render=1179x2556 fullscreen=1 result=ok src=0a894934"], 1),
    ("app pip state residual fail",
     [ln for ln in BASE if "surface:" not in ln] + [
        SURF,
        "pip: state=restored inPiP=0 src=0a894934"], 1),
    ("app pip trigger residual fail", BASE + [
        "pip: trigger=button bridge=0 result=fail "
        "reason=no-bridge toggles=1 src=0a894934"], 1),
    ("app pip any shape fail", BASE + [
        "pip: trigger=button bridge=1 result=started "
        "src=0a894934"], 1),
    ("perf fake zero with fps fail", BASE + [
        "帧率显示开关开",
        "fps: 滚动 2 秒峰值 60 fpsSrc=swaps",
        "perf-overlay: cpu=0 cpuDevice=0 cores=6 "
        "windowMs=1000 memMB=1821 gpuEst=0 samples=5 "
        "src=0a894934"], 1),
    ("perf real values ok", BASE + [
        "帧率显示开关开",
        "fps: 滚动 2 秒峰值 60 fpsSrc=swaps",
        "perf-overlay: cpu=85 cpuDevice=14 cores=6 "
        "windowMs=1000 memMB=1821 gpuEst=40 samples=5 "
        "src=0a894934"], 0),
    ("w-version src residual fail", BASE + [
        "boot: stage=late ms=9 src=w72"], 1),
    ("w-version tag residual fail", BASE + [
        "gpu-skia-w34: session=1 present=2"], 1),
    ("surface pip-restore reason fail", BASE + [
        "surface: reason=pip-restore w=1179 h=2556 "
        "scale=3.00 origin=0,0 window=393x852 "
        "render=1179x2556 fullscreen=1 result=ok "
        "src=0a894934"], 1),
    ("guest w content not judged ok", BASE + [
        "I/App: chapter w72 loaded width=393"], 0),
    ("fps diag window ok", BASE + [
        "gpu-skia: mode=skia scope=cum sub=240 drop=12 "
        "layerDirect=4000 picFast=3800 clipSkip=900 "
        "flushWinMs=3.10 replayWinMs=0.50 dropWin=12 "
        "subWin=240"], 0),
    ("fps diag clipSkip>picFast fail", BASE + [
        "gpu-skia: mode=skia scope=cum sub=240 drop=12 "
        "layerDirect=4000 picFast=100 clipSkip=900 "
        "flushWinMs=3.10 replayWinMs=0.50 dropWin=12 "
        "subWin=240"], 1),
    ("fps diag dropWin>subWin fail", BASE + [
        "gpu-skia: mode=skia scope=cum sub=240 drop=300 "
        "layerDirect=4000 picFast=3800 clipSkip=900 "
        "flushWinMs=3.10 replayWinMs=0.50 dropWin=300 "
        "subWin=240"], 1),
    ("fps diag negative flushWin fail", BASE + [
        "gpu-skia: mode=skia scope=cum sub=240 drop=12 "
        "layerDirect=4000 picFast=3800 clipSkip=900 "
        "flushWinMs=-1.00 replayWinMs=0.50 dropWin=12 "
        "subWin=240"], 1),
    ("geek upd clean stamp fail",
     mutate(BASE, "to=1.0.1-52259de0 result=",
            "to=1.0.1-52259de0-clean result="), 1),
    # update-check: honest shapes pass, fake success fails.
    ("update up-to-date ok", BASE + [
        "apkcontainer update-check: configured=1 fetch=ok "
        "local=0a894934 remote=0a894934 ver=1.0.1 "
        "runtime=match geek=match result=up-to-date "
        "reason=none src=0a894934"], 0),
    ("update new body ok", BASE + [
        "apkcontainer update-check: configured=1 fetch=ok "
        "local=0a894934 remote=deadbeef ver=1.0.1 "
        "runtime=diff geek=diff result=new "
        "reason=diff-body-runtime-geek src=0a894934"], 0),
    ("update no-source honest error", [
        "apkcontainer update-check: configured=0 fetch=skip "
        "local=0a894934 remote=none ver=none "
        "runtime=unknown geek=unknown result=error "
        "reason=no-source src=0a894934"], 0),
    ("update network honest error", [
        "apkcontainer update-check: configured=1 fetch=fail "
        "local=0a894934 remote=none ver=none "
        "runtime=unknown geek=unknown result=error "
        "reason=network src=0a894934"], 0),
    ("update no-source fake up-to-date fail", [
        "apkcontainer update-check: configured=0 fetch=skip "
        "local=0a894934 remote=0a894934 ver=1.0.1 "
        "runtime=match geek=match result=up-to-date "
        "reason=none src=0a894934"], 1),
    ("update fetch fail fake new fail", BASE + [
        "apkcontainer update-check: configured=1 fetch=fail "
        "local=0a894934 remote=deadbeef ver=1.0.1 "
        "runtime=diff geek=diff result=new "
        "reason=diff-body-runtime-geek src=0a894934"], 1),
    ("update diff but up-to-date fail", BASE + [
        "apkcontainer update-check: configured=1 fetch=ok "
        "local=0a894934 remote=deadbeef ver=1.0.1 "
        "runtime=match geek=match result=up-to-date "
        "reason=none src=0a894934"], 1),
    ("update new but no diff fail", BASE + [
        "apkcontainer update-check: configured=1 fetch=ok "
        "local=0a894934 remote=0a894934 ver=1.0.1 "
        "runtime=match geek=match result=new "
        "reason=diff-body src=0a894934"], 1),
    ("update error no reason fail", [
        "apkcontainer update-check: configured=1 fetch=fail "
        "local=0a894934 remote=none ver=none "
        "runtime=unknown geek=unknown result=error "
        "reason=none src=0a894934"], 1),
    ("update old src fail", [
        "apkcontainer update-check: configured=1 fetch=ok "
        "local=00000000 remote=00000000 ver=1.0.1 "
        "runtime=match geek=match result=up-to-date "
        "reason=none src=00000000"], 1),
    # guide: two states, fake ready fails.
    ("guide choose enter ok", [
        "apkcontainer guide: edition=none runpack=0 "
        "geekpack=0 step=choose result=enter reason=none "
        "src=0a894934"], 0),
    ("guide geekpack step ok", [
        "apkcontainer guide: edition=geek runpack=1 "
        "geekpack=0 step=geekpack result=download "
        "reason=none src=0a894934"], 0),
    ("guide ready ok", [
        "apkcontainer guide: edition=clean runpack=1 "
        "geekpack=0 step=ready result=ready reason=none "
        "src=0a894934"], 0),
    ("guide fake ready fail", [
        "apkcontainer guide: edition=geek runpack=1 "
        "geekpack=0 step=geekpack result=ready "
        "reason=none src=0a894934"], 1),
    ("guide step mismatch fail", [
        "apkcontainer guide: edition=none runpack=0 "
        "geekpack=0 step=ready result=enter reason=none "
        "src=0a894934"], 1),
    ("guide fail no reason fail", [
        "apkcontainer guide: edition=clean runpack=0 "
        "geekpack=0 step=runpack result=fail reason=none "
        "src=0a894934"], 1),
    # libload: mpv truncation / degraded fail / ok.
    ("libload mpv truncated fail", BASE + [
        "ld: libmpv.so: 0 pages hold code and writable "
        "data both",
        "shim: degraded bound ZSTD_trace_decompress_end "
        "src=0a894934"], 1),
    ("libload mpv degraded fail reported", BASE + [
        "ld: libmpv.so: 0 pages hold code",
        "libload: name=libmpv.so result=fail "
        "stage=relocate reason=signal-11 src=0a894934"], 1),
    ("libload mpv ok", BASE + [
        "ld: libmpv.so: 0 pages hold code",
        "libload: name=libmpv.so result=ok "
        "stage=relocate reason=none src=0a894934",
        "libload: name=libmpv.so result=ok stage=init "
        "reason=none src=0a894934",
        "boot: stage=media-kit:init-ok:libmpv.so "
        "lib=libmpv.so src=0a894934"], 0),
    ("libload fail no reason fail", BASE + [
        "libload: name=libmpv.so result=fail "
        "stage=init reason=none src=0a894934"], 1),
    # icon: repair ok / repair fail / no icon extracted.
    ("icon repair ok", BASE + [
        "apkcontainer icon-repair: pkg=app.mihon "
        "result=ok registry=1 guest=1 src=0a894934"], 0),
    ("icon repair fail", BASE + [
        "apkcontainer icon-repair: pkg=app.mihon "
        "result=fail src=0a894934"], 1),
    ("icon none fail", BASE + [
        "apkcontainer icon: entry=none bytes=0 "
        "src=0a894934"], 1),
    ("icon extracted ok", BASE + [
        "apkcontainer icon: "
        "entry=res/mipmap-anydpi-v26/ic_launcher.xml "
        "bytes=12345 src=0a894934"], 0),
    # frozen-varied: activity window proof required.
    ("frozen escalate no window fail", BASE + [
        "gpu-skia-0a894934: escalate cpu-inline session=1 "
        "seq=587 reason=frozen-varied diagDistinct=70 "
        "hashChanges=0 childUpdated=0 nodeEnds=112"], 1),
    ("frozen escalate short window fail", BASE + [
        "gpu-skia-0a894934: escalate cpu-inline session=1 "
        "seq=587 reason=frozen-varied nodeEnds=112 "
        "actPresent=540 actNodeEnds=44"], 1),
    ("frozen escalate window ok", BASE + [
        "gpu-skia-0a894934: escalate cpu-inline session=1 "
        "seq=800 reason=frozen-varied nodeEnds=200 "
        "actPresent=540 actNodeEnds=44"], 0),
    # pack-only update: body current, packs diff.
    ("update pack-only new ok", BASE + [
        "apkcontainer update-check: configured=1 fetch=ok "
        "local=0a894934 remote=0a894934 ver=1.0.1 "
        "runtime=diff geek=diff result=new "
        "reason=diff-runtime-geek src=0a894934"], 0),
    ("update pack diff fake up-to-date fail", BASE + [
        "apkcontainer update-check: configured=1 fetch=ok "
        "local=0a894934 remote=0a894934 ver=1.0.1 "
        "runtime=diff geek=match result=up-to-date "
        "reason=none src=0a894934"], 1),
    # install cache/parallel/progress + loopback no-wait.
    ("install no cache line fail",
     mutate(BASE, " 缓存命中=0 缓存未命中=1", ""), 1),
    ("install no install line fail",
     [ln for ln in BASE if not ln.startswith("install:")], 1),
    ("install progress not 100 fail",
     mutate(BASE, "progress=100", "progress=60"), 1),
    ("install cache mismatch fail",
     mutate(BASE, "cacheHit=0", "cacheHit=1"), 1),
    ("install parallel out of range fail",
     mutate(BASE, "parallel=1", "parallel=9"), 1),
    ("loopback none but waits fail",
     mutate(BASE, "jitWait=否 loopback=无 jit=跳过",
            "jitWait=是 loopback=无 jit=挂"), 1),
    ("loopback field missing fail",
     mutate(BASE, " loopback=无 jit=跳过", ""), 1),
    ("loopback wait cap 25 fail", BASE + [
        "jit: 等待直挂 reqID=ABC12345 最多25秒"
        "（prewarm 推迟到挂好之后）"], 1),
    ("loopback bridge 15s fail", BASE + [
        "jit: 等待结束=直挂失败（宿主桥 15 秒未回调"
        "（隧道可能卡住））"], 1),
    ("loopback present waits ok",
     mutate(BASE, "jitWait=否 loopback=无 jit=跳过",
            "jitWait=是 loopback=有 jit=挂") + [
        "jit: 等待直挂 reqID=ABC12345 最多12秒"
        "（prewarm 推迟到挂好之后）"], 0),
    ("first frame ok", BASE + [
        "first-frame: result=ok waitedMs=900 beat=120 "
        "stage=looper src=overlay-0a894934"], 0),
    ("first frame none kazumi shape fail", BASE + [
        "first-frame: result=none waitedMs=6000 beat=0 "
        "scheduled=0 stage=activity-onCreate "
        "src=overlay-0a894934"], 1),
    ("first frame none then ok", BASE + [
        "first-frame: result=none waitedMs=6000 beat=0 "
        "scheduled=0 stage=activity-onCreate "
        "src=overlay-0a894934",
        "first-frame: result=ok waitedMs=9000 beat=300 "
        "stage=looper src=overlay-0a894934"], 0),
    # media-kit: unresolved shim symbols / stage lines /
    # crash guard degradation (Kazumi 2026-12-22).
    ("media unresolved clone fail", BASE + [
        "ld: libmpv.so: unresolved import clone",
        "boot: stage=media-kit:init-ok:libmpv.so "
        "lib=libmpv.so src=0a894934"], 1),
    ("media unresolved vk fail", BASE + [
        "ld: libmpv.so: unresolved import vkGetInstanceProcAddr",
        "boot: stage=media-kit:init-ok:libmpv.so "
        "lib=libmpv.so src=0a894934"], 1),
    ("media mpv no stage fail", BASE + [
        "libload: name=libmpv.so result=ok stage=init "
        "reason=none src=0a894934"], 1),
    ("media shim called ok", BASE + [
        "boot: stage=media-kit:load-ok:libmpv.so "
        "lib=libmpv.so src=0a894934",
        "boot: stage=media-kit:init-ok:libmediakitandroidhelper.so "
        "lib=libmediakitandroidhelper.so src=0a894934",
        "media-shim: name=ppoll count=1 timeoutMs=100 "
        "sigmask=0 src=0a894934",
        "media-shim: name=vkGetInstanceProcAddr count=1 "
        "result=degraded src=0a894934",
        "media-shim: name=clone count=1 flags=0x10f00 "
        "result=thread tid=100001 src=0a894934"], 0),
    ("media shim bad count fail", BASE + [
        "boot: stage=media-kit:init-ok:libmpv.so "
        "lib=libmpv.so src=0a894934",
        "media-shim: name=ppoll count=0 src=0a894934"], 1),
    ("media shim unknown name fail", BASE + [
        "media-shim: name=vkCreateInstance count=1 "
        "src=0a894934"], 1),
    ("crash guard missing fail",
     [ln for ln in BASE if "crash-guard:" not in ln], 1),
    ("crash parked degraded fail", BASE + [
        "crash: signal=11 stage=media-kit:init-ok:"
        "libmediakitandroidhelper.so thread=main main=0 "
        "pc=0x1234 lib=libmpv.so sym=mpv_create+0x10 "
        "lr=0x5678 lrlib=libapp.so lrsym=-+0x0 fault=0x0 "
        "guest=1 action=park-thread-degraded count=1 "
        "src=0a894934"], 1),
    ("crash bad action fail", BASE + [
        "crash: signal=11 stage=app-start thread=main main=0 "
        "pc=0x1 lib=- sym=-+0x0 lr=0x2 lrlib=- lrsym=-+0x0 "
        "fault=0x0 guest=0 action=ignore count=1 "
        "src=0a894934"], 1),
    ("codewrite emulated dart bss ok", BASE + [
        "codewrite: emulated sig=10 pc=0x12c740dc8 "
        "fault=0x130d48060 count=1 src=0a894934",
        "first-frame: result=ok waitedMs=900 beat=120 "
        "stage=looper src=overlay-0a894934"], 0),
    ("codewrite bad sig fail", BASE + [
        "codewrite: emulated sig=7 pc=0x1 fault=0x2 count=1 "
        "src=0a894934"], 1),
    ("codewrite bad count fail", BASE + [
        "codewrite: emulated sig=10 pc=0x1 fault=0x2 count=0 "
        "src=0a894934"], 1),
    ("crash sigbus parked kazumi fail", BASE + [
        "crash: signal=10 stage=media-kit:init-ok:"
        "libmediakitandroidhelper.so thread=main main=0 "
        "pc=0x12c740dc8 lib=libflutter.so "
        "sym=_binary_icudtl_dat_size+0x301dd8 lr=0x12cd89658 "
        "lrlib=libflutter.so "
        "lrsym=InternalFlutterGpu_Texture_InitializeFromImage"
        "+0x184b68 fault=0x130d48060 guest=1 "
        "action=park-thread-degraded count=1 src=0a894934",
        "first-frame: result=none waitedMs=5017 beat=0 "
        "scheduled=1 stage=activity-onCreate "
        "src=overlay-0a894934"], 1),
    ("icu alias ok", BASE + [
        "icu: alias u_isalpha -> u_isalpha_76 src=0a894934"], 0),
    ("icu alias foreign suffix ok", BASE + [
        "icu: alias u_isalpha_72 -> u_isalpha_76 src=0a894934"], 0),
    ("icu alias mismatch fail", BASE + [
        "icu: alias u_isalpha -> u_isdigit_76 src=0a894934"], 1),
    ("icu shim ok", BASE + [
        "icu: shim u_isalpha (no ICU library loaded) "
        "src=0a894934"], 0),
    ("icu unresolved virtgo fail", BASE + [
        "ld: CALLED an unresolved import: u_isalpha "
        "(from libcoreclr.so f+0x10)"], 1),
    ("icu unresolved import fail", BASE + [
        "ld: libvirtgo.so: unresolved import u_isalpha"], 1),
    ("tls sunx509 alias ok", BASE + [
        "I/Husk: tls: SunX509 alias installed "
        "(TrustManagerFactory/KeyManagerFactory -> Conscrypt "
        "PKIX) src=overlay-0a894934"], 0),
    ("tls sunx509 exception virtgo fail", BASE + [
        "java.security.NoSuchAlgorithmException: SunX509 "
        "TrustManagerFactory not available"], 1),
    ("tls sunx509 not installed fail", BASE + [
        "SunX509 alias not installed: boom"], 1),
    ("scroll fps music shape fail", BASE + [
        "fps: 滚动 2 秒峰值 9 fps",
        "perf-overlay: cpu=99 cpuDevice=17 javaMain=91 render=0 fps=8 memMB=908 gpuEst=10 samples=5 src=0a894934"], 1),
    ("scroll fps 102 ok", BASE + [
        "fps: 滚动 2 秒峰值 102 fps",
        "perf-overlay: cpu=99 cpuDevice=17 javaMain=91 render=0 fps=102 memMB=908 gpuEst=40 samples=5 src=0a894934"], 0),
    ("scroll fps mid unjudged", BASE + [
        "fps: 滚动 2 秒峰值 60 fps",
        "perf-overlay: cpu=50 cpuDevice=9 javaMain=40 render=0 fps=60 memMB=908 gpuEst=20 samples=5 src=0a894934"], 0),
    ("store detail static ok", BASE + [
        "store-detail: repo=KorenskoyR/YandexMusicLite "
        "result=ok source=static src=0a894934"], 0),
    ("store detail hiwiki ok", BASE + [
        "store-detail: repo=zzzhr1990/stellarandroid "
        "result=ok source=hiwiki src=0a894934"], 0),
    ("store detail rate limited fail", BASE + [
        "store-detail: repo=KorenskoyR/YandexMusicLite "
        "result=rate-limited source=none src=0a894934"], 1),
    ("store detail generic fail", BASE + [
        "store-detail: repo=KorenskoyR/YandexMusicLite "
        "result=failed source=none src=0a894934"], 1),
    ("store detail bad source fail", BASE + [
        "store-detail: repo=KorenskoyR/YandexMusicLite "
        "result=ok source=guess src=0a894934"], 1),
    ("scroll travAvg music fail", BASE + [
        "fps: 滚动 2 秒峰值 7 fps",
        "I/Husk: choreo-0a894934: frames=240 travMs=7.604/15 "
        "travAvgMs=121.7 travMaxMs=156.8"], 1),
    ("gpu share music shape fail", BASE + [
        "gpu-skia-0a894934: session=1 present=30 seq=31 "
        "directFrames=8 gpuSharePct=26.7 cpuFrames=22 "
        "flush=22"], 1),
    ("gpu share direct ok", BASE + [
        "gpu-skia-0a894934: session=1 present=60 seq=61 "
        "directFrames=58 gpuSharePct=96.7 cpuFrames=2 "
        "flush=0"], 0),
    ("gpu share small sample unjudged", BASE + [
        "gpu-skia-0a894934: session=1 present=10 seq=11 "
        "directFrames=2 flush=8"], 0),
    ("store hiwiki missing fail", BASE + [
        "store-detail: repo=KorenskoyR/YandexMusicLite "
        "result=hiwiki-missing source=hiwiki src=0a894934"], 1),
    ("capture honest ok", BASE + [
        "capture: enabled=1 scope=http-stack "
        "https=metadata src=0a894934"], 0),
    ("capture no scope fail", BASE + [
        "capture: enabled=1 src=0a894934"], 1),
    ("capture plaintext claim fail", BASE + [
        "capture: enabled=1 scope=http-stack "
        "https=plaintext src=0a894934"], 1),
    ("circular reveal proof ok", BASE + [
        "I/Husk: anim: circular-reveal created "
        "src=overlay-0a894934"], 0),
    ("circular reveal proof then npe fail", BASE + [
        "I/Husk: anim: circular-reveal created "
        "src=overlay-0a894934",
        "java.lang.NullPointerException: Attempt to invoke "
        "virtual method 'android/animation/Animator."
        "setDuration(J)Landroid/animation/Animator;' on a "
        "null object reference",
        "ended: reason=guest-exit swaps=3670 src=0a894934"], 1),
    ("circular reveal npe no proof fail", BASE + [
        "E/Looper: uncaught exception on main",
        "java.lang.NullPointerException: Attempt to invoke "
        "virtual method 'android/animation/Animator."
        "setDuration(J)Landroid/animation/Animator;' on a "
        "null object reference",
        "\tat com.hippo.ehviewer.ui.scene.gallery.detail."
        "GalleryDetailScene.createCircularReveal"
        "(GalleryDetailScene.java:894)",
        "ended: reason=guest-exit swaps=3670 src=0a894934"], 1),
    ("circular reveal proof wrong src fail", BASE + [
        "I/Husk: anim: circular-reveal created "
        "src=overlay-729eed19"], 1),
    ("circular reveal standalone proof ok", [
        "I/Husk: anim: circular-reveal created "
        "src=overlay-0a894934"], 0),
    ("circular reveal standalone proof deleted fail", [
        "template: 1.0.1-52259de0 启动"], 1),
    ("old ehviewer animator shape fail", [
        "full: tracking=2 src=729eed19",
        "E/Looper: uncaught exception on main",
        "java.lang.NullPointerException: Attempt to invoke "
        "virtual method 'android/animation/Animator."
        "setDuration(J)Landroid/animation/Animator;' on a "
        "null object reference",
        "\tat com.hippo.ehviewer.ui.scene.gallery.detail."
        "GalleryDetailScene.createCircularReveal"
        "(GalleryDetailScene.java:894)",
        "ended: reason=guest-exit swaps=3670 src=729eed19"], 1),
    ("large bmp old copy churn fail", BASE + [
        "gpu-skia: mode=skia bmpBypassLarge=91 "
        "bmpLargeHit=0 bmpCopyLargeKB=1210584"], 1),
    ("large bmp cache hits ok", BASE + [
        "gpu-skia: mode=skia bmpBypassLarge=12 "
        "bmpLargeHit=240 bmpCopyLargeKB=160000"], 0),
    ("fullscreen immersive zero insets ok", BASE + [
        "I/Husk: fullscreen: immersive=on "
        "insets=0,0,0,0 src=overlay-0a894934"], 0),
    ("fullscreen immersive inset left fail", BASE + [
        "I/Husk: fullscreen: immersive=on "
        "insets=0,180,0,100 src=overlay-0a894934"], 1),
    ("fullscreen immersive wrong src fail", BASE + [
        "I/Husk: fullscreen: immersive=on "
        "insets=0,0,0,0 src=overlay-729eed19"], 1),
    ("launch direct focus ok", BASE + [
        "launch: direct-focus=ok wasRunning=1 chain=multitask "
        "src=0a894934"], 0),
    ("launch stuck progress fail", BASE + [
        "launch: progress-reset=stuck src=0a894934"], 1),
    ("fresh install verified ok", BASE + [
        "launch: host-rescan=posted reason=fresh-install "
        "src=0a894934",
        "launch: direct-focus=ok wasRunning=0 "
        "chain=multitask src=0a894934",
        "launch: session-verified=1 attempt=1 fresh=1 "
        "src=0a894934"], 0),
    ("fresh install no-entry fail", BASE + [
        "launch: session-verified=0 attempt=1 fresh=1 "
        "retry=rescan src=0a894934",
        "launch: session-verified=0 attempt=2 fresh=1 "
        "src=0a894934"], 1),
    ("fresh install retry then verified ok", BASE + [
        "launch: session-verified=0 attempt=1 fresh=1 "
        "retry=rescan src=0a894934",
        "launch: session-verified=1 attempt=2 fresh=1 "
        "src=0a894934"], 0),
    ("fresh install classic fallback ok", BASE + [
        "launch: session-verified=0 attempt=2 fresh=1 "
        "src=0a894934",
        "launch: session-verified=1 attempt=classic "
        "src=0a894934"], 0),
    ("reenter first frame ok", BASE + [
        "reenter: first-frame result=ok advanced=42 "
        "src=0a894934"], 0),
    ("reenter black 0fps fail", BASE + [
        "reenter: first-frame result=black-0fps "
        "src=0a894934"], 1),
    ("tts speak done ok", BASE + [
        "tts: speak count=3 done=2 result=ok src=0a894934",
        "tts: done count=3 speak=3 src=0a894934"], 0),
    ("tts silent stub fail", BASE + [
        "tts: speak count=3 done=0 result=ok src=0a894934"], 1),
    ("music audible ok", BASE + [
        "audio: output running, 44100 Hz, 2 channel(s)",
        "audio: 44100 Hz x 2, peak 12000, 87% of samples audible"], 0),
    ("music silent fail", BASE + [
        "audio: output running, 44100 Hz, 2 channel(s)",
        "audio: 44100 Hz x 2, peak 0, 0% of samples audible"], 1),
    ("orientation landscape ok", BASE + [
        "orientation: requested=0 src=0a894934",
        "orientation: applied=landscape result=ok src=0a894934"], 0),
    ("orientation applied error fail", BASE + [
        "orientation: requested=0 src=0a894934",
        "orientation: applied=landscape result=error src=0a894934"], 1),
    ("old kazumi shape fail", [
        "template: 1.0.1-52259de0 已启动",
        "ld: libmpv.so: unresolved import clone",
        "ld: libmpv.so: unresolved import ppoll",
        "libload: name=libmediakitandroidhelper.so "
        "result=ok stage=init reason=none src=0a894934"], 1),
    ("old piliplus shape fail", [
        "plugin: launch 多任务=开 JIT=开 链=多任务 "
        "jitWait=是 reqID=5C1C7BF9",
        "jit: 等待直挂 reqID=5C1C7BF9 最多25秒"
        "（prewarm 推迟到挂好之后）",
        "AOT·libapp.so 转换=过 签名=过 大小=23424KiB "
        "src=0a894934",
        "AOT证明 尝试=30 转换签名=30 跳过=0 超96MB=0 "
        "逐库行=16/16 src=0a894934",
        "jit: 等待结束=直挂失败（宿主桥 15 秒未回调"
        "（隧道可能卡住），请确认回环已连接后重试）"], 1),
]


def main():
    failed = 0
    for name, lines, want in CASES:
        got = run(lines)
        ok = got == want
        print(f"{'PASS' if ok else 'FAIL'} {name}: exit={got} want={want}")
        if not ok:
            failed += 1
    print(f"{len(CASES) - failed}/{len(CASES)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
