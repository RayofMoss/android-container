/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * husk-tl-permissions.c — 4.0.0 W10 新写：权限掩码与联网拦点的判定。
 *
 * 只有判定逻辑，没有执行点：执行点在各上游文件里调这两个函数
 * （bionic-net.c 的 connect/sendto/sendmsg/bind 与 DNS、
 * husk-tl-http.m 的 tl_http_perform、bionic-io.c 的 /sdcard 解析、
 * apkcontainer_java.c 的剪贴板回调）。
 */
#include "husk-tl-permissions.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <string.h>

/* 默认全开：权限文件缺失、解析失败或旧启动路径都按全开处理，已装应用不受影响。 */
static unsigned g_permissions = TL_PERM_DEFAULT; /* contacts off */

void tl_permissions_set(unsigned mask) { g_permissions = mask & TL_PERM_ALL; }
unsigned tl_permissions_get(void) { return g_permissions; }
bool tl_perm_network(void) { return (g_permissions & TL_PERM_NETWORK) != 0; }
bool tl_perm_storage(void) { return (g_permissions & TL_PERM_STORAGE) != 0; }
bool tl_perm_clipboard(void) { return (g_permissions & TL_PERM_CLIPBOARD) != 0; }

bool tl_net_block_sockaddr(const struct sockaddr_storage *s)
{
    if (tl_perm_network() || !s) return false;
    if (s->ss_family == AF_INET) {
        uint32_t a = ntohl(((const struct sockaddr_in *)s)->sin_addr.s_addr);
        if ((a >> 24) == 127) return false; /* 回环放行 */
        return true;
    }
    if (s->ss_family == AF_INET6) {
        if (IN6_IS_ADDR_LOOPBACK(&((const struct sockaddr_in6 *)s)->sin6_addr)) return false;
        return true;
    }
    return false; /* AF_UNIX 等：应用内 IPC，不拦 */
}

bool tl_net_block_hostname(const char *node)
{
    if (tl_perm_network() || !node || !node[0]) return false;
    /* localhost 与回环数字地址放行，其余一律拦。 */
    if (!strcasecmp(node, "localhost") || !strcasecmp(node, "localhost.localdomain")
        || !strcasecmp(node, "ip6-localhost") || !strcmp(node, "127.0.0.1")
        || !strcmp(node, "::1"))
        return false;
    return true;
}

/* W51: new switch bits + Android name mapping. */
bool tl_perm_location(void) { return (g_permissions & TL_PERM_LOCATION) != 0; }
bool tl_perm_camera(void) { return (g_permissions & TL_PERM_CAMERA) != 0; }
bool tl_perm_mic(void) { return (g_permissions & TL_PERM_MIC) != 0; }
bool tl_perm_notif(void) { return (g_permissions & TL_PERM_NOTIF) != 0; }
bool tl_perm_photos(void) { return (g_permissions & TL_PERM_PHOTOS) != 0; }
bool tl_perm_bluetooth(void) { return (g_permissions & TL_PERM_BLUETOOTH) != 0; }
bool tl_perm_contacts(void) { return (g_permissions & TL_PERM_CONTACTS) != 0; }
bool tl_perm_calendar(void) { return (g_permissions & TL_PERM_CALENDAR) != 0; }

#include "apkcontainer_perm.h"

void tl_log_line(const char *fmt, ...); /* husk-tl-load.c */

