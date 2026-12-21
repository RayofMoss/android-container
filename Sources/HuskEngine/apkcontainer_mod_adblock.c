/* apkcontainer_mod_adblock.c — w71 modifier + ad blocking.
 * See header. Own-process only: memory scan/write touches
 * this (guest template) process, never iOS or other apps.
 * No GameGuardian code/assets; behaviour shape only. */
#define _DARWIN_C_SOURCE
#include "apkcontainer_mod_adblock.h"

#include <ctype.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/vm_map.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/time.h>
#include <unistd.h>

void tl_log_line(const char *fmt, ...);

/* ================= ad blocking ================= */

static atomic_int g_adblock_on;
static atomic_ullong g_adblock_blocked;
static atomic_ullong g_adblock_checked;

/* Built-in ad / analytics / tracking domains (suffix
 * match). Splash-ad SDKs are covered only when they fetch
 * from these hosts; locally cached splash ads cannot be
 * removed this way (stated in the report, not promised). */
static const char *kBuiltinRules[] = {
    "doubleclick.net", "googlesyndication.com",
    "googleadservices.com", "google-analytics.com",
    "googletagmanager.com", "googletagservices.com",
    "adservice.google.com", "pagead2.googlesyndication.com",
    "admob.com", "app-measurement.com",
    "crashlytics.com", "firebase-settings.crashlytics.com",
    "connect.facebook.net",
    "an.facebook.com", "ads.facebook.com",
    "ads.twitter.com", "analytics.twitter.com",
    "ads.linkedin.com", "snap.licdn.com",
    "ads.yahoo.com", "advertising.yahoo.com",
    "amazon-adsystem.com", "aax.amazon-adsystem.com",
    "adsystem.amazon.com",
    "unityads.unity3d.com", "ads.unity3d.com",
    "config.unityads.unity3d.com",
    "applovin.com", "d.applovin.com", "ms.applovin.com",
    "ironsrc.com", "supersonicads.com",     "vungle.com", "ads.vungle.com",
    "chartboost.com", "ads.chartboost.com",
    "inmobi.com", "ads.inmobi.com",
    "mopub.com", "ads.mopub.com",
    "adcolony.com", "ads.adcolony.com",
    "tapjoy.com", "ads.tapjoy.com",
    "fyber.com", "ads.fyber.com",
    "startapp.com", "ads.startapp.com",
    "admarvel.com", "millennialmedia.com",
    "scorecardresearch.com", "quantserve.com",
    "adsrvr.org", "adnxs.com", "ads.adnxs.com",
    "criteo.com", "ads.criteo.com", "criteo.net",
    "taboola.com", "outbrain.com",
    "mixpanel.com", "api.mixpanel.com",
    "amplitude.com", "api.amplitude.com",
    "segment.io", "api.segment.io", "segment.com",
    "appsflyer.com", "adjust.com", "app.adjust.com",
    "branch.io", "api2.branch.io",
    "kochava.com", "singular.net",
    "bugly.qq.com", "umeng.com", "umengcloud.com",
    "mobclick.com", "cnzz.com", "tongji.baidu.com",
    "hm.baidu.com", "pos.baidu.com", "cpro.baidu.com",
    "mobads.baidu.com", "als.baidu.com",
    "ad.qq.com", "e.qq.com", "gdt.qq.com",
    "mi.gdt.qq.com", "pgdt.gtimg.cn",
    "pangolin-sdk-toutiao.com", "pglstatp-toutiao.com",
    "ad.zijieapi.com", "is.snssdk.com",
    "api-access.pangolin-sdk-toutiao.com",
    "sigmob.cn", "ad.sigmob.cn",
    "ad.kuaishou.com",
    "kwad.com", "adkwai.com",
    "tanx.com", "alimama.com", "mmstat.com",
    "ac.mmstat.com",
    "ads.jd.com", "x.jd.com",
    "sax.sina.com.cn",
        "nex.163.com", "iadmat.nosdn.127.net",
        "cm.bilibili.com", "data.bilibili.com",
    "msg.iqiyi.com", "cupid.iqiyi.com",
    "ad.youku.com", "stat.youku.com",
    "da.mgtv.com",
            "talkingdata.com", "tendcloud.com",
    "growingio.com", "sensorsdata.cn",
    "zhugeio.com", "jiguang.cn", "jpush.cn",
    "getui.com", "igexin.com", "gt.igexin.com",
    "onesignal.com", "pushwoosh.com",
    "hotjar.com", "fullstory.com", "logrocket.com",
        "nr-data.net",     "adform.net", "smartadserver.com",
    "teads.tv", "ads.teads.tv",
    "pubmatic.com", "rubiconproject.com",
    "openx.net", "casalemedia.com",
    "bidswitch.net", "sharethrough.com",
    "yieldmo.com", "indexexchange.com",
    "33across.com", "triplelift.com",
    "gumgum.com", "media.net", "contextweb.com",
    "lijit.com", "sovrn.com", "pulsepoint.com",
    "undertone.com", "undertone.net",
    "zedo.com", "advertising.com", "adserver.com",
    "exoclick.com", "trafficjunky.net",
    "popads.net", "popcash.net", "propellerads.com",
    "adsterra.com", "hilltopads.net",
    "revcontent.com", "mgid.com", "content.ad",
    "adblade.com", "adcash.com", "bidvertiser.com",
    "infolinks.com", "viglink.com", "skimresources.com",
    "sharethis.com", "addthis.com", "sumome.com",
    "onesignal.com", "clevertap.com", "moengage.com",
    "leanplum.com", "urbanairship.com", "airship.com",
    "braze.com", "iterable.com", "customer.io",
            };

