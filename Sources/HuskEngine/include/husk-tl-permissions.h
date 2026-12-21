/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * husk-tl-permissions.h — 4.0.0 W10 新写：应用权限开关的引擎侧执行点。
 *
 * 插件在启动前把该应用的生效权限掩码交给引擎（apkcontainer_java_launch
 * 的 permissions 参数，见 apkcontainer_java.h）；引擎在真实执行点拦：
 * 联网关 → 非回环的 connect/sendto/sendmsg/bind、DNS 解析、
 * Java HttpURLConnection（NSURLSession）全部失败；存储关 →
 * /sdcard 与 /storage/emulated/0 的共享区不解析（应用自己的
 * Android/data、Android/obb 子目录仍可用，见 bionic-io.c）；
 * 剪贴板关 → Java 层剪贴板回调保持 NULL（不开 UIPasteboard）。
 *
 * 未接线的能力（位置、摄像头、麦克风、通知）不在这里：引擎里根本
 * 没有它们的方法实现（见 REPORT-W10），开关无执行点可挂，所以设置
 * 里标“未接入”，不进掩码。
 *
 * 回环（127.0.0.0/8、::1）永远放行：联网关只断外网不断应用内 IPC
 * 与本地服务。
 */
#ifndef HUSK_TL_PERMISSIONS_H
#define HUSK_TL_PERMISSIONS_H

#include <stdbool.h>
#include <sys/socket.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 权限位（与插件 Swift 侧 PluginSettings.PermissionMask 一致）。 */
enum {
    TL_PERM_NETWORK   = 1u << 0,
    TL_PERM_STORAGE   = 1u << 1,
    TL_PERM_CLIPBOARD = 1u << 2,
    TL_PERM_LOCATION  = 1u << 3,
    TL_PERM_CAMERA    = 1u << 4,
    TL_PERM_MIC       = 1u << 5,
    TL_PERM_NOTIF     = 1u << 6,
    TL_PERM_PHOTOS    = 1u << 7,
    TL_PERM_BLUETOOTH = 1u << 8,
    TL_PERM_CONTACTS  = 1u << 9,
    TL_PERM_CALENDAR  = 1u << 10,
    TL_PERM_ALL       = 0x7ffu,
    /* Default mask: contacts OFF until the user turns it on. */
    TL_PERM_DEFAULT   = 0x5ffu
};

/* 当前生效掩码（默认全开）。只在引擎启动前由 apkcontainer_java_launch 写一次。 */
void tl_permissions_set(unsigned mask);
unsigned tl_permissions_get(void);
bool tl_perm_network(void);
bool tl_perm_storage(void);
bool tl_perm_clipboard(void);
bool tl_perm_location(void);
bool tl_perm_camera(void);
bool tl_perm_mic(void);
bool tl_perm_notif(void);
bool tl_perm_photos(void);
bool tl_perm_bluetooth(void);
bool tl_perm_contacts(void);
bool tl_perm_calendar(void);

/* 该目标地址是不是要拦：联网关 + AF_INET/AF_INET6 + 非回环。AF_UNIX 与回环永不拦。 */
bool tl_net_block_sockaddr(const struct sockaddr_storage *s);
/* 该主机名是不是要拦：联网关 + 非空 + 不是 localhost/回环名。NULL 永不拦。 */
bool tl_net_block_hostname(const char *node);

#ifdef __cplusplus
}
#endif

#endif /* HUSK_TL_PERMISSIONS_H */
