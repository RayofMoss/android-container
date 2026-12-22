#!/usr/bin/env python3
"""Judge a container_boot.log for the shim+AOT 1.0.1 build
(build id 0a894934).

Only the LAST current-build session is judged. Requires: template stamp,
numeric perm: line (mask 0..2047, calendarBit consistent,
src=0a894934), numeric full: line (all delivery counters, src=0a894934),
guest full-guest: line (src=overlay-0a894934), privilege lines
(switches shizuku/root with source, privilege: counters,
privilege-guest: sm=1 and shizuku ping matching the switch;
off switches require zero counters). Switch gates:
contacts bit 512 clear => ctRows/ctWrite zero; calendar bit
1024 clear => calRows/calWrites zero; bluetooth bit 256 clear
=> bt counters zero. Shim/AOT/engine proof lines are parsed
numerically and cross-checked (install 尝试=转换签名+跳过,
逐库行=min(尝试,16)=shown install lines, launch 加载/AOT镜像
vs shown launch lines with the same 16-line truncation,
>96MiB libraries must carry 守卫=超96MB仍转换, java grade
only 基线/部分, degraded named lines = min(hitDegraded,16)).
Exit 0 OK (exercised), 1 problem, 2 cannot judge (older logs
never pass), 3 wired but unexercised.
"""
import re
import sys

PERM_FIELDS = ["mask", "cam", "mic", "loc", "notif", "photos",
               "contacts", "calendar", "bluetooth", "req", "grant",
               "deny", "locFix", "notifPosted", "micSamples",
               "photo", "pick", "btState", "btFound", "btConn",
               "btGatt", "ctQuery", "ctRows", "ctWrite",
               "calendarBit"]
FULL_FIELDS = ["calRows", "calWrites", "speech", "speechErr",
               "bioOk", "bioFail", "mediaRows", "mediaExp",
               "camFrames", "camPhoto", "rec", "video", "share",
               "docPick", "docCreate", "clipSet", "clipGet",
               "clipChanged", "notifAct", "notifActPosted",
               "btSrv", "advDropped", "input", "status",
               "localNet", "tracking"]


def kv(line):
    return dict(re.findall(r"(\w+)=(-?[\w./-]+)", line))


def num(d, k):
    try:
        return float(d[k])
    except (KeyError, TypeError, ValueError):
        return None


def freeze_verdict(lines):
    """w71: tail frame-rate freeze judge. Input samples carry
    (enq, poll, frames); poll is the main-looper next() count
    (~250/s idle cap, faster when busy). A window spanning
    >=750 polls with <6 frames advanced and >=2 new inputs is
    a freeze (w54 device log: poll 915->2241, frames 63->65,
    enq 31->34). Static page (no input) never matches; a slow
    but living app advances >=6 frames in that window."""
    samples = []
    for ln in lines:
        if ("input:" in ln or "input-w32:" in ln) \
                and "enq=" in ln:
            d = kv(ln)
            e, po, fr = num(d, "enq"), num(d, "poll"), num(d, "frames")
            if None not in (e, po, fr):
                samples.append((e, po, fr))
    for i in range(len(samples)):
        for j in range(i + 1, len(samples)):
            de = samples[j][0] - samples[i][0]
            dp = samples[j][1] - samples[i][1]
            df = samples[j][2] - samples[i][2]
            if dp >= 750 and df < 6 and de >= 2:
                return (f"卡死=1 尾段帧停滞 poll+{int(dp)} "
                        f"frames+{int(df)} inputs+{int(de)}")
            if dp > 4000:
                break
    fps0 = [int(m) for ln in lines
            for m in re.findall(r"swaps=(\d+)", ln)
            if "滚动 2 秒峰值 0" in ln]
    if any(fps0.count(v) >= 3 for v in set(fps0)):
        return "卡死=1 swaps 长时间冻住"
    return None



def update_check_verdict(lines):
    """Judge the last update-check line (manual 设置检查更新).
    Returns None when absent, else (ok, message). A line that
    claims success without a configured source, a successful
    fetch and matching local/remote ids is a failure, never
    a pass: configured=0/fetch!=ok can only be result=error
    with a reason; up-to-date needs remote==local and no
    pack diff; new needs a real diff matching its reason."""
    rows = [kv(ln) for ln in lines if "update-check:" in ln]
    rows = [d for d in rows if "result" in d]
    if not rows:
        return None
    d = rows[-1]
    if d.get("src") != "0a894934":
        return (False, f"update-check: src={d.get('src')} "
                       "不是当前构建标识")
    configured = d.get("configured")
    fetch = d.get("fetch")
    result = d.get("result")
    reason = d.get("reason", "")
    local = d.get("local", "")
    remote = d.get("remote", "")
    runtime = d.get("runtime")
    geek = d.get("geek")
    if configured not in ("0", "1") \
            or fetch not in ("ok", "fail", "skip") \
            or result not in ("up-to-date", "new", "error") \
            or runtime not in ("match", "diff", "unknown") \
            or geek not in ("match", "diff", "unknown") \
            or not local:
        return (False, f"update-check: 字段不全/非法 {d}")
    if result == "error":
        if not reason or reason == "none":
            return (False, "update-check: result=error 无 reason")
        if configured == "0" and reason != "no-source":
            return (False, "update-check: 未配置源却报 "
                           f"reason={reason}")
        if fetch == "fail" and not (
                reason == "network"
                or reason.startswith("http-")
                or reason == "manifest-fetch"):
            return (False, "update-check: fetch=fail 却报 "
                           f"reason={reason}")
        return (True, f"update-check: result=error "
                      f"reason={reason}（如实失败）")
    # Success claims need a configured source + ok fetch.
    if configured != "1" or fetch != "ok":
        return (False, "update-check: 未配置/未拉取却报 "
                       f"result={result}，假成功")
    if not remote or remote == "none":
        return (False, "update-check: 成功却无远端标识")
    diffs = []
    if remote != local:
        diffs.append("body")
    if runtime == "diff":
        diffs.append("runtime")
    if geek == "diff":
        diffs.append("geek")
    if result == "up-to-date":
        if diffs or reason != "none":
            return (False, "update-check: 有差异 "
                           f"{diffs} 却报 up-to-date")
        return (True, "update-check: 已是最新 "
                      f"local=remote={local}")
    # result == new
    want = "diff-" + "-".join(diffs)
    if not diffs or reason != want:
        return (False, "update-check: result=new 与差异 "
                       f"{diffs}/reason={reason} 对不上")
    return (True, f"update-check: 有新版 {want} "
                  f"local={local} remote={remote}")


def guide_verdict(lines):
    """Judge guide lines (first-open edition/pack guide).
    None when absent, else (ok, message) on the last line.
    result=ready requires the packs its edition needs;
    step must match edition/pack state; a guide that claims
    ready without packs is a failure."""
    rows = [kv(ln) for ln in lines if "guide:" in ln]
    rows = [d for d in rows if "result" in d]
    if not rows:
        return None
    d = rows[-1]
    if d.get("src") != "0a894934":
        return (False, f"guide: src={d.get('src')} 不是当前构建标识")
    edition = d.get("edition")
    runpack = d.get("runpack")
    geekpack = d.get("geekpack")
    step = d.get("step")
    result = d.get("result")
    if edition not in ("none", "geek", "clean") \
            or runpack not in ("0", "1") \
            or geekpack not in ("0", "1") \
            or step not in ("choose", "runpack",
                            "geekpack", "ready") \
            or result not in ("enter", "choose", "download",
                              "import", "pack-ready",
                              "ready", "fail"):
        return (False, f"guide: 字段不全/非法 {d}")
    want_step = ("choose" if edition == "none"
                 else "runpack" if runpack == "0"
                 else "geekpack" if edition == "geek"
                 and geekpack == "0" else "ready")
    if step != want_step:
        return (False, f"guide: step={step} 与状态 "
                       f"edition={edition} runpack={runpack} "
                       f"geekpack={geekpack} 对不上")
    if result == "ready" and want_step != "ready":
        return (False, "guide: 包未齐却报 ready，假就绪")
    if result == "fail" and d.get("reason") in (None, "none"):
        return (False, "guide: result=fail 无 reason")
    return (True, f"guide: step={step} result={result} "
                  f"edition={edition}")


def libload_verdict(lines):
    """libload lines: a library that faulted while loading
    (Kazumi libmpv.so shape) must end in result=fail with
    a reason, never a silent log cut. Returns (ok,msg) or
    None; a fail is reported as a problem (app degraded),
    a truncated load with no result line is worse."""
    rows = [kv(ln) for ln in lines if "libload:" in ln]
    rows = [d for d in rows if "result" in d]
    # Old-shape truncation: libmpv started binding (degraded
    # shim lines) but no libload/AOT result ever landed.
    text = "\n".join(lines)
    mpv_started = "ld: libmpv.so:" in text
    mpv_done = any(d.get("name") == "libmpv.so"
                   for d in rows)
    if mpv_started and not mpv_done:
        return (False, "libmpv.so 加载日志中断，无 libload "
                       "结果行（闪退形态）")
    if not rows:
        return None
    for d in rows:
        if d.get("src") != "0a894934":
            return (False, f"libload: src={d.get('src')} "
                           "不是当前构建标识")
        if d.get("result") not in ("ok", "fail") \
                or d.get("stage") not in ("relocate", "init") \
                or not d.get("name"):
            return (False, f"libload: 字段不全/非法 {d}")
        if d["result"] == "fail":
            if d.get("reason") in (None, "none"):
                return (False, "libload: result=fail 无 reason")
            return (False, f"libload: {d['name']} 加载失败 "
                           f"stage={d['stage']} "
                           f"reason={d['reason']}（已降级不闪退）")
    return (True, f"libload: {len(rows)} 库加载结果齐")



def icon_verdict(lines):
    """Icon extraction/repair lines: a repair that ran must
    end ok with registry=1, an extraction line must carry
    a real entry and bytes. None when absent."""
    rows = [kv(ln) for ln in lines if "icon-repair:" in ln]
    rows = [d for d in rows if "result" in d]
    if rows:
        d = rows[-1]
        if d.get("src") != "0a894934":
            return (False, f"icon-repair: src={d.get('src')} "
                           "不是当前构建标识")
        if d.get("result") != "ok" or d.get("registry") != "1":
            return (False, f"icon-repair: result="
                           f"{d.get('result')} registry="
                           f"{d.get('registry')}，图标未补上")
        return (True, f"icon-repair: pkg={d.get('pkg')} "
                      f"guest={d.get('guest')} 已补图标")
    rows = [kv(ln) for ln in lines
            if "apkcontainer icon:" in ln]
    rows = [d for d in rows if "entry" in d]
    if not rows:
        return None
    d = rows[-1]
    if d.get("entry") in (None, "none") \
            or not d.get("bytes", "0").isdigit() \
            or int(d["bytes"]) <= 0:
        return (False, "icon: 未抽到图标 entry=none")
    return (True, f"icon: entry={d['entry']} "
                  f"bytes={d['bytes']}")