#define MAX_EXTRA_RULES 4096
static char *g_extra_rules[MAX_EXTRA_RULES];
static int g_extra_count;
static pthread_mutex_t g_rules_lock = PTHREAD_MUTEX_INITIALIZER;
static void rule_hash_rebuild_locked(void);
static bool g_rule_hash_built;

void apkcontainer_adblock_set_enabled(bool on)
{
    atomic_store(&g_adblock_on, on ? 1 : 0);
    tl_log_line("adblock: enabled=%d blocked=%llu checked=%llu "
                "rules=%d src=0e04bc77", on ? 1 : 0,
                (unsigned long long)atomic_load(&g_adblock_blocked),
                (unsigned long long)atomic_load(&g_adblock_checked),
                apkcontainer_adblock_rule_count());
}

bool apkcontainer_adblock_enabled(void)
{
    return atomic_load(&g_adblock_on) != 0;
}

int apkcontainer_adblock_rule_count(void)
{
    int n = (int)(sizeof(kBuiltinRules) / sizeof(kBuiltinRules[0]));
    pthread_mutex_lock(&g_rules_lock);
    n += g_extra_count;
    pthread_mutex_unlock(&g_rules_lock);
    return n;
}

int apkcontainer_adblock_load_rules(const char *path)
{
    if (!path || !path[0]) return 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char line[512];
    int loaded = 0;
    pthread_mutex_lock(&g_rules_lock);
    while (fgets(line, sizeof(line), f)) {
        char *s = line;
        while (*s && isspace((unsigned char)*s)) s++;
        if (*s == '#' || *s == '\0') continue;
        /* hosts-file shape "0.0.0.0 domain" also accepted */
        char *sp = strpbrk(s, " \t");
        if (sp && (isdigit((unsigned char)*s))) {
            s = sp + 1;
            while (*s && isspace((unsigned char)*s)) s++;
        }
        char *end = s + strlen(s);
        while (end > s && (isspace((unsigned char)end[-1])
                           || end[-1] == '\r')) *--end = '\0';
        if (!*s || !strchr(s, '.')) continue;
        for (char *p = s; *p; p++)
            *p = (char)tolower((unsigned char)*p);
        if (g_extra_count < MAX_EXTRA_RULES) {
            g_extra_rules[g_extra_count++] = strdup(s);
            loaded++;
        }
    }
    rule_hash_rebuild_locked();
    g_rule_hash_built = true;
    pthread_mutex_unlock(&g_rules_lock);
    fclose(f);
    tl_log_line("adblock: rules extra=%d total=%d src=0e04bc77",
                loaded, apkcontainer_adblock_rule_count());
    return loaded;
}

/* w71 perf: rule lookup was a linear scan of ~180 rules
 * per DNS/HTTP host check. Hash set + suffix walk makes
 * it O(labels). Rebuilt when extra rules load. */
