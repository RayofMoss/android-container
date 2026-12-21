/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_full.h — full-feature bridge (internal stamp w71).
 * One generic JSON op channel from guest Java (husk.Full) to the
 * template's iOS implementations, plus host callbacks the engine
 * config always left NULL (open_url / share / pick_documents).
 * Template implements with @_cdecl; plugin links weak (NULL).
 * Ops: status request calendarFetch calendarSave calendarDelete
 * speechStart speechStop speechCancel biometric mediaFetch
 * mediaExport camStart camStop camFrame camPhoto recordStart
 * recordStop videoCapture createDoc share clipboardCount
 * clipboardGetImage clipboardSetImage notifyActions
 * btServerStart btServerStop btServerSetValue btServerNotify
 * advDropped gamepadStatus localNetProbe poll proof.
 * Return: bytes written to out (JSON), -1 on failure.
 */
#ifndef APKCONTAINER_FULL_H
#define APKCONTAINER_FULL_H
#ifdef __cplusplus
extern "C" {
#endif
__attribute__((weak_import)) int apkcontainer_full_call(
    const char *op, const char *arg_json, char *out, int out_cap);
__attribute__((weak_import)) void apkcontainer_host_open_url(
    const char *url);
__attribute__((weak_import)) void apkcontainer_host_share(
    const char *text);
__attribute__((weak_import)) void apkcontainer_host_pick_documents(
    const char *mime_types, int multiple);
#ifdef __cplusplus
}
#endif
#endif
