/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_bt_bridge.c — W53: husk.Bluetooth natives.
 * Overlay shadows (BluetoothAdapter/Device/Gatt/Manager,
 * le/BluetoothLeScanner/Advertiser, ScanResult/Record) call
 * here via husk.Bluetooth; natives gate on the bluetooth
 * switch bit (mask 256) and forward to the template's
 * CoreBluetooth hub (weak, NULL in the plugin).
 * Registry below is compared character-exact against
 * husk/Bluetooth.java by the W53 verify scripts.
 */
#include "apkcontainer_bt.h"
#include "husk-tl-dvm-internal.h"
#include "husk-tl-jni.h"
#include "husk-tl-permissions.h"

#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

void tl_log_line(const char *fmt, ...);

static atomic_ulong g_scan, g_conn, g_gatt, g_poll_events;
static atomic_int g_off_logged;

static jvalue L(void *p) { jvalue v; v.j = 0; v.l = p; return v; }
static jvalue I(int32_t i) { jvalue v; v.j = (uint32_t)i; return v; }
#define NAT(fn) static bool fn(jobj *self, const jvalue *a, jvalue *ret)
static const char *S(jobj *o) { const char *s = tl_jni_string(o); return s ? s : ""; }

static bool bt_on(void)
{
    if (tl_perm_bluetooth()) return true;
    if (!atomic_exchange(&g_off_logged, 1))
        tl_log_line("bt: bluetooth switch off, BLE blocked mask=%u src=0a894934",
                    tl_permissions_get());
    return false;
}

NAT(B_state)
{
    (void)self; (void)a;
    if (!bt_on()) { *ret = I(3); return true; } /* unauthorized */
    *ret = I(&apkcontainer_bt_state ? apkcontainer_bt_state() : 2);
    return true;
}

NAT(B_ensure)
{
    (void)self; (void)a;
    if (!bt_on()) { *ret = I(3); return true; }
    *ret = I(&apkcontainer_bt_ensure ? apkcontainer_bt_ensure() : 2);
    return true;
}

NAT(B_startScan)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_start_scan) { *ret = I(0); return true; }
    int ok = apkcontainer_bt_start_scan(S(a[0].l), a[1].i);
    if (ok) atomic_fetch_add(&g_scan, 1);
    tl_log_line("bt: startScan services=%s dup=%d ok=%d src=0a894934",
                S(a[0].l), a[1].i, ok);
    *ret = I(ok);
    return true;
}

NAT(B_stopScan)
{
    (void)self; (void)a;
    *ret = I(&apkcontainer_bt_stop_scan ? apkcontainer_bt_stop_scan() : 0);
    return true;
}

NAT(B_poll)
{
    (void)self; (void)a;
    char buf[8192] = "";
    int ok = &apkcontainer_bt_poll
        ? apkcontainer_bt_poll(buf, sizeof(buf)) : 0;
    if (ok) atomic_fetch_add(&g_poll_events, 1);
    *ret = L(dvm_new_string_utf8(ok ? buf : ""));
    return true;
}

NAT(B_connect)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_connect) { *ret = I(0); return true; }
    int ok = apkcontainer_bt_connect(S(a[0].l), a[1].i);
    if (ok) atomic_fetch_add(&g_conn, 1);
    tl_log_line("bt: connect addr=%s auto=%d ok=%d src=0a894934",
                S(a[0].l), a[1].i, ok);
    *ret = I(ok);
    return true;
}

NAT(B_disconnect)
{
    (void)self;
    *ret = I(&apkcontainer_bt_disconnect
                 ? apkcontainer_bt_disconnect(S(a[0].l)) : 0);
    return true;
}

NAT(B_discover)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_discover) { *ret = I(0); return true; }
    *ret = I(apkcontainer_bt_discover(S(a[0].l)));
    return true;
}

NAT(B_readChar)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_read_char) { *ret = I(0); return true; }
    int ok = apkcontainer_bt_read_char(S(a[0].l), S(a[1].l), S(a[2].l));
    if (ok) atomic_fetch_add(&g_gatt, 1);
    *ret = I(ok);
    return true;
}

NAT(B_writeChar)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_write_char) { *ret = I(0); return true; }
    int ok = apkcontainer_bt_write_char(S(a[0].l), S(a[1].l), S(a[2].l),
                                        S(a[3].l), a[4].i);
    if (ok) atomic_fetch_add(&g_gatt, 1);
    *ret = I(ok);
    return true;
}

NAT(B_setNotify)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_set_notify) { *ret = I(0); return true; }
    int ok = apkcontainer_bt_set_notify(S(a[0].l), S(a[1].l), S(a[2].l),
                                        a[3].i);
    if (ok) atomic_fetch_add(&g_gatt, 1);
    *ret = I(ok);
    return true;
}