#define ADBLOCK_HASH_SIZE 8192
static const char *g_rule_hash[ADBLOCK_HASH_SIZE];
static atomic_ullong g_adblock_check_ns;
static atomic_ullong g_adblock_check_max_ns;

static unsigned rule_hash(const char *s)
{
    unsigned h = 5381;
    while (*s) h = h * 33 + (unsigned char)*s++;
    return h & (ADBLOCK_HASH_SIZE - 1);
}

static void rule_hash_insert(const char *rule)
{
    unsigned i = rule_hash(rule);
    while (g_rule_hash[i]) {
        if (strcmp(g_rule_hash[i], rule) == 0) return;
        i = (i + 1) & (ADBLOCK_HASH_SIZE - 1);
    }
    g_rule_hash[i] = rule;
}

/* Caller holds g_rules_lock (or single-threaded init). */
static void rule_hash_rebuild_locked(void)
{
    memset(g_rule_hash, 0, sizeof(g_rule_hash));
    for (size_t i = 0;
         i < sizeof(kBuiltinRules) / sizeof(kBuiltinRules[0]); i++)
        rule_hash_insert(kBuiltinRules[i]);
    for (int i = 0; i < g_extra_count; i++)
        rule_hash_insert(g_extra_rules[i]);
}

static bool rule_hash_contains(const char *suffix)
{
    unsigned i = rule_hash(suffix);
    while (g_rule_hash[i]) {
        if (strcmp(g_rule_hash[i], suffix) == 0) return true;
        i = (i + 1) & (ADBLOCK_HASH_SIZE - 1);
    }
    return false;
}

bool apkcontainer_adblock_should_block_host(const char *host)
{
    if (!atomic_load(&g_adblock_on)) return false;
    if (!host || !host[0]) return false;
    uint64_t t0 = mach_absolute_time();
    char buf[512];
    size_t n = strlen(host);
    if (n >= sizeof(buf)) return false;
    for (size_t i = 0; i < n; i++)
        buf[i] = (char)tolower((unsigned char)host[i]);
    buf[n] = '\0';
    char *colon = strchr(buf, ':');
    if (colon) *colon = '\0';
    n = strlen(buf);
    if (n && buf[n - 1] == '.') buf[n - 1] = '\0';
    if (!strchr(buf, '.')) return false;
    atomic_fetch_add(&g_adblock_checked, 1);
    bool hit = false;
    pthread_mutex_lock(&g_rules_lock);
    if (!g_rule_hash_built) {
        rule_hash_rebuild_locked();
        g_rule_hash_built = true;
    }
    /* suffix walk: a.b.c, b.c, c */
    for (const char *p = buf; ; p++) {
        if (rule_hash_contains(p)) { hit = true; break; }
        p = strchr(p, '.');
        if (!p) break;
    }
    pthread_mutex_unlock(&g_rules_lock);
    uint64_t dt = mach_absolute_time() - t0;
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    uint64_t ns = dt * tb.numer / tb.denom;
    atomic_fetch_add(&g_adblock_check_ns, ns);
    unsigned long long cur_max =
        atomic_load(&g_adblock_check_max_ns);
    while (ns > cur_max
           && !atomic_compare_exchange_weak(
               &g_adblock_check_max_ns, &cur_max, ns)) {
    }
    if (hit) {
        unsigned long long b =
            atomic_fetch_add(&g_adblock_blocked, 1) + 1;
        tl_log_line("adblock: blocked=%llu checked=%llu host=%s src=0e04bc77",
                    b, (unsigned long long)atomic_load(&g_adblock_checked), buf);
    }
    return hit;
}

uint64_t apkcontainer_adblock_blocked_count(void)
{
    return (uint64_t)atomic_load(&g_adblock_blocked);
}

uint64_t apkcontainer_adblock_checked_count(void)
{
    return (uint64_t)atomic_load(&g_adblock_checked);
}

void apkcontainer_adblock_log_proof(void)
{
    unsigned long long checked =
        atomic_load(&g_adblock_checked);
    unsigned long long avg_us = checked
        ? atomic_load(&g_adblock_check_ns) / checked / 1000 : 0;
    tl_log_line("adblock: enabled=%d blocked=%llu checked=%llu "
                "rules=%d avgUs=%llu maxUs=%llu src=0e04bc77",
                atomic_load(&g_adblock_on) ? 1 : 0,
                (unsigned long long)atomic_load(&g_adblock_blocked),
                checked,
                apkcontainer_adblock_rule_count(),
                avg_us,
                (unsigned long long)
                    atomic_load(&g_adblock_check_max_ns) / 1000);
}