def frozen_escalate_verdict(lines):
    """A frozen-varied CPU-inline escalation must prove a
    sustained activity window (actPresent at least 150
    presents before the escalation seq, nodeEnds delta
    >=60). The Mihon shape (static churn presents counted
    against a stale hash, no act fields) is a failure."""
    rows = [kv(ln) for ln in lines
            if "escalate cpu-inline" in ln]
    if not rows:
        return None
    d = rows[-1]
    if d.get("reason") != "frozen-varied":
        return (True, f"escalate: reason={d.get('reason')}")
    try:
        seq = int(d["seq"])
        act = int(d["actPresent"])
        node_ends = int(d["nodeEnds"])
        act_ends = int(d["actNodeEnds"])
    except (KeyError, ValueError):
        return (False, "escalate frozen-varied 无活动窗口"
                       "证据 actPresent/actNodeEnds"
                       "（静态空转误升级形态）")
    if seq - act < 150 or node_ends - act_ends < 60:
        return (False, f"escalate frozen-varied 活动窗口"
                       f"不足 seq-act={seq-act} "
                       f"nodeEndsDelta={node_ends-act_ends}")
    return (True, f"escalate frozen-varied 活动窗口成立 "
                  f"seq-act={seq-act}")


def install_verdict(lines):
    """Install speed proof: an AOT install summary must carry
    cache hit/miss + parallelism, and an install: line must
    carry the stage timing split and progress=100. The old
    PiliPlus shape (30 libraries reconverted serially, no
    cache fields, no install: line, no progress) fails."""
    sums = [ln for ln in lines if "AOT证明" in ln and "尝试=" in ln
            and "src=0a894934" in ln]
    rows = [kv(ln) for ln in lines if "install:" in ln
            and "totalMs=" in ln and "src=0a894934" in ln]
    if not sums and not rows:
        return None
    if sums:
        d = kv(sums[-1])
        hit = num(d, "缓存命中")
        miss = num(d, "缓存未命中")
        par = num(d, "并行")
        if None in (hit, miss, par):
            return (False, "AOT证明 无缓存命中/缓存未命中/并行"
                           "（旧串行重转形态，无缓存行）")
        if hit < 0 or miss < 0 or par < 1 or par > 4:
            return (False, f"AOT证明 缓存/并行越界 hit={hit} "
                           f"miss={miss} parallel={par}")
    if not rows:
        return (False, "无 install: 耗时分布/进度行"
                       "（旧安装形态，无进度证明）")
    d = rows[-1]
    if d.get("src") != "0a894934":
        return (False, f"install: src={d.get('src')} "
                       "不是当前构建标识")
    fields = ["totalMs", "unpackMs", "aotMs", "convertMs",
              "signMs", "registerMs", "cacheHit", "cacheMiss",
              "parallel", "libs", "progress"]
    bad = [f for f in fields if num(d, f) is None
           or num(d, f) < 0]
    if bad:
        return (False, f"install: 数值字段缺失/非法 {bad}")
    if int(num(d, "progress")) != 100:
        return (False, f"install: progress={d.get('progress')} "
                       "不是 100")
    if not 1 <= int(num(d, "parallel")) <= 4:
        return (False, f"install: parallel={d.get('parallel')} "
                       "越界")
    if sums:
        sd = kv(sums[-1])
        if int(num(d, "cacheHit")) != int(num(sd, "缓存命中")) \
                or int(num(d, "cacheMiss")) != int(num(sd, "缓存未命中")) \
                or int(num(d, "parallel")) != int(num(sd, "并行")):
            return (False, "install: 缓存/并行与 AOT证明 "
                           "汇总对不上")
    return (True, f"install: totalMs={d['totalMs']} "
                  f"aotMs={d['aotMs']} cacheHit={d['cacheHit']} "
                  f"cacheMiss={d['cacheMiss']} "
                  f"parallel={d['parallel']} progress=100")


def loopback_verdict(lines):
    """No-loopback launch must not wait for JIT: the launch
    line states loopback=有/无/未测 and jit=挂/跳过,
    jitWait=是 only with loopback=有, the attach wait cap is
    12s and the bridge timeout 8s. The old PiliPlus shape
    (no loopback field, 等待直挂最多25秒, 桥15秒未回调)
    fails."""
    launches = [ln for ln in lines if "plugin: launch" in ln]
    waits = [int(m) for ln in lines
             for m in re.findall(r"等待直挂.*最多(\d+)秒", ln)]
    old_bridge = any("15 秒未回调" in ln for ln in lines)
    if not launches and not waits and not old_bridge:
        return None
    if waits and max(waits) > 12:
        return (False, f"等待直挂上限 {max(waits)} 秒 > 12"
                       "（旧久等形态）")
    if old_bridge:
        return (False, "宿主桥 15 秒未回调（旧久等形态）")
    if not launches:
        return (True, "loopback: 等待上限合规")
    ln = launches[-1]
    m = re.search(r"loopback=(有|无|未测) jit=(挂|跳过)", ln)
    if not m:
        return (False, "plugin: launch 无 loopback=/jit= "
                       "（旧无回环判定形态）")
    loopback, jit = m.groups()
    jit_wait = "jitWait=是" in ln
    if jit_wait and (loopback != "有" or jit != "挂"):
        return (False, f"jitWait=是 但 loopback={loopback} "
                       f"jit={jit}（无回环却等待）")
    if loopback == "无" and (jit_wait or jit != "跳过"):
        return (False, "loopback=无 却等待/挂 JIT")
    return (True, f"loopback={loopback} jit={jit} "
                  f"jitWait={'是' if jit_wait else '否'}")


def first_frame_verdict(lines):
    """First-frame proof: result=ok with waitedMs, or
    result=none naming the lifecycle stage the main thread
    is stuck in (Kazumi shape: frames=0, input poll=0, main
    blocked before Looper.loop). A none is a failure; an
    ok after a none in the same session is recovery."""
    rows = [kv(ln) for ln in lines if "first-frame:" in ln
            and "result=" in ln]
    if not rows:
        return None
    d = rows[-1]
    if d.get("src") != "overlay-0a894934":
        return (False, f"first-frame: src={d.get('src')} "
                       "不是当前构建标识")
    if d.get("result") == "ok":
        if num(d, "waitedMs") is None:
            return (False, "first-frame: result=ok 无 waitedMs")
        return (True, f"first-frame: ok waitedMs="
                      f"{d['waitedMs']} stage={d.get('stage')}")
    if d.get("result") == "none":
        return (False, f"first-frame: 无首帧 waitedMs="
                       f"{d.get('waitedMs')} beat={d.get('beat')} "
                       f"stage={d.get('stage')}"
                       "（主线程卡住，看 freeze-stack）")
    return (False, f"first-frame: result={d.get('result')} 非法")


MEDIA_SHIMS = ("clone", "ppoll", "vkGetInstanceProcAddr",
               "vkEnumeratePhysicalDevices",
               "vkGetPhysicalDeviceQueueFamilyProperties2",
               "vkGetPhysicalDeviceProperties2",
               "vkCreateAndroidSurfaceKHR",
               "AMediaFormat_toString", "AMediaFormat_getBuffer",
               "AMediaCodec_releaseOutputBufferAtTime",
               "AMediaCodec_createEncoderByType",
               "AMediaCodec_createCodecByName")


def media_verdict(lines):
    """Kazumi shape: libmpv with unresolved clone/ppoll/vk*/
    AMedia* (return-0 stub = VK_SUCCESS / child-clone) and
    the log ending after helper init with no media-kit
    stage lines. New shape: unresolved=0 for those names,
    media-shim counts when called, boot stage=media-kit:*
    step lines through load/init/JNI_OnLoad."""
    text = "\n".join(lines)
    unresolved = [ln for ln in lines
                  if "unresolved import" in ln
                  and any(ln.rstrip().endswith(" " + n)
                          for n in MEDIA_SHIMS)]
    if unresolved:
        return (False, "media: libmpv 未解析符号仍在: "
                + unresolved[0].strip()[-60:]
                + "（旧 Kazumi 形态，shim 未生效）")
    shim_rows = [kv(ln) for ln in lines if "media-shim:" in ln]
    for d in shim_rows:
        if d.get("src") != "0a894934" \
                or d.get("name") not in MEDIA_SHIMS \
                or num(d, "count") is None \
                or int(num(d, "count")) < 1:
            return (False, f"media-shim 行非法: name={d.get('name')} "
                    f"count={d.get('count')} src={d.get('src')}")
    stages = [ln for ln in lines
              if "boot: stage=media-kit:" in ln
              and "src=0a894934" in ln]
    has_mpv = "libmpv.so" in text
    if has_mpv and not stages:
        return (False, "media: 有 libmpv 但无 boot stage=media-kit: "
                "步进日志（旧 Kazumi 断日志形态）")
    if not has_mpv and not shim_rows and not stages:
        return None
    names = sorted({d["name"] for d in shim_rows})
    return (True, f"media: stageLines={len(stages)} "
            f"shimCalled={','.join(names) or '无'} 未解析=0")


def crash_verdict(lines):
    """Crash guard: installed line in every current session;
    a crash: line is a degraded/failed outcome naming the
    stage and guest lib, never a pass."""
    guards = [kv(ln) for ln in lines if "crash-guard:" in ln]
    guards = [d for d in guards if d.get("src") == "0a894934"]
    for d in guards:
        if d.get("installed") != "1" \
                or d.get("signals") != "4":
            return (False, f"crash-guard 行非法: installed="
                    f"{d.get('installed')} signals={d.get('signals')} "
                    f"src={d.get('src')}")
    crashes = [kv(ln) for ln in lines
               if ln.strip().startswith("crash: signal=")]
    for d in crashes:
        if d.get("src") != "0a894934" \
                or d.get("signal") not in ("4", "6", "10", "11") \
                or d.get("action") not in (
                    "park-thread-degraded", "chain") \
                or num(d, "count") is None:
            return (False, f"crash 行非法: signal={d.get('signal')} "
                    f"action={d.get('action')} src={d.get('src')}")
    if crashes:
        d = crashes[-1]
        return (False, f"crash: signal={d['signal']} "
                f"stage={d.get('stage')} lib={d.get('lib')} "
                f"sym={d.get('sym')} action={d['action']} "
                f"count={d['count']}（降级未闪退但故障在，看 stage/lib）")
    if any("template: 1.0.1-52259de0" in ln for ln in lines) \
            and not guards:
        return (False, "crash-guard: 当前会话无 installed 行（旧形态）")
    if not guards:
        return None
    return (True, "crash-guard: installed=1 signals=4 crash=0")


def codewrite_verdict(lines):
    """Stores into a read-only original page (Dart's libapp BSS
    slot) emulated on the writable copy: proof line, never a
    crash. Kazumi 2026-12-22 parked instead because the load
    guard's disarm had uninstalled codewrite."""
    rows = [kv(ln) for ln in lines
            if "codewrite: emulated " in ln]
    for d in rows:
        if d.get("src") != "0a894934" \
                or d.get("sig") not in ("10", "11") \
                or num(d, "count") is None \
                or int(num(d, "count")) < 1:
            return (False, f"codewrite 行非法: sig={d.get('sig')} "
                    f"count={d.get('count')} src={d.get('src')}")
    if not rows:
        return None
    return (True, f"codewrite: emulated={len(rows)} "
            f"maxCount={max(int(num(d, 'count')) for d in rows)}")


