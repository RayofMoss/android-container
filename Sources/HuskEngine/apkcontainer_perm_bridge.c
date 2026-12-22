/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_perm_bridge.c — W51: husk.Permissions natives.
 * Overlay Java (Activity/ContextImpl/LocationManager/
 * NotificationManager/AudioRecord/AppRunner shadows) calls
 * these; they gate on the switch mask and forward to the
 * template's iOS implementations (weak, NULL in the plugin).
 * Registry below is the single source check-native-registry
 * style verification compares against Permissions.java.
 */
#include "apkcontainer_perm.h"
#include "husk-tl-dvm-internal.h"
#include "husk-tl-jni.h"
#include "husk-tl-permissions.h"

#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

void tl_log_line(const char *fmt, ...);

static atomic_ulong g_check, g_req, g_grant, g_deny;
static atomic_ulong g_loc, g_notif, g_photo, g_pick;

static jvalue L(void *p) { jvalue v; v.j = 0; v.l = p; return v; }
static jvalue I(int32_t i) { jvalue v; v.j = (uint32_t)i; return v; }
static jvalue J(int64_t j) { jvalue v; v.j = j; return v; }
#define NAT(fn) static bool fn(jobj *self, const jvalue *a, jvalue *ret)
static const char *S(jobj *o) { const char *s = tl_jni_string(o); return s ? s : ""; }

NAT(P_mask) { (void)self; (void)a; *ret = I((int32_t)tl_permissions_get()); return true; }

NAT(P_check)
{
    (void)self;
    int r = tl_perm_check_android(S(a[0].l));
    atomic_fetch_add(&g_check, 1);
    *ret = I(r);
    return true;
}

NAT(P_requestOne)
{
    (void)self;
    int r = tl_perm_request_android(S(a[0].l));
    atomic_fetch_add(&g_req, 1);
    atomic_fetch_add(r == 0 ? &g_grant : &g_deny, 1);
    *ret = I(r);
    return true;
}

/* iOS status for an Android name (-1 unknown kind). */
NAT(P_status)
{
    (void)self;
    unsigned bit; int kind;
    tl_perm_for_android(S(a[0].l), &bit, &kind);
    if (kind < 0 || !&apkcontainer_perm_status) { *ret = I(-1); return true; }
    *ret = I(apkcontainer_perm_status(kind));
    return true;
}

NAT(P_location)
{
    (void)self; (void)a;
    if (!tl_perm_location() || !&apkcontainer_perm_location) {
        *ret = L(NULL); return true;
    }
    double out[7] = {0};
    if (!apkcontainer_perm_location(out)) { *ret = L(NULL); return true; }
    jobj *arr = tl_jni_new_prim_array('D', 7);
    arr->refs = 1u << 30;
    memcpy(arr->arr.data, out, sizeof(out));
    atomic_fetch_add(&g_loc, 1);
    *ret = L(arr);
    return true;
}

NAT(P_notify)
{
    (void)self;
    if (!tl_perm_notif()) { *ret = I(0); return true; }
    /* A notify with no grant yet asks once (Android 13+ apps
     * usually request first; this covers those that do not). */
    if (tl_perm_check_android("android.permission.POST_NOTIFICATIONS") != 0
        && tl_perm_request_android("android.permission.POST_NOTIFICATIONS") != 0) {
        *ret = I(0); return true;
    }
    int ok = &apkcontainer_perm_notify
        ? apkcontainer_perm_notify(S(a[0].l), S(a[1].l), S(a[2].l)) : 0;
    if (ok) atomic_fetch_add(&g_notif, 1);
    tl_log_line("perm: notify id=%s posted=%d title=%.60s",
                S(a[0].l), ok, S(a[1].l));
    *ret = I(ok);
    return true;
}

NAT(P_cancelNotify)
{
    (void)self;
    if (&apkcontainer_perm_cancel)
        apkcontainer_perm_cancel(S(a[0].l), a[1].i);
    *ret = I(0);
    return true;
}