#ifdef ANDROID_GEEK

/* ================= custom time (geek) ================= */
/* mode 0=off 1=fixed(frozen) 3=normal(offset, real
 * speed) 2=speed. Wall clock only; monotonic
 * is the modifier speed clock, separate. */
/* w71 perf: clock paths are the guest's hottest calls
 * (clock_gettime/currentTimeMillis shims). Lock-free:
 * mode 0 = one atomic load, no mutex contention. */
static atomic_int g_time_mode = 0;
static _Atomic int64_t g_time_base_real_ms = 0;
static _Atomic int64_t g_time_base_custom_ms = 0;
static _Atomic double g_time_speed = 1.0;
static _Atomic long long g_time_calls = 0;

static int64_t real_now_ms(void)
{
    struct timeval tv; gettimeofday(&tv, NULL);
    return (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
}
void apkcontainer_time_set(int mode, int64_t fixed_ms,
                           double speed)
{
    int64_t base_r = real_now_ms();
    int64_t base_c = fixed_ms > 0 ? fixed_ms : base_r;
    double sp = speed > 0 ? speed : 1.0;
    atomic_store(&g_time_base_real_ms, base_r);
    atomic_store(&g_time_base_custom_ms, base_c);
    atomic_store(&g_time_speed, sp);
    atomic_store(&g_time_mode, mode);
    tl_log_line("time: mode=%s offset=%lld speed=%.2f src=0e04bc77",
                mode == 1 ? "fixed"
                : mode == 2 ? "speed"
                : mode == 3 ? "normal" : "off",
                (long long)(base_c - base_r), sp);
}
int64_t apkcontainer_time_now_ms(void)
{
    int mode = atomic_load(&g_time_mode);
    int64_t real = real_now_ms();
    if (mode == 0) return real;
    int64_t base_r = atomic_load(&g_time_base_real_ms);
    int64_t base_c = atomic_load(&g_time_base_custom_ms);
    double speed = atomic_load(&g_time_speed);
    long long calls = atomic_fetch_add(&g_time_calls, 1) + 1;
    int64_t out;
    if (mode == 1) {
        out = base_c; /* frozen at the set time */
    } else if (mode == 3) {
        out = base_c + (real - base_r); /* normal flow */
    } else {
        out = base_c
            + (int64_t)((double)(real - base_r) * speed);
    }
    if (calls % 1000 == 1) {
        tl_log_line("time: mode=%s offset=%lld calls=%lld "
                    "src=0e04bc77",
                    mode == 1 ? "fixed"
                    : mode == 2 ? "speed"
                    : mode == 3 ? "normal" : "off",
                    (long long)(out - real), calls);
    }
    return out;
}
/* ================= custom local IP (geek) ================= */
static atomic_int g_ip_on;
static _Atomic uint32_t g_ip_addr_be;
void apkcontainer_ip_set(bool enabled, const char *ipv4)
{
    uint32_t addr = 0;
    bool ok = false;
    if (enabled && ipv4) {
        unsigned a, b, c, d;
        char tail;
        if (sscanf(ipv4, "%u.%u.%u.%u%c",
                   &a, &b, &c, &d, &tail) == 4
            && a <= 255 && b <= 255 && c <= 255 && d <= 255) {
            uint8_t bytes[4] = {(uint8_t)a, (uint8_t)b,
                                (uint8_t)c, (uint8_t)d};
            memcpy(&addr, bytes, 4);
            ok = true;
        }
    }
    atomic_store(&g_ip_addr_be, addr);
    atomic_store(&g_ip_on, ok ? 1 : 0);
    tl_log_line("ip: enabled=%d value=%s src=0e04bc77",
                ok ? 1 : 0, ok ? ipv4 : "-");
}
bool apkcontainer_ip_override(uint32_t *addr_be_out)
{
    if (!atomic_load(&g_ip_on)) return false;
    if (addr_be_out)
        *addr_be_out = atomic_load(&g_ip_addr_be);
    return true;
}

/* ================= speed clock ================= */

static _Atomic double g_speed = 1.0;
static _Atomic int64_t g_speed_anchor_real_ns;
static _Atomic int64_t g_speed_anchor_scaled_ns;

static int64_t real_monotonic_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000ll + ts.tv_nsec;
}

