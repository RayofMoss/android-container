/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_contacts_bridge.c — W53: husk.Contacts natives.
 * Overlay ContentResolver shadow routes com.android.contacts
 * queries here via husk.Contacts; natives gate on the contacts
 * switch bit (mask 512, default OFF) and forward to the
 * template Contacts hub (weak, NULL in the plugin). Switch
 * off: fetch returns "" and the template is never called, so
 * no iOS authorization prompt fires.
 */
#include "apkcontainer_contacts.h"
#include "husk-tl-dvm-internal.h"
#include "husk-tl-jni.h"
#include "husk-tl-permissions.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void tl_log_line(const char *fmt, ...);

static atomic_ulong g_fetch, g_save, g_delete;
static atomic_int g_off_logged;

static jvalue L(void *p) { jvalue v; v.j = 0; v.l = p; return v; }
static jvalue I(int32_t i) { jvalue v; v.j = (uint32_t)i; return v; }
#define NAT(fn) static bool fn(jobj *self, const jvalue *a, jvalue *ret)
static const char *S(jobj *o) { const char *s = tl_jni_string(o); return s ? s : ""; }

static bool ct_on(void)
{
    if (tl_perm_contacts()) return true;
    if (!atomic_exchange(&g_off_logged, 1))
        tl_log_line("contacts: switch off (default), blocked mask=%u src=0a894934",
                    tl_permissions_get());
    return false;
}

NAT(C_fetch)
{
    (void)self; (void)a;
    if (!ct_on() || !&apkcontainer_contacts_fetch) {
        *ret = L(dvm_new_string_utf8(""));
        return true;
    }
    int cap = 8 << 20;
    char *buf = malloc(cap);
    if (!buf) { *ret = L(dvm_new_string_utf8("")); return true; }
    buf[0] = 0;
    int n = apkcontainer_contacts_fetch(buf, cap);
    atomic_fetch_add(&g_fetch, 1);
    tl_log_line("contacts: fetch bytes=%d src=0a894934", n);
    *ret = L(dvm_new_string_utf8(n < 0 ? "" : buf));
    free(buf);
    return true;
}

NAT(C_groups)
{
    (void)self; (void)a;
    if (!ct_on() || !&apkcontainer_contacts_groups) {
        *ret = L(dvm_new_string_utf8("[]"));
        return true;
    }
    char buf[65536] = "";
    apkcontainer_contacts_groups(buf, sizeof(buf));
    *ret = L(dvm_new_string_utf8(buf));
    return true;
}

NAT(C_save)
{
    (void)self;
    if (!ct_on() || !&apkcontainer_contacts_save) { *ret = I(-1); return true; }
    int id = apkcontainer_contacts_save(S(a[0].l));
    if (id > 0) atomic_fetch_add(&g_save, 1);
    tl_log_line("contacts: save id=%d src=0a894934", id);
    *ret = I(id);
    return true;
}

NAT(C_delete)
{
    (void)self;
    if (!ct_on() || !&apkcontainer_contacts_delete) { *ret = I(0); return true; }
    int ok = apkcontainer_contacts_delete(a[0].i);
    if (ok) atomic_fetch_add(&g_delete, 1);
    *ret = I(ok);
    return true;
}

NAT(C_logProof)
{
    (void)self; (void)a;
    tl_log_line("contacts-guest-native: mask=%u fetch=%lu save=%lu "
                "delete=%lu src=0a894934",
                tl_permissions_get(),
                atomic_load(&g_fetch), atomic_load(&g_save),
                atomic_load(&g_delete));
    *ret = I(0);
    return true;
}

static const struct { const char *name, *sig; dvm_native_fn fn; } k_ct[] = {
    { "fetch", "()Ljava/lang/String;", C_fetch },
    { "groups", "()Ljava/lang/String;", C_groups },
    { "save", "(Ljava/lang/String;)I", C_save },
    { "delete", "(I)I", C_delete },
    { "logProof", "()V", C_logProof },
    { NULL, NULL, NULL },
};

dvm_native_fn tl_contacts_native(const char *name, const char *sig)
{
    for (int i = 0; k_ct[i].name; i++)
        if (!strcmp(k_ct[i].name, name) && !strcmp(k_ct[i].sig, sig))
            return k_ct[i].fn;
    return NULL;
}
