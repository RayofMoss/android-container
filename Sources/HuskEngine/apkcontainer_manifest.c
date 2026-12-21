/* apkcontainer_manifest.c — 4.0.0 新写：读 manifest 的 uses-feature glEsVersion。
 *
 * 上游 husk-tl-dvm-android.c 在启动 Java 应用前问一句
 * tl_manifest_gles(apk)（manifest 要的最高 OpenGL ES 版本，
 * 如 0x00030002 是 3.2；没有则 0），再由 tl_egl_es3_claim 描述驱动。
 * 上游把这个小函数放在 SDL 驱动文件（husk-tl-sdl.c）里，本工程不接
 * SDL 驱动，所以这里按同一约定新写一个：用引擎的 tl_zip API 读
 * AndroidManifest.xml，自己走一遍 AXML 块（string pool 0x0001、
 * start element 0x0102、uses-feature 元素的 glEsVersion 属性取最大）。
 * AXML 布局是 Android 二进制 XML 的公开格式，不是复制的上游代码。
 */
#include "husk-tl-internal.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* tl_zip API 在上游 husk-tl-internal.h 里已声明（本文件已包含它）。 */

static uint32_t apk_rd32le(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint16_t apk_rd16le(const uint8_t *p)
{
    return (uint16_t)(p[0] | (p[1] << 8));
}

/* string pool 里第 idx 个串（UTF-8 或 UTF-16 都按字节拼 ASCII 前缀比对）。 */
static bool apk_pool_string(const uint8_t *pool, size_t pool_size,
                            uint32_t idx, char *out, size_t cap)
{
    if (!pool || pool_size < 28 || cap == 0) return false;
    uint32_t count = apk_rd32le(pool + 8);
    uint32_t flags = apk_rd32le(pool + 16);
    uint32_t strings = apk_rd32le(pool + 20);
    if (idx >= count) return false;
    uint32_t off = apk_rd32le(pool + 28 + 4 * idx);
    const uint8_t *p = pool + strings + off;
    if (p >= pool + pool_size) return false;
    size_t k = 0;
    if (flags & 0x100) { /* UTF-8：长度可能是 1 或 2 字节 */
        if (*p & 0x80) p += 2; else p++;
        size_t len = *p;
        if (*p & 0x80) { len = ((size_t)(p[0] & 0x7f) << 8) | p[1]; p += 2; }
        else p++;
        while (k + 1 < cap && k < len && p + k < pool + pool_size) {
            out[k] = (char)p[k];
            k++;
        }
    } else { /* UTF-16：只拼 ASCII 部分 */
        size_t len = apk_rd16le(p);
        p += 2;
        for (size_t i = 0; i < len && k + 1 < cap; i++) {
            uint16_t c = apk_rd16le(p + 2 * i);
            out[k++] = c < 0x80 ? (char)c : '?';
        }
    }
    out[k] = 0;
    return true;
}

int tl_manifest_gles(const char *apk)
{
    tl_zip z;
    char err[160];
    int best = 0;
    if (!tl_zip_open(&z, apk, err, sizeof(err))) return 0;
    const tl_zip_entry *e = tl_zip_find(&z, "AndroidManifest.xml");
    const uint8_t *data = NULL;
    size_t len = 0;
    bool owned = false;
    if (e && tl_zip_data(&z, e, 8u << 20, &data, &len, &owned, err, sizeof(err)) &&
        len > 8) {
        const uint8_t *pool = NULL;
        size_t pool_size = 0;
        for (size_t off = (size_t)(data[2] | (data[3] << 8)); off + 8 <= len;) {
            uint16_t type = apk_rd16le(data + off);
            uint32_t size = apk_rd32le(data + off + 4);
            if (size < 8 || off + size > len) break;
            if (type == 0x0001) {
                pool = data + off;
                pool_size = size;
            } else if (type == 0x0102 && pool && off + 36 <= len) {
                const uint8_t *el = data + off;
                char tag[24];
                if (apk_pool_string(pool, pool_size, apk_rd32le(el + 20),
                                    tag, sizeof(tag)) &&
                    !strcmp(tag, "uses-feature")) {
                    uint16_t astart = apk_rd16le(el + 24);
                    uint16_t asize = apk_rd16le(el + 26);
                    uint16_t acount = apk_rd16le(el + 28);
                    for (unsigned i = 0; i < acount; i++) {
                        const uint8_t *at = el + 16 + astart + (size_t)i * asize;
                        char an[32];
                        if (at + 20 > data + len) continue;
                        if (!apk_pool_string(pool, pool_size, apk_rd32le(at + 4),
                                             an, sizeof(an)) ||
                            strcmp(an, "glEsVersion") != 0)
                            continue;
                        int v = (int)apk_rd32le(at + 16);
                        if (v > best) best = v;
                    }
                }
            }
            off += size;
        }
    }
    if (owned) free((void *)data);
    tl_zip_close(&z);
    return best;
}
