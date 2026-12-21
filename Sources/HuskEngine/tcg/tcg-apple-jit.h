/* tcg-apple-jit.h — 4.0.0 W3 新写垫片（非 Husk 上游文件）。
 *
 * Husk 上游 src/ios-jit/husk-ios-jit.c 引用 QEMU 的 "tcg/tcg-apple-jit.h"，
 * 只用其中两个函数（见 husk_ios_jit_mapjit_works）：jit_write_protect_supported
 * 与 jit_write_protect。本工程不接 QEMU，用 pthread_jit_write_protect_np
 *（iOS SDK 头里标为不可用，故经 dlsym 取，与 husk-tl-load.c 的 jit_init
 * 同款做法）实现同名同义的两个函数，保持上游 husk-ios-jit.c 一字不动。
 *
 * 语义与 QEMU 一致：jit_write_protect(1) 开启写保护（页不可写、可执行），
 * jit_write_protect(0) 关闭写保护（页可写、执行不安全）。
 */

#ifndef APKCONTAINER_TCG_APPLE_JIT_H
#define APKCONTAINER_TCG_APPLE_JIT_H

#include <stdbool.h>
#include <dlfcn.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int (*apkcontainer_jit_wp_fn)(int);
typedef int (*apkcontainer_jit_wp_supported_fn)(void);

static inline apkcontainer_jit_wp_fn apkcontainer_jit_wp_impl(void)
{
    static apkcontainer_jit_wp_fn fn = NULL;
    static int looked_up = 0;
    if (!looked_up) {
        looked_up = 1;
        fn = (apkcontainer_jit_wp_fn)dlsym(
            RTLD_DEFAULT, "pthread_jit_write_protect_np");
    }
    return fn;
}

static inline apkcontainer_jit_wp_supported_fn
apkcontainer_jit_wp_supported_impl(void)
{
    static apkcontainer_jit_wp_supported_fn fn = NULL;
    static int looked_up = 0;
    if (!looked_up) {
        looked_up = 1;
        fn = (apkcontainer_jit_wp_supported_fn)dlsym(
            RTLD_DEFAULT, "pthread_jit_write_protect_supported_np");
    }
    return fn;
}

static inline bool jit_write_protect_supported(void)
{
    apkcontainer_jit_wp_supported_fn fn =
        apkcontainer_jit_wp_supported_impl();
    return fn && fn() != 0;
}

static inline void jit_write_protect(int enabled)
{
    apkcontainer_jit_wp_fn fn = apkcontainer_jit_wp_impl();
    if (fn) {
        fn(enabled);
    }
}

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_TCG_APPLE_JIT_H */