def icu_verdict(lines):
    """ICU u_* names: alias to the loaded ICU's version-suffixed
    symbol, or the fallback shim; an unresolved u_* import is
    the VirtGo failure shape and never passes."""
    text = "\n".join(lines)
    m = re.search(r"(?:unresolved import |CALLED an unresolved "
                  r"import: )(u\w*)", text)
    if m:
        return (False, f"icu: 未解析 {m.group(1)}"
                "（无后缀名未别名到真 ICU，VirtGo 形态）")
    aliases = re.findall(r"icu: alias (u\w*) -> (u\w*_\d+) "
                         r"src=0a894934", text)
    for name, found in aliases:
        base = re.sub(r"_\d+$", "", name)
        if not found.startswith(base + "_"):
            return (False, f"icu: alias {name} -> {found} 不匹配")
    shims = re.findall(r"icu: shim (u\w*) \(no ICU library "
                       r"loaded\) src=0a894934", text)
    if not aliases and not shims:
        if "icu: alias " in text or "icu: shim " in text:
            return (False, "icu: alias/shim 行非法（src 或格式）")
        return None
    return (True, f"icu: alias={','.join(a for a, _ in aliases) or '无'} "
            f"shim={','.join(shims) or '无'}")


def tls_verdict(lines):
    """SunX509 alias provider: installed line is proof; the
    NoSuchAlgorithmException shape fails outright."""
    text = "\n".join(lines)
    if "SunX509" in text and "NoSuchAlgorithmException" in text:
        return (False, "tls: SunX509 TrustManagerFactory "
                "NoSuchAlgorithmException（VirtGo 首帧前结束形态）")
    if "SunX509 alias not installed" in text:
        return (False, "tls: SunX509 alias 未装上")
    if "tls: SunX509 alias installed" in text:
        if "src=overlay-0a894934" not in text:
            return (False, "tls: SunX509 alias 行 src 非当前构建")
        return (True, "tls: SunX509 alias installed")
    return None


def scroll_fps_verdict(lines):
    """Scroll peak + Java main saturation: the music-app shape
    (peak 3-9fps, javaMain 91, Choreographer traversal
    ~120ms/frame) fails; peak >=90 passes; in between is
    unjudged (content updating first, 120 never promised)."""
    text = "\n".join(lines)
    peaks = [int(m) for m in
             re.findall(r"滚动 2 秒峰值 (\d+)", text)]
    if not peaks:
        return None
    peak = max(peaks)
    mains = [int(m) for m in
             re.findall(r"javaMain=(\d+)", text)]
    java_main = max(mains) if mains else 0
    if peak >= 90:
        return (True, f"scroll-fps: peak={peak} "
                f"javaMain={java_main}")
    trav = [float(m) for m in
            re.findall(r"travAvgMs=([0-9.]+)", text)]
    trav_avg = max(trav) if trav else 0
    if peak < 30 and (java_main >= 80 or trav_avg >= 50):
        return (False, f"scroll-fps: peak={peak} "
                f"javaMain={java_main} travAvgMs={trav_avg} "
                "（主线程 traversal 饱和低帧，音乐应用形态）")
    return None


def gpu_share_verdict(lines):
    """GPU direct share: directFrames/present at the last
    milestone >=30 presents. Music-app shape (8/30, flush
    every frame to CPU CG) fails; >=80% passes. Content
    updating is judged elsewhere; this only proves where
    pixels were drawn."""
    best = None
    for ln in lines:
        if "directFrames=" not in ln or "present=" not in ln:
            continue
        d = kv(ln)
        try:
            present = int(d.get("present", 0))
            direct = int(d.get("directFrames", 0))
        except ValueError:
            continue
        if present >= 30:
            best = (present, direct)
    if best is None:
        return None
    present, direct = best
    share = 100.0 * direct / present
    if share >= 80:
        return (True, f"gpu-share: {direct}/{present} "
                f"={share:.0f}% GPU 直绘")
    if share < 50:
        return (False, f"gpu-share: {direct}/{present} "
                f"={share:.0f}%（多数帧 CPU 绘制/flush）")
    return None


def capture_verdict(lines):
    """Geek capture: enabled line must carry the honest
    scope (http-stack, https=metadata); a capture line
    claiming https plaintext fails."""
    text = "\n".join(lines)
    if "https=plaintext" in text or "capture: decrypted" in text:
        return (False, "capture: 声称 HTTPS 明文/解密，不诚实")
    rows = [ln for ln in lines if "capture: enabled=" in ln]
    if not rows:
        return None
    last = rows[-1]
    if "scope=http-stack" not in last or \
            "https=metadata" not in last:
        return (False, "capture: enabled 行缺 scope/https 标注")
    if "src=0a894934" not in last:
        return (False, "capture: src 非当前构建")
    return (True, "capture: " + last.split("capture: ", 1)[-1]
            .strip())


def circular_reveal_verdict(lines):
    """EhViewer shape: generated ViewAnimationUtils stub
    returned null, app chained Animator.setDuration on it,
    uncaught NPE killed the main thread (ended guest-exit).
    The overlay shadow logs a proof line per creation.
    Proof with no Animator NPE after it passes; the NPE
    shape with no later proof fails (old device log);
    absent both is unexercised (other apps never call it).
    A guest-exit after a proof with no NPE is a normal
    exit, not this crash."""
    proofs = [i for i, ln in enumerate(lines)
              if "anim: circular-reveal created" in ln]
    npes = [i for i, ln in enumerate(lines)
            if "NullPointerException" in ln
            and ("Animator.setDuration" in ln
                 or "createCircularReveal" in ln)]
    # The stack line alone (no NPE text) also marks it when
    # paired with an uncaught-exception header nearby.
    if not npes and any("uncaught exception" in ln
                        for ln in lines):
        npes = [i for i, ln in enumerate(lines)
                if "GalleryDetailScene.createCircularReveal"
                in ln]
    if proofs:
        last = proofs[-1]
        if "src=overlay-0a894934" not in lines[last]:
            return (False, "circular-reveal: 证明行 src "
                    "非当前构建")
        if any(i > last for i in npes):
            return (False, "circular-reveal: 证明后仍有 "
                    "Animator NPE 崩溃形态")
        return (True, f"circular-reveal: created="
                f"{len(proofs)} 无 Animator NPE")
    if npes:
        return (False, "circular-reveal: Animator "
                "setDuration NPE（旧桩返回 null 形态）")
    return None


def large_bmp_verdict(lines):
    """Manga reader large pages: the old shape copied
    ~1.2GB of large bitmaps with zero large-cache hits
    (exposed bitmaps had their version bumped per draw).
    Many large insertions + zero hits + huge copy volume
    fails; real large hits pass."""
    rows = []
    for ln in lines:
        if "bmpBypassLarge=" in ln and "bmpLargeHit=" in ln:
            d = kv(ln)
            try:
                rows.append((int(d["bmpBypassLarge"]),
                             int(d["bmpLargeHit"]),
                             int(float(d.get(
                                 "bmpCopyLargeKB", 0)))))
            except (KeyError, ValueError):
                continue
    if not rows:
        return None
    bypass, hit, copy_kb = rows[-1]
    if bypass >= 20 and hit == 0 and copy_kb >= 200000:
        return (False, f"large-bmp: bypassLarge={bypass} "
                f"largeHit=0 copyLargeKB={copy_kb} "
                "（大图每帧拷贝、缓存零命中）")
    if hit > 0 and bypass + hit >= 10:
        return (True, f"large-bmp: largeHit={hit} "
                f"bypassLarge={bypass} copyLargeKB={copy_kb}")
    return None


def fullscreen_verdict(lines):
    """Immersive proof: immersive=on must carry zero
    insets (content fills the guest surface); on with a
    status/nav inset left is the cannot-fullscreen
    shape. immersive=off alone is unexercised."""
    rows = [ln for ln in lines
            if "fullscreen: immersive=" in ln]
    if not rows:
        return None
    for ln in rows:
        if "src=overlay-0a894934" not in ln:
            return (False, "fullscreen: 证明行 src 非当前构建")
    on = [ln for ln in rows if "immersive=on" in ln]
    if not on:
        return None
    last = on[-1]
    m = re.search(r"insets=(-?\d+),(-?\d+),(-?\d+),(-?\d+)",
                  last)
    if not m:
        return (False, "fullscreen: immersive=on 无 insets")
    insets = [int(x) for x in m.groups()]
    if any(v != 0 for v in insets):
        return (False, f"fullscreen: immersive=on 但 "
                f"insets={insets} 未归零（无法全屏形态）")
    return (True, "fullscreen: immersive=on insets=0,0,0,0")


def launch_reenter_verdict(lines):
    """Direct-enter + re-enter: direct-focus=ok and
    reenter first-frame ok pass; stuck progress reset or
    black-0fps re-enter fails (the dcomic shape).
    Fresh-install launch: the last session-verified
    decides -- =0 after retries is the new-install
    no-entry shape (host list had not rescanned,
    dispatch no-opped, fake 100%); a later =1 from the
    retry/classic path passes."""
    text = "\n".join(lines)
    if "reenter: first-frame result=black-0fps" in text:
        return (False, "launch: reenter 黑屏 0fps 形态")
    if "launch: progress-reset=stuck" in text:
        return (False, "launch: 正在打开进度卡死后复位形态")
    verified = [ln for ln in lines
                if "launch: session-verified=" in ln]
    if verified:
        last = verified[-1]
        if "session-verified=0" in last:
            return (False,
                    "launch: session-verified=0 "
                    "新装首启未进形态")
        if "src=0a894934" not in last:
            return (False,
                    "launch: session-verified src 非当前构建")
    ok = []
    if "launch: direct-focus=ok" in text:
        if "src=0a894934" not in text.split(
                "launch: direct-focus=ok", 1)[1].splitlines()[0]:
            return (False, "launch: direct-focus src 非当前构建")
        ok.append("direct-focus=ok")
    if verified:
        ok.append("session-verified=1")
    if "reenter: first-frame result=ok" in text:
        ok.append("reenter=ok")
    if ok:
        return (True, "launch: " + " ".join(ok))
    return None


def tts_verdict(lines):
    """Novel TTS: speak count with result=ok and done
    callbacks pass; speak error / done never arriving
    after speaks fails the silent-stub shape."""
    speaks = [kv(ln) for ln in lines if "tts: speak count=" in ln]
    dones = [kv(ln) for ln in lines if "tts: done count=" in ln]
    if not speaks and not dones:
        return None
    if any("result=error" in ln for ln in lines
           if "tts: speak" in ln):
        return (False, "tts: speak result=error")
    speak_n = max([int(float(d.get("count", 0)))
                   for d in speaks] or [0])
    done_n = max([int(float(d.get("count", 0)))
                  for d in dones] or [0])
    if speak_n > 0 and done_n == 0:
        return (False, f"tts: speak={speak_n} done=0 "
                "（无声桩/回调未到形态）")
    if speak_n > 0:
        return (True, f"tts: speak={speak_n} done={done_n}")
    return None


def music_verdict(lines):
    """Music playback: audio output running plus audible
    samples pass; AudioQueue failure fails."""
    text = "\n".join(lines)
    if "AudioQueueNewOutput failed" in text or \
            "AudioQueueStart failed" in text:
        return (False, "music: AudioQueue 启动失败")
    audible = [float(m) for m in re.findall(
        r"([0-9.]+)% of samples audible", text)]
    if "audio: output running" in text and audible \
            and max(audible) > 0:
        return (True, f"music: output running audible="
                f"{max(audible):.0f}%")
    if audible and max(audible) == 0:
        return (False, "music: 采样全静音 audible=0%")
    return None