NAT(B_readDesc)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_read_desc) { *ret = I(0); return true; }
    int ok = apkcontainer_bt_read_desc(S(a[0].l), S(a[1].l), S(a[2].l),
                                       S(a[3].l));
    if (ok) atomic_fetch_add(&g_gatt, 1);
    *ret = I(ok);
    return true;
}

NAT(B_writeDesc)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_write_desc) { *ret = I(0); return true; }
    int ok = apkcontainer_bt_write_desc(S(a[0].l), S(a[1].l), S(a[2].l),
                                        S(a[3].l), S(a[4].l));
    if (ok) atomic_fetch_add(&g_gatt, 1);
    *ret = I(ok);
    return true;
}

NAT(B_readRssi)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_read_rssi) { *ret = I(0); return true; }
    *ret = I(apkcontainer_bt_read_rssi(S(a[0].l)));
    return true;
}

NAT(B_mtu)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_mtu) { *ret = I(0); return true; }
    *ret = I(apkcontainer_bt_mtu(S(a[0].l)));
    return true;
}

NAT(B_connected)
{
    (void)self;
    *ret = I(&apkcontainer_bt_connected
                 ? apkcontainer_bt_connected(S(a[0].l)) : 0);
    return true;
}

NAT(B_bonded)
{
    (void)self; (void)a;
    char buf[4096] = "";
    if (bt_on() && &apkcontainer_bt_bonded)
        apkcontainer_bt_bonded(buf, sizeof(buf));
    *ret = L(dvm_new_string_utf8(buf));
    return true;
}

NAT(B_adapterName)
{
    (void)self; (void)a;
    char buf[256] = "";
    if (&apkcontainer_bt_adapter_name)
        apkcontainer_bt_adapter_name(buf, sizeof(buf));
    *ret = L(dvm_new_string_utf8(buf));
    return true;
}

NAT(B_advertise)
{
    (void)self;
    if (!bt_on() || !&apkcontainer_bt_advertise) { *ret = I(0); return true; }
    int ok = apkcontainer_bt_advertise(S(a[0].l), S(a[1].l));
    tl_log_line("bt: advertise name=%s services=%s ok=%d src=0a894934",
                S(a[0].l), S(a[1].l), ok);
    *ret = I(ok);
    return true;
}

NAT(B_stopAdvertise)
{
    (void)self; (void)a;
    *ret = I(&apkcontainer_bt_stop_advertise
                 ? apkcontainer_bt_stop_advertise() : 0);
    return true;
}

NAT(B_logProof)
{
    (void)self; (void)a;
    tl_log_line("bt-guest-native: mask=%u scanReq=%lu connReq=%lu "
                "gattReq=%lu events=%lu src=0a894934",
                tl_permissions_get(),
                atomic_load(&g_scan), atomic_load(&g_conn),
                atomic_load(&g_gatt), atomic_load(&g_poll_events));
    *ret = I(0);
    return true;
}

static const struct { const char *name, *sig; dvm_native_fn fn; } k_bt[] = {
    { "state", "()I", B_state },
    { "ensure", "()I", B_ensure },
    { "startScan", "(Ljava/lang/String;I)I", B_startScan },
    { "stopScan", "()I", B_stopScan },
    { "poll", "()Ljava/lang/String;", B_poll },
    { "connect", "(Ljava/lang/String;I)I", B_connect },
    { "disconnect", "(Ljava/lang/String;)I", B_disconnect },
    { "discover", "(Ljava/lang/String;)I", B_discover },
    { "readChar", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)I", B_readChar },
    { "writeChar", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;I)I", B_writeChar },
    { "setNotify", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;I)I", B_setNotify },
    { "readDesc", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)I", B_readDesc },
    { "writeDesc", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)I", B_writeDesc },
    { "readRssi", "(Ljava/lang/String;)I", B_readRssi },
    { "mtu", "(Ljava/lang/String;)I", B_mtu },
    { "connected", "(Ljava/lang/String;)I", B_connected },
    { "bonded", "()Ljava/lang/String;", B_bonded },
    { "adapterName", "()Ljava/lang/String;", B_adapterName },
    { "advertise", "(Ljava/lang/String;Ljava/lang/String;)I", B_advertise },
    { "stopAdvertise", "()I", B_stopAdvertise },
    { "logProof", "()V", B_logProof },
    { NULL, NULL, NULL },
};

dvm_native_fn tl_bt_native(const char *name, const char *sig)
{
    for (int i = 0; k_bt[i].name; i++)
        if (!strcmp(k_bt[i].name, name) && !strcmp(k_bt[i].sig, sig))
            return k_bt[i].fn;
    return NULL;
}