int64_t apkcontainer_mod_monotonic_ns(void)
{
    double speed = atomic_load(&g_speed);
    int64_t now = real_monotonic_ns();
    if (speed == 1.0) return now;
    int64_t anchor_real = atomic_load(&g_speed_anchor_real_ns);
    int64_t anchor_scaled =
        atomic_load(&g_speed_anchor_scaled_ns);
    if (anchor_real == 0) return now;
    return anchor_scaled
        + (int64_t)((double)(now - anchor_real) * speed);
}

void apkcontainer_mod_set_speed(double factor)
{
    if (factor < 0.25) factor = 0.25;
    if (factor > 8.0) factor = 8.0;
    int64_t scaled_now = apkcontainer_mod_monotonic_ns();
    atomic_store(&g_speed_anchor_real_ns,
                 real_monotonic_ns());
    atomic_store(&g_speed_anchor_scaled_ns, scaled_now);
    atomic_store(&g_speed, factor);
    tl_log_line("mod: speed=%.2f src=0e04bc77", factor);
}

double apkcontainer_mod_speed(void)
{
    return atomic_load(&g_speed);
}

double apkcontainer_mod_speed_factor(void)
{
    return apkcontainer_mod_speed();
}

/* ================= memory scan/write ================= */

#define MOD_MAX_HITS 100000
#define MOD_MAX_SNAPSHOT 2000000
#define MOD_MAX_SCAN_BYTES (2ull << 30)

typedef struct {
    uint64_t addr;
    uint64_t bits;
} mod_hit;

static mod_hit *g_hits;
static int g_hit_count;
static int g_hit_cap;
static int g_scan_type = -1;
static atomic_ullong g_write_ok;
static atomic_ullong g_write_fail;
static pthread_mutex_t g_mod_lock = PTHREAD_MUTEX_INITIALIZER;

static int type_size(int type)
{
    return (type == APK_MOD_DWORD || type == APK_MOD_FLOAT)
        ? 4 : 8;
}

static bool ensure_hits(int cap)
{
    if (g_hit_cap >= cap) return true;
    mod_hit *p = realloc(g_hits, (size_t)cap * sizeof(mod_hit));
    if (!p) return false;
    g_hits = p;
    g_hit_cap = cap;
    return true;
}

int apkcontainer_mod_attach(uint64_t *writable_bytes_out)
{
    vm_address_t addr = 0;
    int regions = 0;
    uint64_t writable = 0;
    for (;;) {
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(
            mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64,
            (vm_region_info_t)&info, &count, &obj);
        if (kr != KERN_SUCCESS) break;
        if (obj != MACH_PORT_NULL)
            mach_port_deallocate(mach_task_self(), obj);
        if ((info.protection & VM_PROT_WRITE)
            && (info.protection & VM_PROT_READ)) {
            regions++;
            writable += size;
        }
        addr += size;
        if (addr == 0) break;
    }
    if (writable_bytes_out) *writable_bytes_out = writable;
    tl_log_line("mod: attach=%d pid=%d regions=%d writableMB=%llu "
                "src=0e04bc77", regions > 0 ? 1 : 0, (int)getpid(),
                regions,
                (unsigned long long)(writable >> 20));
    return regions > 0 ? regions : -1;
}

static bool read_bits(uint64_t addr, int size, uint64_t *out)
{
    vm_size_t got = 0;
    uint64_t v = 0;
    kern_return_t kr = vm_read_overwrite(
        mach_task_self(), (vm_address_t)addr, (vm_size_t)size,
        (vm_address_t)&v, &got);
    if (kr != KERN_SUCCESS || got != (vm_size_t)size)
        return false;
    *out = (size == 4) ? (v & 0xffffffffull) : v;
    return true;
}

bool apkcontainer_mod_read(uint64_t addr, int size,
                           uint64_t *bits_out)
{
    if (size != 4 && size != 8) return false;
    return read_bits(addr, size, bits_out);
}