def orientation_verdict(lines):
    """Video landscape: requested landscape/portrait with
    applied ok passes; applied error fails."""
    rows = [ln for ln in lines if "orientation: " in ln]
    if not rows:
        return None
    if any("orientation: applied=" in ln
           and "result=error" in ln for ln in rows):
        return (False, "orientation: applied result=error")
    applied = [ln for ln in rows
               if "orientation: applied=" in ln
               and "result=ok" in ln]
    if applied:
        return (True, "orientation: " + applied[-1].split(
            "orientation: ", 1)[-1].strip())
    return None


def store_detail_verdict(lines):
    """Store detail asset load: ok from api/cache/static/
    stale-cache passes; a bare failure reason is reported,
    never a generic 加载失败 with no cause."""
    rows = [kv(ln) for ln in lines if "store-detail: " in ln]
    if not rows:
        return None
    for d in rows:
        if d.get("src") != "0a894934":
            return (False, "store-detail: src 非当前构建")
        if d.get("result") == "ok":
            if d.get("source") not in ("api", "cache", "static", "hiwiki",
                                       "stale-cache"):
                return (False, "store-detail: ok 但 source="
                        f"{d.get('source')} 非法")
        elif d.get("result") not in ("rate-limited", "network",
                                     "no-apk", "bad-repo",
                                     "hiwiki-missing") and \
                not str(d.get("result", "")).startswith("http-"):
            return (False, "store-detail: result="
                    f"{d.get('result')} 无具体原因")
    last = rows[-1]
    if last.get("result") == "ok":
        return (True, f"store-detail: repo={last.get('repo')} "
                f"source={last.get('source')}")
    return (False, f"store-detail: repo={last.get('repo')} "
            f"result={last.get('result')}（已给具体原因+重试）")


def libcore_crash(lines):
    """w67 device crash shape: libcore natives did not load ->
    System failed to initialise -> crash before first frame."""
    text = "\n".join(lines)
    if "libcore's natives did not all load" in text:
        return "libcore natives 未全加载（w67 崩溃形态）"
    if "java/lang/System failed to initialise" in text:
        return "System 初始化失败（w67 崩溃形态）"
    if "reason=crash-before-frame" in text:
        return "首帧前崩溃 crash-before-frame"
    return None


