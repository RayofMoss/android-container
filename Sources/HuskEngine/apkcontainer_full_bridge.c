/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_full_bridge.c — husk.Full natives (w71).
 * Guest Java calls call(op, json) -> json; counters prove the
 * guest side exercised each op family, template proof line
 * proves the host side delivered. Registry is the single
 * source verification compares against Full.java.
 */
#include "apkcontainer_full.h"
#include "husk-tl-dvm-internal.h"
#include "husk-tl-jni.h"
#include "husk-tl-permissions.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void tl_log_line(const char *fmt, ...);

static atomic_ulong g_calls, g_ok, g_fail;
static atomic_ulong g_cal, g_speech, g_bio, g_media, g_cam;
static atomic_ulong g_rec, g_share, g_doc, g_clip, g_notif;
static atomic_ulong g_btsrv, g_input, g_status;

static jvalue L(void *p) { jvalue v; v.j = 0; v.l = p; return v; }
static jvalue I(int32_t i) { jvalue v; v.j = (uint32_t)i; return v; }
#define NAT(fn) static bool fn(jobj *self, const jvalue *a, jvalue *ret)
static const char *S(jobj *o) { const char *s = tl_jni_string(o); return s ? s : ""; }

static void bump_for(const char *op)
{
    if (!strncmp(op, "calendar", 8)) atomic_fetch_add(&g_cal, 1);
    else if (!strncmp(op, "speech", 6)) atomic_fetch_add(&g_speech, 1);
    else if (!strcmp(op, "biometric")) atomic_fetch_add(&g_bio, 1);
    else if (!strncmp(op, "media", 5)) atomic_fetch_add(&g_media, 1);
    else if (!strncmp(op, "cam", 3)) atomic_fetch_add(&g_cam, 1);
    else if (!strncmp(op, "record", 6) || !strcmp(op, "videoCapture"))
        atomic_fetch_add(&g_rec, 1);
    else if (!strcmp(op, "share")) atomic_fetch_add(&g_share, 1);
    else if (!strcmp(op, "createDoc")) atomic_fetch_add(&g_doc, 1);
    else if (!strncmp(op, "clipboard", 9)) atomic_fetch_add(&g_clip, 1);
    else if (!strcmp(op, "notifyActions")) atomic_fetch_add(&g_notif, 1);
    else if (!strncmp(op, "btServer", 8) || !strcmp(op, "advDropped"))
        atomic_fetch_add(&g_btsrv, 1);
    else if (!strcmp(op, "gamepadStatus")) atomic_fetch_add(&g_input, 1);
    else if (!strcmp(op, "status") || !strcmp(op, "request")
             || !strcmp(op, "localNetProbe"))
        atomic_fetch_add(&g_status, 1);
}

NAT(F_call)
{
    (void)self;
    const char *op = S(a[0].l);
    const char *arg = S(a[1].l);
    atomic_fetch_add(&g_calls, 1);
    bump_for(op);
    if (!&apkcontainer_full_call) {
        atomic_fetch_add(&g_fail, 1);
        *ret = L(dvm_new_string_utf8("{\"ok\":0,\"error\":\"no-template\"}"));
        return true;
    }
    int cap = 4 << 20;
    char *buf = malloc(cap);
    if (!buf) { *ret = L(dvm_new_string_utf8("{\"ok\":0}")); return true; }
    buf[0] = 0;
    int n = apkcontainer_full_call(op, arg, buf, cap);
    if (n < 0) {
        atomic_fetch_add(&g_fail, 1);
        tl_log_line("full-guest-native: op=%s failed src=0a894934", op);
        *ret = L(dvm_new_string_utf8("{\"ok\":0,\"error\":\"call-failed\"}"));
    } else {
        atomic_fetch_add(&g_ok, 1);
        *ret = L(dvm_new_string_utf8(buf));
    }
    free(buf);
    return true;
}

NAT(F_logProof)
{
    (void)self; (void)a;
    tl_log_line("full-guest-native: mask=%u calls=%lu ok=%lu fail=%lu "
                "cal=%lu speech=%lu bio=%lu media=%lu cam=%lu rec=%lu "
                "share=%lu doc=%lu clip=%lu notifAct=%lu btSrv=%lu "
                "input=%lu status=%lu src=0a894934",
                tl_permissions_get(),
                atomic_load(&g_calls), atomic_load(&g_ok),
                atomic_load(&g_fail), atomic_load(&g_cal),
                atomic_load(&g_speech), atomic_load(&g_bio),
                atomic_load(&g_media), atomic_load(&g_cam),
                atomic_load(&g_rec), atomic_load(&g_share),
                atomic_load(&g_doc), atomic_load(&g_clip),
                atomic_load(&g_notif), atomic_load(&g_btsrv),
                atomic_load(&g_input), atomic_load(&g_status));
    *ret = I(0);
    return true;
}

static const struct { const char *name, *sig; dvm_native_fn fn; } k_full[] = {
    { "call", "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;", F_call },
    { "logProof", "()V", F_logProof },
    { NULL, NULL, NULL },
};

dvm_native_fn tl_full_native(const char *name, const char *sig)
{
    for (int i = 0; k_full[i].name; i++)
        if (!strcmp(k_full[i].name, name) && !strcmp(k_full[i].sig, sig))
            return k_full[i].fn;
    return NULL;
}