static bool mod_write_impl(uint64_t addr, int size,
                           uint64_t bits, bool quiet)
{
    bool ok = false;
    if (quiet && (size == 4 || size == 8)) {
        /* Freeze tick: value already held = no vm_protect
         * syscall, no write. */
        uint64_t cur = 0;
        if (read_bits(addr, size, &cur)
            && cur == (size == 4
                           ? (bits & 0xffffffffull) : bits))
            ok = true;
    }
    if (!ok && (size == 4 || size == 8)) {
        /* Own process: direct write when the page is
         * writable; vm_protect attempt for read-only
         * pages, restored after. Any failure is counted
         * and reported, never a crash. */
        vm_address_t page = (vm_address_t)(addr & ~0x3fffull);
        kern_return_t kr = vm_protect(
            mach_task_self(), page, 0x4000, false,
            VM_PROT_READ | VM_PROT_WRITE);
        if (kr == KERN_SUCCESS) {
            memcpy((void *)(uintptr_t)addr, &bits, (size_t)size);
            uint64_t back = 0;
            ok = read_bits(addr, size, &back)
                && back == (size == 4
                                ? (bits & 0xffffffffull) : bits);
        }
    }
    if (ok) atomic_fetch_add(&g_write_ok, 1);
    else atomic_fetch_add(&g_write_fail, 1);
    if (!quiet)
        tl_log_line("mod: write=%s addr=0x%llx size=%d ok=%llu "
                    "fail=%llu src=0e04bc77", ok ? "ok" : "fail",
                    (unsigned long long)addr, size,
                    (unsigned long long)atomic_load(&g_write_ok),
                    (unsigned long long)atomic_load(&g_write_fail));
    return ok;
}

bool apkcontainer_mod_write(uint64_t addr, int size,
                            uint64_t bits)
{
    return mod_write_impl(addr, size, bits, false);
}

bool apkcontainer_mod_write_quiet(uint64_t addr, int size,
                                  uint64_t bits)
{
    return mod_write_impl(addr, size, bits, true);
}

void apkcontainer_mod_note_freeze(int entries, int writes,
                                  int fails)
{
    tl_log_line("mod: freeze=%d writes=%d fails=%d src=0e04bc77",
                entries, writes, fails);
}

uint64_t apkcontainer_mod_write_ok_count(void)
{
    return (uint64_t)atomic_load(&g_write_ok);
}

uint64_t apkcontainer_mod_write_fail_count(void)
{
    return (uint64_t)atomic_load(&g_write_fail);
}

static double bits_as_double(int type, uint64_t bits)
{
    if (type == APK_MOD_FLOAT) {
        uint32_t u = (uint32_t)bits;
        float f;
        memcpy(&f, &u, 4);
        return (double)f;
    }
    if (type == APK_MOD_DOUBLE) {
        double d;
        memcpy(&d, &bits, 8);
        return d;
    }
    if (type == APK_MOD_DWORD)
        return (double)(int32_t)(uint32_t)bits;
    return (double)(int64_t)bits;
}

static bool value_matches(int type, uint64_t bits,
                          uint64_t target)
{
    if (type == APK_MOD_FLOAT) {
        double a = bits_as_double(type, bits);
        double b = bits_as_double(type, target);
        double diff = a - b;
        if (diff < 0) diff = -diff;
        return diff < 0.0001;
    }
    if (type == APK_MOD_DOUBLE) {
        double a = bits_as_double(type, bits);
        double b = bits_as_double(type, target);
        double diff = a - b;
        if (diff < 0) diff = -diff;
        return diff < 0.000001;
    }
    if (type == APK_MOD_DWORD)
        return (uint32_t)bits == (uint32_t)target;
    return bits == target;
}

