/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_bt.h — W52: guest BLE bridge to the template
 * (CoreBluetooth central + advertising). Template implements
 * with @_cdecl; plugin links weak (NULL there, callers check).
 * Classic Bluetooth (SPP/RFCOMM) has no public iOS API and is
 * not wired. Events are pipe-delimited strings polled by the
 * guest Java thread; see TemplatePermissions.swift BluetoothHub.
 * State: CBManagerState raw (0 unknown .. 5 poweredOn),
 * 6 = central not created yet (no prompt triggered).
 */
#ifndef APKCONTAINER_BT_H
#define APKCONTAINER_BT_H

#ifdef __cplusplus
extern "C" {
#endif

__attribute__((weak_import)) int apkcontainer_bt_state(void);
__attribute__((weak_import)) int apkcontainer_bt_ensure(void);
__attribute__((weak_import)) int apkcontainer_bt_start_scan(
    const char *service_csv, int allow_duplicates);
__attribute__((weak_import)) int apkcontainer_bt_stop_scan(void);
/* 1 = one event copied into result, 0 = queue empty. */
__attribute__((weak_import)) int apkcontainer_bt_poll(
    char *result, int result_cap);
__attribute__((weak_import)) int apkcontainer_bt_connect(
    const char *addr, int auto_connect);
__attribute__((weak_import)) int apkcontainer_bt_disconnect(
    const char *addr);
__attribute__((weak_import)) int apkcontainer_bt_discover(
    const char *addr);
__attribute__((weak_import)) int apkcontainer_bt_read_char(
    const char *addr, const char *svc, const char *chr);
__attribute__((weak_import)) int apkcontainer_bt_write_char(
    const char *addr, const char *svc, const char *chr,
    const char *hex, int write_type);
__attribute__((weak_import)) int apkcontainer_bt_set_notify(
    const char *addr, const char *svc, const char *chr, int enable);
__attribute__((weak_import)) int apkcontainer_bt_read_desc(
    const char *addr, const char *svc, const char *chr,
    const char *desc);
__attribute__((weak_import)) int apkcontainer_bt_write_desc(
    const char *addr, const char *svc, const char *chr,
    const char *desc, const char *hex);
__attribute__((weak_import)) int apkcontainer_bt_read_rssi(
    const char *addr);
__attribute__((weak_import)) int apkcontainer_bt_mtu(const char *addr);
__attribute__((weak_import)) int apkcontainer_bt_connected(
    const char *addr);
/* Connected peripherals, lines "ADDR\tnameB64". */
__attribute__((weak_import)) int apkcontainer_bt_bonded(
    char *result, int result_cap);
__attribute__((weak_import)) int apkcontainer_bt_adapter_name(
    char *result, int result_cap);
__attribute__((weak_import)) int apkcontainer_bt_advertise(
    const char *name, const char *service_csv);
__attribute__((weak_import)) int apkcontainer_bt_stop_advertise(void);

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_BT_H */