NAT(P_micStart)
{
    (void)self;
    if (!tl_perm_mic()) { *ret = I(0); return true; }
    if (tl_perm_check_android("android.permission.RECORD_AUDIO") != 0
        && tl_perm_request_android("android.permission.RECORD_AUDIO") != 0) {
        *ret = I(0); return true;
    }
    int ok = &apkcontainer_perm_mic_start
        ? apkcontainer_perm_mic_start(a[0].i, a[1].i) : 0;
    tl_log_line("perm: mic start rate=%d ch=%d ok=%d", a[0].i, a[1].i, ok);
    *ret = I(ok);
    return true;
}

NAT(P_micRead)
{
    (void)self;
    jobj *arr = a[0].l;
    int off = a[1].i, n = a[2].i;
    if (!arr || arr->kind != TL_K_PRIM_ARRAY || off < 0 || n <= 0
        || (uint32_t)(off + n) > arr->arr.len || !&apkcontainer_perm_mic_read) {
        *ret = I(0); return true;
    }
    int got = apkcontainer_perm_mic_read(
        (unsigned char *)arr->arr.data + off, n);
    *ret = I(got);
    return true;
}

NAT(P_micStop)
{
    (void)self; (void)a;
    if (&apkcontainer_perm_mic_stop) apkcontainer_perm_mic_stop();
    *ret = I(0);
    return true;
}

NAT(P_micSamples)
{
    (void)self; (void)a;
    *ret = J(&apkcontainer_perm_mic_samples
                 ? apkcontainer_perm_mic_samples() : 0);
    return true;
}

/* kind 0 camera (switch camera), 1 pick (switch photos).
 * Returns delivered file path or "" (canceled/denied). */
NAT(P_capture)
{
    (void)self;
    int kind = a[0].i;
    const char *out = S(a[1].l);
    if (kind == 0 && !tl_perm_camera()) { *ret = L(dvm_new_string_utf8("")); return true; }
    if (kind == 1 && !tl_perm_photos()) { *ret = L(dvm_new_string_utf8("")); return true; }
    char result[1024] = "";
    int ok = &apkcontainer_perm_capture
        ? apkcontainer_perm_capture(kind, out, result, sizeof(result)) : 0;
    if (ok) atomic_fetch_add(kind == 0 ? &g_photo : &g_pick, 1);
    tl_log_line("perm: capture kind=%s delivered=%d path=%s",
                kind == 0 ? "camera" : "pick", ok, result);
    *ret = L(dvm_new_string_utf8(ok ? result : ""));
    return true;
}

NAT(P_logProof)
{
    (void)self; (void)a;
    if (&apkcontainer_perm_log_proof) apkcontainer_perm_log_proof();
    tl_log_line("perm-guest: mask=%u check=%lu req=%lu grant=%lu deny=%lu "
                "locFix=%lu notifPosted=%lu photo=%lu pick=%lu src=overlay-0a894934",
                tl_permissions_get(),
                atomic_load(&g_check), atomic_load(&g_req),
                atomic_load(&g_grant), atomic_load(&g_deny),
                atomic_load(&g_loc), atomic_load(&g_notif),
                atomic_load(&g_photo), atomic_load(&g_pick));
    *ret = I(0);
    return true;
}

static const struct { const char *name, *sig; dvm_native_fn fn; } k_perm[] = {
    { "mask", "()I", P_mask },
    { "check", "(Ljava/lang/String;)I", P_check },
    { "requestOne", "(Ljava/lang/String;)I", P_requestOne },
    { "status", "(Ljava/lang/String;)I", P_status },
    { "location", "()[D", P_location },
    { "notify", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)I", P_notify },
    { "cancelNotify", "(Ljava/lang/String;I)V", P_cancelNotify },
    { "micStart", "(II)I", P_micStart },
    { "micRead", "([BII)I", P_micRead },
    { "micStop", "()V", P_micStop },
    { "micSamples", "()J", P_micSamples },
    { "capture", "(ILjava/lang/String;)Ljava/lang/String;", P_capture },
    { "logProof", "()V", P_logProof },
    { NULL, NULL, NULL },
};

dvm_native_fn tl_perm_native(const char *name, const char *sig)
{
    for (int i = 0; k_perm[i].name; i++)
        if (!strcmp(k_perm[i].name, name) && !strcmp(k_perm[i].sig, sig))
            return k_perm[i].fn;
    return NULL;
}