int apkcontainer_mod_scan(int type, int mode,
                          uint64_t value_bits,
                          int *truncated_out)
{
    if (truncated_out) *truncated_out = 0;
    if (type < 0 || type > 3) return -1;
    int size = type_size(type);
    pthread_mutex_lock(&g_mod_lock);

    if (mode == APK_MOD_CHANGED || mode == APK_MOD_UNCHANGED
        || mode == APK_MOD_INCREASED || mode == APK_MOD_DECREASED
        || mode == APK_MOD_EXACT_AGAIN) {
        if (g_scan_type != type || g_hit_count == 0) {
            pthread_mutex_unlock(&g_mod_lock);
            tl_log_line("mod: scanHits=0 refine=1 reason=no-prev "
                        "src=0e04bc77");
            return 0;
        }
        int kept = 0;
        for (int i = 0; i < g_hit_count; i++) {
            if (i > 0 && (i & 4095) == 0) usleep(1000);
            uint64_t cur = 0;
            if (!read_bits(g_hits[i].addr, size, &cur))
                continue;
            double before = bits_as_double(type, g_hits[i].bits);
            double now = bits_as_double(type, cur);
            bool keep = false;
            switch (mode) {
            case APK_MOD_CHANGED: keep = now != before; break;
            case APK_MOD_UNCHANGED: keep = now == before; break;
            case APK_MOD_INCREASED: keep = now > before; break;
            case APK_MOD_DECREASED: keep = now < before; break;
            case APK_MOD_EXACT_AGAIN:
                keep = value_matches(type, cur, value_bits);
                break;
            }
            if (keep) {
                g_hits[kept].addr = g_hits[i].addr;
                g_hits[kept].bits = cur;
                kept++;
            }
        }
        g_hit_count = kept;
        tl_log_line("mod: scanHits=%d refine=%d type=%d src=0e04bc77",
                    kept, mode, type);
        pthread_mutex_unlock(&g_mod_lock);
        return kept;
    }

    /* First scan over writable regions, chunked with a
     * byte cap and hit cap; yields between regions so the
     * guest main thread is not starved by one long pass
     * (the caller also runs this off the main thread). */
    int cap = (mode == APK_MOD_UNKNOWN)
        ? MOD_MAX_SNAPSHOT : MOD_MAX_HITS;
    if (!ensure_hits(cap)) {
        pthread_mutex_unlock(&g_mod_lock);
        return -1;
    }
    g_hit_count = 0;
    g_scan_type = type;
    uint64_t scanned = 0;
    int truncated = 0;
    vm_address_t addr = 0;
    for (;;) {
        vm_size_t rsize = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(
            mach_task_self(), &addr, &rsize,
            VM_REGION_BASIC_INFO_64,
            (vm_region_info_t)&info, &count, &obj);
        if (kr != KERN_SUCCESS) break;
        if (obj != MACH_PORT_NULL)
            mach_port_deallocate(mach_task_self(), obj);
        bool writable = (info.protection & VM_PROT_WRITE)
            && (info.protection & VM_PROT_READ);
        /* Skip our own result buffer region. */
        uintptr_t buf = (uintptr_t)g_hits;
        if (writable && buf >= addr && buf < addr + rsize)
            writable = false;
        if (writable) {
            if (scanned + rsize > MOD_MAX_SCAN_BYTES) {
                truncated = 1;
                break;
            }
            scanned += rsize;
            const uint8_t *base = (const uint8_t *)(uintptr_t)addr;
            /* w71 perf: cap scan duty cycle ~50% in 4 MiB
             * slices (sleep ~= slice work, max 8 ms) so a
             * search cannot starve guest frames. */
            uint64_t slice_t0 = mach_absolute_time();
            for (uint64_t off = 0; off + (uint64_t)size <= rsize;
                 off += (uint64_t)size) {
                if ((off & 0x3fffffull) == 0 && off > 0) {
                    static mach_timebase_info_data_t tb;
                    if (!tb.denom) mach_timebase_info(&tb);
                    uint64_t work_ns =
                        (mach_absolute_time() - slice_t0)
                        * tb.numer / tb.denom;
                    uint64_t nap_us = work_ns / 1000;
                    if (nap_us > 8000) nap_us = 8000;
                    if (nap_us) usleep((useconds_t)nap_us);
                    slice_t0 = mach_absolute_time();
                }
                uint64_t bits = 0;
                memcpy(&bits, base + off, (size_t)size);
                bool hit = (mode == APK_MOD_UNKNOWN)
                    || value_matches(type, bits, value_bits);
                if (!hit) continue;
                if (g_hit_count >= cap) {
                    truncated = 1;
                    break;
                }
                g_hits[g_hit_count].addr = addr + off;
                g_hits[g_hit_count].bits = bits;
                g_hit_count++;
            }
            if (truncated) break;
            usleep(1000); /* slice yield between regions */
        }
        addr += rsize;
        if (addr == 0) break;
    }
    if (truncated_out) *truncated_out = truncated;
    tl_log_line("mod: scanHits=%d type=%d mode=%d scannedMB=%llu "
                "truncated=%d src=0e04bc77", g_hit_count, type, mode,
                (unsigned long long)(scanned >> 20), truncated);
    int n = g_hit_count;
    pthread_mutex_unlock(&g_mod_lock);
    return n;
}