def main(argv):
    if len(argv) < 2:
        print("用法: check-log.py <container_boot.log>")
        return 2
    try:
        lines = open(argv[1], encoding="utf-8",
                     errors="replace").read().splitlines()
    except OSError as e:
        print(f"读不了日志: {e}")
        return 2
    start = None
    for i, ln in enumerate(lines):
        if "template: 1.0.1-52259de0" in ln:
            start = i
    if start is None:
        stamps = sorted(set(re.findall(r"4\.0\.0-w\d+",
                                       "\n".join(lines))))
        # Regression sample: an old log showing the freeze +
        # root-finish pattern must be reported as a problem,
        # never waved through as merely unjudgeable.
        circ = circular_reveal_verdict(lines)
        if circ is not None and not circ[0]:
            print(f"旧日志回归样本：{circ[1]}"
                  f"（戳: {stamps or '无'}），不判通过")
            return 1
        frozen = freeze_verdict(lines)
        root_finish = any("the last activity finishes" in ln
                          for ln in lines)
        crash = libcore_crash(lines)
        if crash:
            print(f"旧日志回归样本：{crash}（戳: {stamps or '无'}），不判通过")
            return 1
        # w71 regression sample: the 2026-12-20 device
        # failure shape (template update dead at UUID
        # validation, generic reason=validation, old
        # stamp) must fail outright, not read as untested.
        if any("template-update:" in ln
               and "result=fail" in ln
               and "reason=validation" in ln
               for ln in lines):
            print(f"旧日志回归样本：模板更新校验失败 "
                  f"reason=validation（戳: {stamps or '无'}），"
                  f"不判通过")
            return 1
        if frozen or root_finish:
            print(f"旧日志回归样本：{frozen or '卡死=0'} "
                  f"根部finish={1 if root_finish else 0} "
                  f"（戳: {stamps or '无'}），不判通过")
            return 1
        # Standalone update-check log (Logs/update-check.log
        # has no template stamp): judge that line alone.
        for verdict in (first_frame_verdict(lines),
                        install_verdict(lines),
                        loopback_verdict(lines),
                        update_check_verdict(lines),
                        guide_verdict(lines),
                        libload_verdict(lines),
                        icon_verdict(lines),
                        frozen_escalate_verdict(lines),
                        media_verdict(lines),
                        crash_verdict(lines),
                        codewrite_verdict(lines),
                        icu_verdict(lines),
                        tls_verdict(lines),
                        scroll_fps_verdict(lines),
                        gpu_share_verdict(lines),
                        capture_verdict(lines),
                        circular_reveal_verdict(lines),
                        large_bmp_verdict(lines),
                        fullscreen_verdict(lines),
                        launch_reenter_verdict(lines),
                        tts_verdict(lines),
                        music_verdict(lines),
                        orientation_verdict(lines),
                        store_detail_verdict(lines)):
            if verdict is not None:
                ok, message = verdict
                print(message)
                if not ok:
                    return 1
        if any(v is not None for v in
               (update_check_verdict(lines),
                circular_reveal_verdict(lines),
                fullscreen_verdict(lines),
                launch_reenter_verdict(lines),
                guide_verdict(lines))):
            return 0
        print(f"无 当前构建会话（日志戳: {stamps or '无'}），未测，不判通过")
        return 2
    seg = lines[start:]
    crash = libcore_crash(seg)
    if crash:
        print(f"{crash}，首帧路径未通")
        return 1
    # update-check is manual; absent is unexercised, present
    # must be self-consistent (no fake success).
    for verdict in (first_frame_verdict(lines),
                    install_verdict(lines),
                    loopback_verdict(lines),
                    update_check_verdict(lines),
                    guide_verdict(lines),
                    libload_verdict(lines),
                    icon_verdict(lines),
                    frozen_escalate_verdict(lines),
                    media_verdict(lines),
                    crash_verdict(lines),
                    codewrite_verdict(lines),
                    icu_verdict(lines),
                    tls_verdict(lines),
                    scroll_fps_verdict(lines),
                    gpu_share_verdict(lines),
                    capture_verdict(lines),
                    circular_reveal_verdict(lines),
                    large_bmp_verdict(lines),
                    fullscreen_verdict(lines),
                    launch_reenter_verdict(lines),
                    tts_verdict(lines),
                    music_verdict(lines),
                    orientation_verdict(lines),
                    store_detail_verdict(lines)):
        if verdict is not None:
            ok, message = verdict
            print(message)
            if not ok:
                return 1
    libcore = [kv(ln) for ln in seg if "libcore: natives=" in ln]
    libcore = [d for d in libcore if d.get("src") == "0a894934"]
    if not libcore:
        print("当前构建会话无 libcore: natives= proof 行，libcore 未证")
        return 1
    lc = libcore[-1]
    m = re.fullmatch(r"(\d+)/(\d+)", lc.get("natives", ""))
    if not m or int(m.group(1)) != 3 or int(m.group(2)) != 3 \
            or lc.get("systemInit") != "ok":
        print(f"libcore: natives={lc.get('natives')} "
              f"systemInit={lc.get('systemInit')}，未全加载/初始化失败")
        return 1
    print("libcore: natives=3/3 systemInit=ok")
    perm = [kv(ln) for ln in seg
            if ln.strip().startswith("perm:") or " perm: mask=" in ln]
    perm = [d for d in perm if "mask" in d]
    if not perm:
        print("当前构建会话无 perm: proof 行")
        return 1
    d = perm[-1]
    if d.get("src") != "0a894934":
        print(f"perm: src={d.get('src')} 不是当前构建标识")
        return 1
    bad = [f for f in PERM_FIELDS if num(d, f) is None]
    if bad:
        print(f"perm: 数值字段缺失/非数值: {bad}")
        return 1
    mask = int(num(d, "mask"))
    if mask < 0 or mask > 2047:
        print(f"perm: mask={mask} 越界（0..2047）")
        return 1
    if int(num(d, "calendarBit")) != (1 if mask & 1024 else 0):
        print("perm: calendarBit 与 mask 不一致")
        return 1
    full = [kv(ln) for ln in seg
            if ln.strip().startswith("full:") or " full: calRows=" in ln]
    full = [x for x in full if "calRows" in x]
    if not full:
        print("当前构建会话无 full: proof 行，全功能桥未证")
        return 1
    f = full[-1]
    if f.get("src") != "0a894934":
        print(f"full: src={f.get('src')} 不是当前构建标识")
        return 1
    bad = [k for k in FULL_FIELDS if num(f, k) is None]
    if bad:
        print(f"full: 数值字段缺失/非数值: {bad}")
        return 1
    for k in FULL_FIELDS:
        if num(f, k) < 0:
            print(f"full: {k}={f[k]} 负计数")
            return 1
    if int(num(f, "localNet")) not in (0, 1, 2):
        print(f"full: localNet={f['localNet']} 越界")
        return 1
    # Switch gates.
    if not (mask & 512) and (int(num(d, "ctRows")) > 0
                             or int(num(d, "ctWrite")) > 0):
        print("通讯录开关关但 ctRows/ctWrite 非零，数据泄漏")
        return 1
    if not (mask & 1024) and (int(num(f, "calRows")) > 0
                              or int(num(f, "calWrites")) > 0):
        print("日历开关关但 calRows/calWrites 非零，数据泄漏")
        return 1
    if not (mask & 256) and (int(num(d, "btFound")) > 0
                             or int(num(d, "btConn")) > 0
                             or int(num(d, "btGatt")) > 0
                             or int(num(f, "btSrv")) > 0):
        print("蓝牙开关关但 bt 计数非零，数据泄漏")
        return 1
    guest = [ln for ln in seg if "full-guest:" in ln
             and "src=overlay-0a894934" in ln]
    if not guest:
        print("当前构建会话无 full-guest: src=overlay-0a894934 行，影子 dex 未证")
        return 1
    # --- w71: zh table, template update, back levels, freeze,
    # ended/restart. zh/template-update lines are written by the
    # plugin just before launch, i.e. just before the stamp.
    pre = lines[max(0, start - 30):]
    zh = [kv(ln) for ln in pre if "zh: loaded=" in ln]
    zh = [d for d in zh if d.get("src") == "0a894934"]
    if not zh or int(num(zh[-1], "loaded") or 0) != 273:
        print("无 zh: loaded=273 src=0a894934 行，中文表未证")
        return 1
    if num(zh[-1], "hit") is None or num(zh[-1], "miss") is None:
        print("zh: hit/miss 非数值")
        return 1
    clean = "template: 1.0.1-52259de0-clean" in seg[0] or any(
        "template: 1.0.1-52259de0-clean" in ln for ln in seg[:3])
    want_to = "to=1.0.1-52259de0-clean" if clean else "to=1.0.1-52259de0"
    upd = [ln for ln in pre if "template-update:" in ln
           and re.search(re.escape(want_to) + r" result=", ln)
           and "src=0a894934" in ln]
    if not upd:
        print(f"无 template-update: {want_to} 行，自动更新未证")
        return 1
    # w71: result/reason/notice strict; same failure notice
    # presented at most once (dedup), fail needs a reason.
    # reason whitelist = TemplateUpdater.reasonCode codes
    # plus none/attempted/running from ContainerHomeView;
    # a bogus reason must fail, not pass as a real failure.
    reason_codes = (
        "none", "attempted", "running", "missing-apk",
        "package-mismatch", "validation", "swap",
        "no-cert", "wrong-team", "no-template", "aot",
        "signature", "locked", "runtime-missing", "sign",
        "write", "other",
        # w71 UUID reconcile: healed success + stable
        # unprovable-ownership failures. The old generic
        # uuid-mismatch shape is NOT whitelisted.
        "uuid-healed", "uuid-missing", "uuid-invalid",
        "uuid-foreign", "uuid-claimed", "uuid-unsafe",
        "uuid-changed")
    # w71: template-uuid proof lines. A healed claim in
    # template-update must be backed by a healed line
    # before it; forged ok/uuid-healed alone fails.
    uuid_lines = [ln for ln in pre if "template-uuid:" in ln
                  and "src=0a894934" in ln]
    healed_at = []
    for ln in uuid_lines:
        ud0 = kv(ln)
        if ud0.get("result") == "healed":
            if ud0.get("kind") not in ("uuid", "case"):
                print(f"template-uuid healed kind 非法: {ln.strip()[-80:]}")
                return 1
            healed_at.append(lines.index(ln) if ln in lines else -1)
        elif ud0.get("result") == "fail":
            if ud0.get("reason") not in (
                    "uuid-missing", "uuid-invalid",
                    "uuid-foreign", "uuid-claimed",
                    "uuid-unsafe", "uuid-changed"):
                print(f"template-uuid fail reason 非法: {ln.strip()[-80:]}")
                return 1
        else:
            print(f"template-uuid 行非法: {ln.strip()[-80:]}")
            return 1
    notice_keys = []
    for ln in upd:
        ud = kv(ln)
        if ud.get("result") not in (
                "ok", "fail", "current", "skipped") \
                or ud.get("reason") not in reason_codes \
                or ud.get("notice") not in ("0", "1"):
            print(f"template-update 行非法: {ln.strip()[-80:]}")
            return 1
        if ud["result"] == "fail" and ud["reason"] == "none":
            print("template-update fail 无 reason")
            return 1
        if ud["result"] == "current" \
                and ud["reason"] != "none":
            print("template-update current reason 非 none")
            return 1
        if ud["result"] == "ok" and ud["reason"] not in (
                "none", "uuid-healed"):
            print("template-update ok reason 非 none/uuid-healed")
            return 1
        if ud["result"] == "ok" \
                and ud["reason"] == "uuid-healed":
            upd_idx = lines.index(ln) if ln in lines else -1
            if not any(0 <= h < upd_idx for h in healed_at):
                print("template-update uuid-healed 无 "
                      "template-uuid healed 佐证（伪造放行）")
                return 1
        if ud["result"] == "fail" \
                and ud["reason"] == "uuid-healed":
            print("template-update fail reason=uuid-healed 矛盾")
            return 1
        if ud["notice"] == "1":
            key = (ud.get("from"), ud.get("to"),
                   ud.get("reason"))
            if key in notice_keys:
                print("template-update 同一失败重复提示")
                return 1
            notice_keys.append(key)
    back_levels = [kv(ln) for ln in seg if "back: level=" in ln
                   and "count=" not in ln]
    for bd in back_levels:
        if bd.get("level") not in ("inner", "home", "stay"):
            print(f"back: level={bd.get('level')} 非法")
            return 1
        for k in ("inner", "home", "stay", "stack"):
            if num(bd, k) is None:
                print(f"back: {k} 非数值")
                return 1
    # Triple stay-swipe exit: exit only as count=3 after
    # stay count=1 then count=2 in this session.
    # Strict order 1->2->exit3; inner/home resets.
    # (w63 checker accumulated counts session-wide and
    # missed stay1->inner->stay2->exit and
    # stay1->stay1->stay2->exit; both must fail now.)
    exit_seq = []
    state = 0  # 0 expect stay1, 1 expect stay2,
    # 2 expect exit, 3 just exited, -1 poisoned
    for ln in seg:
        if "back: level=" not in ln:
            continue
        bd = kv(ln)
        lvl, cnt = bd.get("level"), bd.get("count")
        if cnt is None:
            if lvl in ("inner", "home"):
                state = 0
            continue
        exit_seq.append((lvl, cnt))
        if lvl == "stay" and cnt == "1":
            if state == 1:
                state = -1  # duplicate 1: broken sequence
            elif state in (0, 3, -1):
                state = 1
            else:
                state = -1
        elif lvl == "stay" and cnt == "2":
            state = 2 if state == 1 else -1
        elif lvl == "exit":
            if cnt == "3" and state in (2, 3):
                state = 3
            else:
                print(f"back: level=exit count={cnt} "
                      f"无严格前置 stay 1->2，误退")
                return 1
        else:
            print(f"back: level={lvl} count={cnt} 非法")
            return 1
    if exit_seq:
        print(f"back-exit: {exit_seq}")
    # Hint lines (Swift) must mirror stay counts 1/2 in
    # order; exit must be followed by exit-open ok=1.
    hints = [kv(ln).get("count") for ln in seg
             if "back: hint count=" in ln]
    stays = [c for lvl, c in exit_seq if lvl == "stay"]
    if hints != stays:
        print(f"back: hint {hints} 与 stay count {stays} 不一致")
        return 1
    # w71: exit-open ok=1 alone is fake proof (w68 bare
    # gnoix:// reported ok=1, guest never left). Require a
    # reason, and bridge-minimize needs exit-closed ok=1.
    # tripleExit=0: exit must be suppressed, never opened.
    sw_lines = [ln for ln in seg if "switches: gpu=" in ln]
    triple_off = bool(sw_lines) and \
        "tripleExit=0/" in sw_lines[-1]
    if any(lvl == "exit" for lvl, _ in exit_seq):
        opens = [kv(ln) for ln in seg
                 if "back: exit-open ok=" in ln]
        if triple_off:
            if opens and opens[-1].get("ok") == "1":
                print("tripleExit=0 但 exit-open ok=1，开关失效")
                return 1
            if not any("back: exit-suppressed tripleExit=0"
                       in ln for ln in seg):
                print("tripleExit=0 但无 exit-suppressed 行")
                return 1
        elif not opens or opens[-1].get("ok") != "1" \
                or opens[-1].get("reason") not in (
                    "bridge-minimize", "classic-ui", "url-ui"):
            print("back: level=exit 后无带 reason 的 "
                  "exit-open ok=1，退回 Gnoix 未证")
            return 1
        elif opens[-1].get("reason") == "bridge-minimize":
            closed = [kv(ln) for ln in seg
                      if "back: exit-closed ok=" in ln]
            if not closed or closed[-1].get("ok") != "1":
                print("bridge-minimize 后无 exit-closed "
                      "ok=1，会话未真关/最小化")
                return 1
    if any("back: 左划返回，已发 BACK" in ln for ln in seg) \
            and not back_levels:
        print("有左划 BACK 但无 back: level= 三级判读行")
        return 1
    if any("the last activity finishes" in ln for ln in seg) \
            and not any("root finish ignored" in ln
                        or "root back ignored" in ln
                        or "level=stay" in ln or "level=home" in ln
                        for ln in seg):
        print("根部 finish 未被拦截（无 ignored/level 行）")
        return 1
    freeze_det = [ln for ln in seg if "freeze-detected:" in ln]
    freeze_rec = [ln for ln in seg if "freeze-recovered:" in ln
                  or "freeze: recovered" in ln]
    ended_lines = [kv(ln) for ln in seg if "ended: reason=" in ln]
    if freeze_det and not freeze_rec and not ended_lines:
        print("freeze-detected 后无 recovered/ended，自愈未证")
        return 1
    frozen = freeze_verdict(seg)
    if frozen and not freeze_rec and not ended_lines:
        print(f"{frozen}，且无 freeze-recovered/ended，自愈未证")
        return 1
    if frozen and not freeze_det:
        print(f"{frozen}，但无 freeze-detected，看门狗未触发")
        return 1
    sw = [ln for ln in seg if "switches: gpu=" in ln
          and "src=0a894934" in ln]
    if not sw:
        print("无 switches: 开关来源判读行")
        return 1
    if "tripleExit=" not in sw[-1]:
        print("switches: 无 tripleExit= 三次划退开关行")
        return 1
    print(f"switches: {sw[-1].strip()[-90:]}")
    for ed in ended_lines:
        r = num(ed, "restart")
        if r is not None and r >= 3 and ed.get("limit") != "1":
            print("ended restart>=3 但 limit!=1，防死循环未证")
            return 1
    print(f"zh: loaded=273 hit={zh[-1]['hit']} miss={zh[-1]['miss']}")
    print(f"template-update: {upd[-1].strip()[-80:]}")
    if back_levels:
        bd = back_levels[-1]
        print(f"back: level={bd['level']} inner={bd['inner']} "
              f"home={bd['home']} stay={bd['stay']} stack={bd['stack']}")
    if freeze_det:
        print(f"freeze: detected={len(freeze_det)} "
              f"recovered={len(freeze_rec)}")
    if ended_lines:
        print(f"ended: {ended_lines[-1]}")
    # --- w71 privilege: switches vs counters vs guest proof.
    def switch_val(key):
        m = re.search(rf"\b{key}=([01])/(file|default)\b",
                      sw[-1])
        return int(m.group(1)) if m else None
    shizuku_on = switch_val("shizuku")
    root_on = switch_val("root")
    if clean:
        # clean template crops geek switch fields; any
        # present value must be off
        if shizuku_on not in (None, 0) or root_on not in (None, 0):
            print("纯净版 switches 极客开关非关")
            return 1
        shizuku_on = root_on = 0
    elif shizuku_on is None or root_on is None:
        print("switches: shizuku/root 缺失或无来源")
        return 1
    priv = [kv(ln) for ln in seg if "privilege: shizuku=" in ln
            and "ping=" in ln and ln.rstrip().endswith("src=0a894934")]
    if not priv:
        if not clean:
            print("无 privilege: 计数行")
            return 1
        priv = [{"shizuku": "0", "root": "0", "ping": "0",
                 "auth": "0", "process": "0", "su": "0",
                 "attach": "0", "userService": "0"}]
    pd_ = priv[-1]
    for k in ("shizuku", "root", "ping", "auth", "process",
              "su", "attach", "userService"):
        if num(pd_, k) is None or num(pd_, k) < 0:
            print(f"privilege: {k} 非数值/负")
            return 1
    if int(num(pd_, "shizuku")) != shizuku_on or \
            int(num(pd_, "root")) != root_on:
        print("privilege: 开关与 switches 行不一致")
        return 1
    guest_priv = [kv(ln) for ln in seg
                  if "privilege-guest:" in ln
                  and "src=overlay-0a894934" in ln]
    if not guest_priv:
        print("无 privilege-guest: 行，客侧未证")
        return 1
    gd = guest_priv[-1]
    if num(gd, "shizuku") is None or \
            int(num(gd, "shizuku")) != shizuku_on or \
            num(gd, "root") is None or \
            int(num(gd, "root")) != root_on:
        print("privilege-guest: 开关不一致")
        return 1
    if int(num(gd, "sm") or 0) != 1:
        print("privilege-guest: sm!=1，ServiceManager 未通")
        return 1
    if any("IServiceManager.getService" in ln
           and "null object" in ln for ln in seg):
        print("IServiceManager 空指针仍在")
        return 1
    if shizuku_on:
        if int(num(gd, "shizukuPing") or 0) != 1 or \
                int(num(pd_, "ping")) < 1:
            print("Shizuku 开但 ping 未证")
            return 1
    else:
        if int(num(gd, "shizukuPing") or 0) != 0 or any(
                int(num(pd_, k)) > 0 for k in
                ("ping", "auth", "process", "attach",
                 "userService")):
            print("Shizuku 关但计数非零，服务泄漏")
            return 1
    if not root_on and int(num(pd_, "su")) > 0:
        print("Root 关但 su 计数非零")
        return 1
    # --- w71 modifier / adblock / adb / no-recovery.
    if any("恢复码" in ln for ln in seg):
        print("日志仍提恢复码，删除未净")
        return 1
    modifier_on = switch_val("modifier")
    adblock_on = switch_val("adblock")
    if clean:
        if modifier_on not in (None, 0):
            print("纯净版 switches modifier 非关")
            return 1
        modifier_on = 0
    if modifier_on is None or adblock_on is None:
        print("switches: modifier/adblock 缺失或无来源")
        return 1
    ad_lines = [kv(ln) for ln in seg
                if "adblock:" in ln and "blocked=" in ln]
    if not ad_lines:
        print("无 adblock: blocked= 判据行")
        return 1
    blocked_seq = []
    for ad in ad_lines:
        if num(ad, "blocked") is None or num(ad, "checked") is None:
            print("adblock: blocked/checked 非数值")
            return 1
        if int(num(ad, "blocked")) < 0 or \
                int(num(ad, "checked")) < int(num(ad, "blocked")):
            print("adblock: 计数异常")
            return 1
        blocked_seq.append(int(num(ad, "blocked")))
    if blocked_seq != sorted(blocked_seq):
        print("adblock: blocked 计数倒退，假计数")
        return 1
    if not adblock_on and any(b > 0 for b in blocked_seq):
        print("去广告关但 blocked>0，关开关未恢复")
        return 1
    mod_lines = [ln for ln in seg if "mod:" in ln]
    if not clean and not any("mod: enabled=" in ln
                             for ln in mod_lines):
        print("无 mod: enabled= 判据行")
        return 1
    if clean and mod_lines:
        print("纯净版仍有 mod: 行")
        return 1
    if modifier_on:
        if not any("mod: attach=1" in ln for ln in mod_lines):
            print("修改器开但无 mod: attach=1")
            return 1
    else:
        if any(k in ln for ln in mod_lines for k in
               ("scanHits=", "mod: write=", "mod: freeze=",
                "mod: speed=")):
            print("修改器关但有扫描/写/冻结/变速行")
            return 1
    for ln in mod_lines:
        md = kv(ln)
        for k in ("scanHits", "freeze", "writes", "fails"):
            if k in md and (num(md, k) is None
                           or num(md, k) < 0):
                print(f"mod: {k} 非数值/负")
                return 1
        if "speed=" in ln:
            v = num(md, "speed")
            if v is None or v not in (0.5, 1, 2, 5):
                print("mod: speed 非 0.5/1/2/5")
                return 1
        if "mod: write=" in ln and md.get("write") not in (
                "ok", "fail"):
            print("mod: write 结果非法")
            return 1
        if "scanHits" in md and num(md, "scanHits") > 100000:
            print("mod: scanHits 超 10 万上限，假计数")
            return 1
        if md.get("write") == "ok" and num(md, "ok") == 0:
            print("mod: write=ok 但 ok=0，假计数")
            return 1
        if md.get("write") == "fail" and num(md, "fail") == 0:
            print("mod: write=fail 但 fail=0，假计数")
            return 1
    freeze_seq = [kv(ln) for ln in mod_lines
                  if "mod: freeze=" in ln]
    for prev, cur in zip(freeze_seq, freeze_seq[1:]):
        if (num(prev, "freeze") == num(cur, "freeze")
                and num(prev, "freeze") > 0
                and num(cur, "writes") < num(prev, "writes")
                and num(cur, "fails") <= num(prev, "fails")):
            print("mod: freeze writes 倒退，假计数")
            return 1
    # --- w71 modifier drag proof: mod: drag=start/end with
    # snap, drag=panel-start/panel-end, tap must never land
    # inside a drag (drag must not fire the click). Counters
    # step by exactly 1 per kind; end needs its start.
    drag_done = {"icon": 0, "panel": 0}
    drag_open = {"icon": None, "panel": None}
    drag_next = {"icon": 1, "panel": 1}
    tap_next = 1
    for ln in mod_lines:
        md = kv(ln)
        if "mod: tap " in ln:
            if not modifier_on:
                print("修改器关但有 mod: tap 行")
                return 1
            if drag_open["icon"] is not None or \
                    drag_open["panel"] is not None:
                print("mod: tap 落在拖动中，拖动误触点击")
                return 1
            if num(md, "n") != tap_next or \
                    md.get("open") not in ("0", "1") or \
                    md.get("src") != "0a894934":
                print(f"mod: tap 计数/open/src 非法: {ln.strip()[-80:]}")
                return 1
            tap_next += 1
            continue
        if "mod: drag=" not in ln:
            continue
        if not modifier_on:
            print("修改器关但有 mod: drag= 行")
            return 1
        kind = "panel" if md.get("drag", "").startswith(
            "panel-") else "icon"
        phase = md.get("drag", "").replace("panel-", "")
        n = num(md, "n")
        if md.get("src") != "0a894934" or n is None or \
                phase not in ("start", "end"):
            print(f"mod: drag 行非法: {ln.strip()[-80:]}")
            return 1
        if phase == "start":
            if drag_open[kind] is not None:
                print(f"mod: drag={md['drag']} 重复 start 无 end")
                return 1
            if int(n) != drag_next[kind]:
                print(f"mod: drag {kind} n={int(n)} 应为 "
                      f"{drag_next[kind]}，计数跳变/倒退")
                return 1
            drag_open[kind] = int(n)
        else:
            if drag_open[kind] != int(n):
                print(f"mod: drag={md['drag']} n={int(n)} "
                      "无对应 start")
                return 1
            x, y = num(md, "x"), num(md, "y")
            if x is None or y is None or x < 16 or y < 30:
                print(f"mod: drag end 坐标非法/越界: "
                      f"{ln.strip()[-80:]}")
                return 1
            if kind == "icon":
                snap = md.get("snap")
                if snap not in ("left", "right"):
                    print("mod: drag=end 无 snap=left/right 贴边")
                    return 1
                if snap == "left" and int(x) != 16:
                    print(f"mod: snap=left 但 x={int(x)} != 16 半隐藏贴边")
                    return 1
                if snap == "right" and int(x) <= 100:
                    print(f"mod: snap=right 但 x={int(x)} 不在右缘")
                    return 1
            drag_open[kind] = None
            drag_next[kind] += 1
            drag_done[kind] += 1
    if drag_open["icon"] is not None or \
            drag_open["panel"] is not None:
        print(f"mod: drag 未结束 {drag_open}，拖动未证")
        return 1
    for ln in mod_lines:
        md = kv(ln)
        if "mod: minimize=1" in ln:
            if md.get("edge") not in ("left", "right") \
                    or num(md, "x") is None \
                    or (md["edge"] == "left"
                        and int(num(md, "x")) != 16):
                print(f"mod: minimize 贴边行非法: {ln.strip()[-80:]}")
                return 1
        if "mod: snap=" in ln and "drag=" not in ln:
            if md.get("snap") not in ("left", "right") \
                    or md.get("edge") != md.get("snap"):
                print(f"mod: snap 行非法: {ln.strip()[-80:]}")
                return 1
        if "mod: restore=1" in ln and \
                md.get("edge") not in ("left", "right"):
            print(f"mod: restore 行非法: {ln.strip()[-80:]}")
            return 1
    form_counts = {"expand": 0, "collapse": 0,
                   "bead": 0, "clamp": 0}
    for ln in mod_lines:
        if "mod: form=" not in ln:
            continue
        md = kv(ln)
        form = md.get("form")
        if form not in form_counts or md.get("src") != "0a894934":
            print(f"mod: form 行非法: {ln.strip()[-80:]}")
            return 1
        form_counts[form] += 1
        if form == "bead" and (
                num(md, "radius") != 16
                or num(md, "passthrough") != 1
                or num(md, "alpha") != 0.80):
            print("mod: form=bead 参数非法")
            return 1
        if form == "expand" and (
                num(md, "radius") != 16
                or num(md, "springMs") != 360
                or num(md, "damping") != 0.76
                or md.get("edge") not in ("left", "right")):
            print("mod: form=expand 参数非法")
            return 1
        if form == "collapse" and (
                num(md, "radius") != 16
                or num(md, "durationMs") != 190
                or md.get("edge") not in ("left", "right")):
            print("mod: form=collapse 参数非法")
            return 1
        if form == "clamp" and any(
                num(md, k) is None
                for k in ("w", "h", "x", "y")):
            print("mod: form=clamp 坐标非数值")
            return 1
    print(f"mod form: {form_counts}")
    perf = [kv(ln) for ln in seg if "perf: cpu=" in ln]
    for pd in perf:
        buckets = [num(pd, k) for k in
                   ("javaMain", "render", "host", "aux",
                    "other", "threads", "topCpu", "fps")]
        if num(pd, "cpu") is None or \
                any(v is None or v < 0 for v in buckets):
            print(f"perf: 分项非数值 {pd}")
            return 1
        total = sum(buckets[:5])
        cores = num(pd, "cores")
        cpu_device = num(pd, "cpuDevice")
        window_ms = num(pd, "windowMs")
        if cores is None or cores < 1 or cores > 32 \
                or cpu_device is None \
                or abs(cpu_device
                       - round(num(pd, "cpu") / cores)) > 1 \
                or window_ms is None \
                or not 500 <= window_ms <= 3000:
            print(f"perf: cpu 口径/窗口非法 {pd}")
            return 1
        if abs(total - num(pd, "cpu")) > 40:
            print(f"perf: 分项和 {total} 与 cpu="
                  f"{pd['cpu']} 差太多，假分项")
            return 1
    if perf:
        print(f"perf: cpu={perf[-1]['cpu']} "
              f"javaMain={perf[-1]['javaMain']} "
              f"render={perf[-1]['render']} "
              f"top={perf[-1].get('top')}")
    print(f"mod drag: icon={drag_done['icon']} "
          f"panel={drag_done['panel']} taps={tap_next - 1}")
    for ln in seg:
        xd = kv(ln)
        if "adb: connect=" in ln and xd.get("result") not in (
                "ok", "fail"):
            print("adb: connect 结果非法")
            return 1
        if "adb: pair=" in ln:
            if xd.get("result") not in ("ok", "fail"):
                print("adb: pair 结果非法")
                return 1
            if xd.get("result") == "fail" and xd.get(
                    "reason") not in ("unreachable",
                                      "wrong-code",
                                      "timeout", "proto"):
                print("adb: pair 失败无分因")
                return 1
            if clean:
                print("纯净版仍有 adb: pair= 行")
                return 1
        if "time: mode=" in ln and (
                xd.get("mode") not in
                ("off", "fixed", "speed", "normal")
                or num(xd, "offset") is None):
            print("time: mode/offset 非法")
            return 1
        if "boot: stage=" in ln:
            st = xd.get("stage") or ""
            timed = ("template-init", "engine-start",
                     "xmem-open", "xmem-alias", "first-frame")
            stepped = st in ("app-start", "activity-onCreate",
                             "activity-onStart",
                             "activity-onResume",
                             "activity-visible", "looper") \
                or st.startswith("media-kit")
            if st not in timed and st != "app-oncreate" \
                    and not stepped:
                print("boot: stage/ms 非法")
                return 1
            if st == "app-oncreate" \
                    and xd.get("result") != "threw":
                print("boot: stage/ms 非法")
                return 1
            if st in timed and (num(xd, "ms") is None
                                or num(xd, "ms") < 0):
                print("boot: stage/ms 非法")
                return 1
        if "boot: stage=xmem-alias" in ln and \
                num(xd, "ms") is not None and \
                num(xd, "ms") > 5000:
            print("boot: xmem-alias 耗时过长，满转未修")
            return 1
        if "boot: stage=xmem-alias" in ln and \
                xd.get("result") not in (None, "ok",
                                         "far-alias-kept"):
            print("boot: xmem-alias result 非法")
            return 1
        if "boot: stage=xmem-alias" in ln and \
                "tries=" in ln and \
                (num(xd, "tries") is None
                 or num(xd, "tries") < 0
                 or num(xd, "tries") > 80
                 or num(xd, "deltaMiB") is None):
            print("boot: xmem-alias tries/deltaMiB 非法或尝试过多")
            return 1
        if "ip: enabled=" in ln:
            if clean:
                print("纯净版仍有 ip: 行")
                return 1
            if xd.get("enabled") not in ("0", "1"):
                print("ip: enabled 非法")
                return 1
            if xd.get("enabled") == "1" and not \
                    __import__("re").fullmatch(
                        r"\d{1,3}(\.\d{1,3}){3}",
                        xd.get("value", "")):
                print("ip: value 格式非法")
                return 1
        if "category:" in ln and xd.get("src") == "0a894934":
            pass  # create/rename/delete/assign/select: shape ok
        if "loc: lat=" in ln:
            lat, lng = num(xd, "lat"), num(xd, "lng")
            if lat is None or lng is None or \
                    not (-90 <= lat <= 90) or \
                    not (-180 <= lng <= 180):
                print("loc: lat/lng 非法")
                return 1
        if "magisk: overlay=" in ln and (
                num(xd, "overlay") is None
                or num(xd, "overlay") < 0):
            print("magisk: overlay 非法")
            return 1
    adb_lines = [kv(ln) for ln in seg if "adb: cmd=" in ln]
    totals = []
    for abd in adb_lines:
        if abd.get("result") not in ("ok", "fail") or \
                num(abd, "total") is None:
            print("adb: cmd/result/total 非法")
            return 1
        totals.append(int(num(abd, "total")))
    if totals != sorted(totals) or len(set(totals)) != len(totals):
        print("adb: total 非严格递增，假计数")
        return 1
    # all adb lines share one counter (cmd/connect/pair):
    # consecutive totals must step by exactly 1
    all_totals = []
    for ln in seg:
        if "adb:" in ln and "total=" in ln:
            xd = kv(ln)
            if num(xd, "total") is not None:
                all_totals.append(int(num(xd, "total")))
    for prev, cur in zip(all_totals, all_totals[1:]):
        if cur != prev + 1:
            print("adb: total 跳变，假计数")
            return 1
    print(f"mod: enabled={modifier_on} lines={len(mod_lines)} "
          f"adblock: enabled={adblock_on} "
          f"blocked={blocked_seq[-1]} adb={len(adb_lines)}")
    print(f"privilege: shizuku={shizuku_on} root={root_on} "
          f"ping={pd_['ping']} auth={pd_['auth']} "
          f"process={pd_['process']} su={pd_['su']} "
          f"attach={pd_['attach']} "
          f"userService={pd_['userService']} sm=1")
    # --- w71 shim + AOT + engine proof. Install lines are
    # echoed by the template from Frameworks/aot-proof.txt;
    # launch lines come from the loader per app library.
    def int_field(d, k):
        v = d.get(k)
        return int(v) if v is not None and \
            re.fullmatch(r"-?\d+", v) else None

    shim = [kv(ln) for ln in seg if "shim: table=" in ln]
    shim = [d for d in shim if d.get("src") == "0a894934"]
    if not shim:
        print("无 shim: table= proof 行，垫片未证")
        return 1
    for shd in shim:
        if (int_field(shd, "table") != 459
                or int_field(shd, "real") != 275
                or int_field(shd, "degraded") != 184
                or int_field(shd, "system") != 434):
            print(f"shim: 表计数不对 {shd}")
            return 1
    # The installer echo line carries no hit counters; the
    # runtime proof (first hit + ~10s poll) does. Judge hits
    # on the last runtime line; an echo-only log proves the
    # table was installed, not that fallback ever bound.
    shim_hits = [d for d in shim if "hitReal" in d]
    if not shim_hits:
        print("shim: 无 hitReal/hitDegraded/hitSystem 运行时证明行")
        return 1
    sd = shim_hits[-1]
    for k in ("hitReal", "hitDegraded", "hitSystem"):
        if int_field(sd, k) is None or int_field(sd, k) < 0:
            print(f"shim: {k} 非数值/负")
            return 1
    degraded_named = [ln for ln in seg
                      if "shim: degraded bound " in ln
                      and "src=0a894934" in ln]
    # Generation: the first 16 degraded binds are named, so
    # named == min(hitDegraded, 16). All-zero hits with named
    # lines (or hits without their named lines) is a forged
    # or stale proof; re-export after the ~10s proof refresh.
    if len(degraded_named) != min(int_field(sd, "hitDegraded"), 16):
        print(f"shim: hitDegraded={sd['hitDegraded']} 与降级点名行 "
              f"{len(degraded_named)} 不一致（应为 min(hit,16)）")
        return 1
    eng = [kv(ln) for ln in seg if "engine: kind=" in ln]
    eng = [d for d in eng if d.get("src") == "0a894934"]
    if not eng:
        print("无 engine: kind= 行，引擎分类未证")
        return 1
    ed = eng[-1]
    kinds = ("unity-il2cpp", "unity-mono", "xamarin", "flutter",
             "godot", "cocos", "unreal", "react-native",
             "java", "native")
    if ed.get("kind") not in kinds:
        print(f"engine: kind={ed.get('kind')} 非法")
        return 1
    if ed.get("kind") in ("unity-mono", "xamarin") \
            and ed.get("grade") != "不支持":
        print("engine: Mono/Xamarin 未判不支持，口径虚报")
        return 1
    if ed.get("kind") in ("unity-il2cpp", "flutter", "godot",
                          "cocos", "unreal", "react-native",
                          "native") and ed.get("grade") != "部分":
        print("engine: 引擎应用未封顶部分，口径虚报")
        return 1
    # ApkParser.engineGrade: java is 基线, or 部分 with GMS;
    # never 能跑/不支持.
    if ed.get("kind") == "java" \
            and ed.get("grade") not in ("基线", "部分"):
        print(f"engine: java grade={ed.get('grade')} 非法"
              "（只许基线/部分）")
        return 1
    aot_proof = [ln for ln in seg if "AOT证明" in ln
                 and "src=0a894934" in ln]
    if not aot_proof:
        print("无 AOT证明 行，AOT 未证")
        return 1
    aot_libs = [ln for ln in seg if "AOT·" in ln
                and "src=0a894934" in ln]
    install_libs = []
    launch_libs = []
    # proof_lib: 大小 is len>>10 KiB; the guard tag is set iff
    # len > 96 MiB, i.e. KiB > 98304 always tagged, KiB ==
    # 98304 tagged only when len is just over 96 MiB, smaller
    # never tagged.
    guard_kib = 96 * 1024
    sign_for = {"过": "过", "沿用": "沿用",
                "失败": "无", "跳过非arm64": "无"}
    for ln in aot_libs:
        ad = kv(ln)
        if "dlopen=" in ln:
            launch_libs.append(ln)
            if ad.get("dlopen") not in ("过", "未用"):
                print(f"AOT dlopen 值非法: {ln.strip()[-80:]}")
                return 1
            if ad.get("绑定") != "过":
                print(f"AOT 绑定未过: {ln.strip()[-80:]}")
                return 1
            u = int_field(ad, "未解析")
            if u is None or u < 0:
                print(f"AOT 未解析非数值/负: {ln.strip()[-80:]}")
                return 1
            if ad.get("镜像") not in ("AOT", "JIT"):
                print(f"AOT 镜像非法: {ln.strip()[-80:]}")
                return 1
            if (ad.get("dlopen") == "过") != (ad.get("镜像") == "AOT"):
                print(f"AOT dlopen/镜像不一致: {ln.strip()[-80:]}")
                return 1
        elif "转换=" in ln:
            install_libs.append(ln)
            if ad.get("转换") not in sign_for:
                print(f"AOT 转换值非法: {ln.strip()[-80:]}")
                return 1
            if ad.get("签名") != sign_for[ad["转换"]]:
                print(f"AOT 转换/签名不一致: {ln.strip()[-80:]}")
                return 1
            m = re.search(r"大小=(\d+)KiB", ln)
            if not m:
                print(f"AOT 逐库行无大小: {ln.strip()[-80:]}")
                return 1
            kib = int(m.group(1))
            tagged = ad.get("守卫") == "超96MB仍转换"
            if "守卫=" in ln and not tagged:
                print(f"AOT 守卫标注非法: {ln.strip()[-80:]}")
                return 1
            if kib > guard_kib and not tagged:
                print(f"AOT 大小={kib}KiB 超96MB 无守卫标注: "
                      f"{ln.strip()[-80:]}")
                return 1
            if tagged and kib < guard_kib:
                print(f"AOT 大小={kib}KiB 未超96MB 却带守卫标注: "
                      f"{ln.strip()[-80:]}")
                return 1
        else:
            print(f"AOT 行格式不明: {ln.strip()[-80:]}")
            return 1
    if len(install_libs) > 16 or len(launch_libs) > 16:
        print(f"AOT 逐库行超16上限: install={len(install_libs)} "
              f"launch={len(launch_libs)}")
        return 1

    def bounded(shown_part, total_part, unshown):
        return shown_part <= total_part <= shown_part + unshown

    # Install summary (husk-tl-aot.c proof_lib/prepare_one):
    # every tried library is either ready （转换签名： 过/沿用）
    # or skipped （跳过： 失败/跳过非arm64), shown lines are the
    # first min（尝试，16), 超96MB counts every oversize library
    # tried, shown or not.
    install_sum = [ln for ln in aot_proof if "尝试=" in ln]
    launch_sum_lines = [ln for ln in aot_proof if "加载=" in ln]
    for ln in aot_proof:
        if ln not in install_sum and ln not in launch_sum_lines \
                and "无安装证明文件" not in ln:
            print(f"AOT证明 行格式不明: {ln.strip()[-80:]}")
            return 1
    if not install_sum:
        print("无 AOT证明 尝试= 安装汇总行，AOT 安装未证"
              "（无安装证明文件不算证明）")
        return 1
    shown_ready = sum(1 for ln in install_libs
                      if kv(ln)["转换"] in ("过", "沿用"))
    shown_skipped = len(install_libs) - shown_ready
    shown_guard = sum(1 for ln in install_libs
                      if kv(ln).get("守卫") == "超96MB仍转换")
    for ln in install_sum:
        id_ = kv(ln)
        tried = int_field(id_, "尝试")
        ready = int_field(id_, "转换签名")
        skipped = int_field(id_, "跳过")
        oversize = int_field(id_, "超96MB")
        m = re.search(r"逐库行=(\d+)/(\d+)", ln)
        if None in (tried, ready, skipped, oversize) or not m:
            print(f"AOT 安装汇总数值缺失/非数值: {ln.strip()[-80:]}")
            return 1
        shown, cap = int(m.group(1)), int(m.group(2))
        if min(tried, ready, skipped, oversize) < 0 or cap != 16:
            print(f"AOT 安装汇总越界: {ln.strip()[-80:]}")
            return 1
        if tried != ready + skipped:
            print(f"AOT 安装汇总算术不一致: 尝试={tried} "
                  f"转换签名={ready} 跳过={skipped}")
            return 1
        hit = int_field(id_, "缓存命中")
        miss = int_field(id_, "缓存未命中")
        par = int_field(id_, "并行")
        if None in (hit, miss, par) or hit < 0 or miss < 0 \
                or par < 1 or par > 4:
            print(f"AOT证明 无缓存命中/缓存未命中/并行或越界: "
                  f"{ln.strip()[-80:]}")
            return 1
        if shown > 16 or shown > min(tried, 16) \
                or shown != len(install_libs):
            print(f"AOT 逐库行={shown}/16 与尝试={tried}/实际逐库行 "
                  f"{len(install_libs)} 不一致")
            return 1
        unshown = tried - shown
        if not bounded(shown_ready, ready, unshown) \
                or not bounded(shown_skipped, skipped, unshown):
            print(f"AOT 安装汇总构成与逐库行不一致: 转换签名={ready} "
                  f"(shown {shown_ready}) 跳过={skipped} "
                  f"(shown {shown_skipped}) 未显示={unshown}")
            return 1
        if oversize > tried \
                or not bounded(shown_guard, oversize, unshown):
            print(f"AOT 超96MB={oversize} 与守卫逐库行 "
                  f"{shown_guard} 不一致（未显示={unshown}）")
            return 1
    # Launch summary (husk-tl-ld.c): emitted after every app
    # library load, per-library lines only for the first 16.
    # The last summary must agree with the shown lines:
    # shown = min（加载，16), AOT镜像 within the shown-AOT count
    # plus the unshown tail, 未解析合计 (cumulative, includes
    # system libraries) at least the shown per-library sum.
    launch_sum = [kv(ln) for ln in launch_sum_lines]
    if launch_libs and not launch_sum:
        print("有 AOT 加载行但无加载汇总")
        return 1
    prev = None
    for ld_ in launch_sum:
        loaded = int_field(ld_, "加载")
        images = int_field(ld_, "AOT镜像")
        total = int_field(ld_, "未解析合计")
        if None in (loaded, images, total) or loaded < 1 \
                or images < 0 or images > loaded or total < 0:
            print(f"AOT 启动汇总数值非法: {ld_}")
            return 1
        if prev is not None and (loaded < prev[0]
                                 or images < prev[1]
                                 or total < prev[2]):
            print(f"AOT 启动汇总计数倒退: {prev} -> "
                  f"{(loaded, images, total)}")
            return 1
        prev = (loaded, images, total)
    if launch_sum:
        loaded, images, total = prev
        if len(launch_libs) != min(loaded, 16):
            print(f"AOT 启动汇总 加载={loaded} 与逐库加载行 "
                  f"{len(launch_libs)} 不一致（应为 min(加载,16)）")
            return 1
        shown_aot = sum(1 for ln in launch_libs
                        if kv(ln).get("镜像") == "AOT")
        if not bounded(shown_aot, images, loaded - len(launch_libs)):
            print(f"AOT 启动汇总 AOT镜像={images} 与逐库 AOT 行 "
                  f"{shown_aot} 不一致（加载={loaded}）")
            return 1
        per_sum = sum(int_field(kv(ln), "未解析")
                      for ln in launch_libs)
        if total < per_sum:
            print(f"AOT 未解析合计={total} 小于逐库未解析之和 "
                  f"{per_sum}，计数不一致")
            return 1
    print(f"engine: kind={ed.get('kind')} grade={ed.get('grade')}")
    print(f"shim: hitReal={sd['hitReal']} "
          f"hitDegraded={sd['hitDegraded']} "
          f"hitSystem={sd['hitSystem']} "
          f"degradedNamed={len(degraded_named)}")
    print(f"AOT: proof={len(aot_proof)} libs={len(aot_libs)} "
          f"install={len(install_libs)} launch={len(launch_libs)}")
    print(f"AOT install: {install_sum[-1].strip()[-80:]}")
    if launch_sum_lines:
        print(f"AOT launch: {launch_sum_lines[-1].strip()[-80:]}")
    if ed.get("grade") == "部分" and not launch_libs:
        print("引擎应用未触发原生库加载行（unexercised）")
        return 3
    delivered = {k: int(num(f, k)) for k in FULL_FIELDS
                 if k not in ("localNet", "tracking", "speechErr",
                              "bioFail", "advDropped")}
    print(f"perm: mask={mask} calendarBit={d['calendarBit']} "
          f"contacts={'开' if mask & 512 else '关（默认）'}")
    print(f"full 交付计数: {delivered}")
    print(f"localNet={f['localNet']} tracking={f['tracking']} "
          f"advDropped={f['advDropped']}")
    print(f"guest overlay 行: {len(guest)}")
    if not any(delivered.values()) and int(num(d, "req")) == 0:
        print("仅启动 proof，全功能通路未被应用触发"
              "（unexercised，不判 OK）")
        return 3
    perf = [kv(ln) for ln in seg if "perf-overlay:" in ln
            and "src=0a894934" in ln]
    overlay_on = any("帧率显示开关开" in ln for ln in seg)
    if overlay_on and not perf:
        print("帧率显示开但无 perf-overlay 采样行，性能占用未证")
        return 1
    if perf:
        pd = perf[-1]
        _cpu, _mem, _gpu = num(pd, "cpu"), num(pd, "memMB"), num(pd, "gpuEst")
        if (_cpu is None or _cpu < 0 or _mem is None or _mem <= 0
                or _gpu is None or not 0 <= _gpu <= 100):
            print("perf-overlay 数值异常（cpu/memMB），采样未证")
            return 1
        print(f"perf-overlay: cpu={pd.get('cpu')} "
              f"memMB={pd.get('memMB')} gpuEst={pd.get('gpuEst')} "
              f"samples={pd.get('samples')}")
    fps = [int(m) for ln in seg
           for m in re.findall(r"滚动 2 秒峰值 (\d+)", ln)]
    if fps:
        print(f"fps 峰值: {max(fps)}（内容更新优先，120 不承诺）")
    if modifier_on and (form_counts["expand"] < 1
                        or form_counts["collapse"] < 1
                        or form_counts["bead"] < 1):
        print("修改器开但悬浮窗形态展开/收起未证"
              f"（{form_counts}，unexercised）")
        return 3
    if modifier_on and (drag_done["icon"] < 1
                        or drag_done["panel"] < 1):
        print("修改器开但悬浮图标/面板拖动未证"
              f"（icon={drag_done['icon']} "
              f"panel={drag_done['panel']}，unexercised）")
        return 3
    # modifier PiP probe: optional (geek minimize
    # only), but when present it must be the honest probe
    # shape, never a claimed PiP window.
    for ln in seg:
        if "mod: pip=" in ln:
            pd = kv(ln)
            if pd.get("pip") != "probe" \
                    or pd.get("supported") not in ("0", "1") \
                    or pd.get("reason") != \
                        "host-owns-session-pip" \
                    or pd.get("src") != "0a894934":
                print(f"mod pip 行非法: {ln.strip()[-80:]}")
                return 1
    # surface criterion: at least one surface: line,
    # numeric, drawable == window(pt) x scale, origin 0,0
    # when fullscreen; any mismatch line fails (the
    # bottom-left small-content shape).
    surf = []
    for ln in seg:
        if "surface: reason=" in ln:
            d = kv(ln)
            w, h = num(d, "w"), num(d, "h")
            scale = num(d, "scale")
            win = re.search(r"window=(\d+)x(\d+)", ln)
            org = re.search(r"origin=(-?\d+),(-?\d+)", ln)
            if None in (w, h, scale) or not win or not org \
                    or d.get("reason") not in ("launch", "resize") \
                    or d.get("src") != "0a894934":
                print(f"surface 行非法: {ln.strip()[-90:]}")
                return 1
            ew = round(int(win.group(1)) * scale)
            eh = round(int(win.group(2)) * scale)
            ok = abs(w - ew) <= 1 and abs(h - eh) <= 1
            if d.get("fullscreen") == "1" and \
                    (org.group(1), org.group(2)) != ("0", "0"):
                ok = False
            if not ok or d.get("result") != "ok":
                print(f"surface 尺寸不对 w={int(w)} h={int(h)} "
                      f"expect={ew}x{eh} origin={org.group(0)} "
                      f"result={d.get('result')}")
                return 1
            surf.append(ln)
    if not surf:
        print("无 surface: 判据行，窗口尺寸未证")
        return 1
    print(f"surface: {len(surf)} 行尺寸对齐")
    # App floating window deleted: any app-PiP trigger/state
    # line, or any w-version token in the judged session, is
    # a residual of the removed feature / old stamp format.
    # (mod: pip=probe above is the modifier, retained.)
    for ln in seg:
        if "pip: trigger=" in ln or "pip: state=" in ln:
            print(f"应用悬浮残留行: {ln.strip()[-90:]}")
            return 1
        # Only our own lines are judged for w-versions
        # (guest app content is not ours to police): lines
        # carrying src=, the template stamp line, or a
        # subsystem tag of the form name-wNN:.
        if re.search(r"src=(overlay-)?w[0-9]", ln) \
                or ("template:" in ln and re.search(
                    r"(?<![A-Za-z0-9])[Ww][0-9]{2}(?![0-9])",
                    ln)) \
                or re.search(
                    r"\b[a-z][a-z0-9-]*-[Ww][0-9]{2}:", ln):
            print(f"日志含 w 版号: {ln.strip()[-90:]}")
            return 1
    # perf fake-zero: rendering at >=30fps with cpu=0
    # and gpuEst=0 is the terminated-threads-only sampling
    # bug shape, never a real reading.
    if perf and fps and max(fps) >= 30:
        pd = perf[-1]
        if num(pd, "cpu") == 0 and num(pd, "gpuEst") == 0 \
                and (num(pd, "samples") or 0) >= 3:
            print("perf-overlay cpu/gpuEst 全 0 且 fps>=30，"
                  "采样假值")
            return 1
    # FPS round diag proof: when the bridge diag line
    # carries the window fields they must be numeric and
    # self-consistent (clipSkip subset of picFast, picFast
    # subset of layerDirect, window drops bounded by window
    # submits). Content/fps themselves are not gated here:
    # content updating first, 120 never promised.
    for ln in seg:
        if "picFast=" in ln and "scope=cum" in ln:
            d = kv(ln)
            pf, cs = num(d, "picFast"), num(d, "clipSkip")
            ld = num(d, "layerDirect")
            fw, rw = num(d, "flushWinMs"), num(d, "replayWinMs")
            dw, sw = num(d, "dropWin"), num(d, "subWin")
            if None in (pf, cs, ld, fw, rw, dw, sw) \
                    or pf < 0 or cs < 0 or cs > pf or pf > ld \
                    or fw < 0 or rw < 0 or dw < 0 or sw < 0 \
                    or dw > sw:
                print(f"gpu-skia diag 窗口计数非法: "
                      f"{ln.strip()[-120:]}")
                return 1
    print("proof OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
