/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_clipboard.h — 4.0.0 W10 新写：剪贴板宿主回调（UIPasteboard）。
 *
 * 引擎 Java 层的剪贴板 native（husk-tl-dvm-android.c 的 N_setClipboard /
 * N_getClipboard）本来就是接通的，只差宿主回调：apkcontainer_java.c
 * 一直把它們填 NULL，所以剪贴板至今是空操作。W10 把回调接到
 * UIPasteboard，剪贴板权限开才接、关保持 NULL（现状）。
 */
#ifndef APKCONTAINER_CLIPBOARD_H
#define APKCONTAINER_CLIPBOARD_H

#ifdef __cplusplus
extern "C" {
#endif

void apkcontainer_clipboard_set(const char *utf8);
char *apkcontainer_clipboard_get(void); /* malloc 出来的，用完 free；无内容为 NULL */

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_CLIPBOARD_H */