int apkcontainer_mod_result_count(void)
{
    pthread_mutex_lock(&g_mod_lock);
    int n = g_hit_count;
    pthread_mutex_unlock(&g_mod_lock);
    return n;
}

bool apkcontainer_mod_result_at(int i, uint64_t *addr_out,
                                uint64_t *last_bits_out,
                                uint64_t *current_bits_out)
{
    pthread_mutex_lock(&g_mod_lock);
    if (i < 0 || i >= g_hit_count) {
        pthread_mutex_unlock(&g_mod_lock);
        return false;
    }
    uint64_t addr = g_hits[i].addr;
    uint64_t last = g_hits[i].bits;
    int size = type_size(g_scan_type < 0 ? 0 : g_scan_type);
    pthread_mutex_unlock(&g_mod_lock);
    uint64_t cur = 0;
    read_bits(addr, size, &cur);
    if (addr_out) *addr_out = addr;
    if (last_bits_out) *last_bits_out = last;
    if (current_bits_out) *current_bits_out = cur;
    return true;
}

void apkcontainer_mod_clear_results(void)
{
    pthread_mutex_lock(&g_mod_lock);
    g_hit_count = 0;
    g_scan_type = -1;
    pthread_mutex_unlock(&g_mod_lock);
}

#else
/* 纯净版：修改器/自定义时间/IP 不编译，只留空桩。 */
void apkcontainer_ip_set(bool enabled, const char *ipv4)
{ (void)enabled; (void)ipv4; }
bool apkcontainer_ip_override(uint32_t *addr_be_out)
{ (void)addr_be_out; return false; }
void apkcontainer_time_set(int mode, int64_t fixed_ms,
                           double speed)
{ (void)mode; (void)fixed_ms; (void)speed; }
int64_t apkcontainer_time_now_ms(void)
{ struct timeval tv; gettimeofday(&tv, NULL);
  return (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000; }
void apkcontainer_mod_set_speed(double factor) { (void)factor; }
double apkcontainer_mod_speed(void) { return 1.0; }
double apkcontainer_mod_speed_factor(void) { return 1.0; }
int64_t apkcontainer_mod_monotonic_ns(void)
{ struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000000ll + ts.tv_nsec; }
int apkcontainer_mod_attach(uint64_t *writable_bytes_out)
{ if (writable_bytes_out) *writable_bytes_out = 0; return 0; }
void apkcontainer_mod_note_freeze(int entries, int writes,
                                  int fails)
{ (void)entries; (void)writes; (void)fails; }
int apkcontainer_mod_scan(int type, int mode, uint64_t bits,
                          int *truncated_out)
{ (void)type; (void)mode; (void)bits;
  if (truncated_out) *truncated_out = 0; return 0; }
int apkcontainer_mod_result_count(void) { return 0; }
bool apkcontainer_mod_result_at(int index, uint64_t *addr_out,
                               uint64_t *last_bits_out,
                               uint64_t *current_bits_out)
{ (void)index; (void)addr_out; (void)last_bits_out;
  (void)current_bits_out; return false; }
void apkcontainer_mod_clear_results(void) {}
bool apkcontainer_mod_read(uint64_t addr, int size,
                          uint64_t *bits_out)
{ (void)addr; (void)size; (void)bits_out; return false; }
bool apkcontainer_mod_write(uint64_t addr, int size,
                           uint64_t bits)
{ (void)addr; (void)size; (void)bits; return false; }
bool apkcontainer_mod_write_quiet(uint64_t addr, int size,
                                 uint64_t bits)
{ (void)addr; (void)size; (void)bits; return false; }
uint64_t apkcontainer_mod_write_ok_count(void) { return 0; }
uint64_t apkcontainer_mod_write_fail_count(void) { return 0; }
#endif