void tl_perm_for_android(const char *name, unsigned *bit, int *kind)
{
    *bit = 0; *kind = -1;
    if (!name) return;
    const char *p = strrchr(name, '.');
    p = p ? p + 1 : name;
    struct { const char *n; unsigned b; int k; } static const map[] = {
        { "INTERNET", TL_PERM_NETWORK, -1 },
        { "ACCESS_NETWORK_STATE", TL_PERM_NETWORK, -1 },
        { "ACCESS_WIFI_STATE", TL_PERM_NETWORK, -1 },
        { "CHANGE_NETWORK_STATE", TL_PERM_NETWORK, -1 },
        { "WRITE_EXTERNAL_STORAGE", TL_PERM_STORAGE, -1 },
        { "MANAGE_EXTERNAL_STORAGE", TL_PERM_STORAGE, -1 },
        { "CAMERA", TL_PERM_CAMERA, TL_PERM_KIND_CAMERA },
        { "RECORD_AUDIO", TL_PERM_MIC, TL_PERM_KIND_MIC },
        { "ACCESS_FINE_LOCATION", TL_PERM_LOCATION, TL_PERM_KIND_LOCATION },
        { "ACCESS_COARSE_LOCATION", TL_PERM_LOCATION, TL_PERM_KIND_LOCATION },
        { "ACCESS_BACKGROUND_LOCATION", TL_PERM_LOCATION, TL_PERM_KIND_LOCATION },
        { "ACCESS_MEDIA_LOCATION", TL_PERM_LOCATION, TL_PERM_KIND_LOCATION },
        { "POST_NOTIFICATIONS", TL_PERM_NOTIF, TL_PERM_KIND_NOTIF },
        { "READ_MEDIA_IMAGES", TL_PERM_PHOTOS, TL_PERM_KIND_PHOTOS },
        { "READ_MEDIA_VIDEO", TL_PERM_PHOTOS, TL_PERM_KIND_PHOTOS },
        { "READ_MEDIA_VISUAL_USER_SELECTED", TL_PERM_PHOTOS, TL_PERM_KIND_PHOTOS },
        { "READ_EXTERNAL_STORAGE", TL_PERM_PHOTOS, TL_PERM_KIND_PHOTOS },
        { "READ_CONTACTS", TL_PERM_CONTACTS, TL_PERM_KIND_CONTACTS },
        { "WRITE_CONTACTS", TL_PERM_CONTACTS, TL_PERM_KIND_CONTACTS },
        { "GET_ACCOUNTS", TL_PERM_CONTACTS, TL_PERM_KIND_CONTACTS },
        { "READ_CALENDAR", TL_PERM_CALENDAR, TL_PERM_KIND_CALENDAR },
        { "WRITE_CALENDAR", TL_PERM_CALENDAR, TL_PERM_KIND_CALENDAR },
        { "READ_MEDIA_AUDIO", 0, TL_PERM_KIND_MUSIC },
        { "NEARBY_WIFI_DEVICES", 0, 14 },
        { "ACCESS_LOCAL_NETWORK", 0, 14 },
        { "AD_ID", 0, TL_PERM_KIND_TRACKING },
        { "BODY_SENSORS", 0, TL_PERM_KIND_MOTION },
        { "ACTIVITY_RECOGNITION", 0, TL_PERM_KIND_MOTION },
        { "BLUETOOTH_CONNECT", TL_PERM_BLUETOOTH, TL_PERM_KIND_BLUETOOTH },
        { "BLUETOOTH_SCAN", TL_PERM_BLUETOOTH, TL_PERM_KIND_BLUETOOTH },
        { "BLUETOOTH_ADVERTISE", TL_PERM_BLUETOOTH, TL_PERM_KIND_BLUETOOTH },
        { "BLUETOOTH", TL_PERM_BLUETOOTH, TL_PERM_KIND_BLUETOOTH },
        { "BLUETOOTH_ADMIN", TL_PERM_BLUETOOTH, TL_PERM_KIND_BLUETOOTH },
        { "BLUETOOTH_PRIVILEGED", TL_PERM_BLUETOOTH, TL_PERM_KIND_BLUETOOTH },
        { "USE_BIOMETRIC", 0, TL_PERM_KIND_FACEID },
        { "USE_FINGERPRINT", 0, TL_PERM_KIND_FACEID },
    };
    for (size_t i = 0; i < sizeof(map) / sizeof(map[0]); i++)
        if (!strcmp(p, map[i].n)) { *bit = map[i].b; *kind = map[i].k; return; }
}

static int perm_status(int kind)
{
    if (kind < 0 || !&apkcontainer_perm_status) return TL_PERM_ST_AUTHORIZED;
    return apkcontainer_perm_status(kind);
}

int tl_perm_check_android(const char *name)
{
    unsigned bit; int kind;
    tl_perm_for_android(name, &bit, &kind);
    if (bit && !(tl_permissions_get() & bit)) return -1;
    if (kind < 0) return 0;
    int st = perm_status(kind);
    return (st == TL_PERM_ST_AUTHORIZED || st == TL_PERM_ST_LIMITED) ? 0 : -1;
}

int tl_perm_request_android(const char *name)
{
    unsigned bit; int kind;
    tl_perm_for_android(name, &bit, &kind);
    if (bit && !(tl_permissions_get() & bit)) {
        tl_log_line("perm: request %s denied switch-off mask=%u",
                    name ? name : "?", tl_permissions_get());
        return -1;
    }
    if (kind < 0) return 0;
    int st = perm_status(kind);
    if (st == TL_PERM_ST_AUTHORIZED || st == TL_PERM_ST_LIMITED) return 0;
    if (st != TL_PERM_ST_NOT_DETERMINED || !&apkcontainer_perm_request) {
        tl_log_line("perm: request %s denied ios-status=%d (no re-prompt)",
                    name ? name : "?", st);
        return -1;
    }
    st = apkcontainer_perm_request(kind);
    int ok = (st == TL_PERM_ST_AUTHORIZED || st == TL_PERM_ST_LIMITED);
    tl_log_line("perm: request %s -> ios-status=%d granted=%d",
                name ? name : "?", st, ok);
    return ok ? 0 : -1;
}
