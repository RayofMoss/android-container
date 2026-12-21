/* apkcontainer_seam.c — 4.0.0 新写：Husk 引擎在宿主里需要的两个钩子。
 *
 * W2：上游 DVM/Java 文件已接入，接缝只剩两组桩——
 * 1. tl_a32_*：arm32 翻译器入口（上游 husk-tl-arm32.c，未接入；W1
 *    只做 arm64 的 AOT，arm32 留待运行期翻译）。显式“未接入”：记一行
 *    日志并返回失败/空，绝不假装翻译成功。
 * 2. tl_vk_available 与 tl_vk_resolve：Vulkan 经 MoltenVK，W2 不配；返回空/假。
 *
 * 以下 W1 的桩在 W2 已删（上游真实现已接入，留着会重复定义）：
 * tl_log_line 与 tl_find_stikdebug_prewarmed（husk-tl-load.c）、
 * tl_tab_jvm（husk-tl-dvm-jvm.c）、tl_tab_ndk 与 tl_nwindow_*
 * （husk-tl-bionic-ndk.c）、tl_cocos_audio_hook（husk-tl-jni-fmod.c）、
 * tl_dns_servers（husk-tl-jni-http.c）、tl_javaapp_compositing 与
 * tl_javaapp_app_pixels（husk-tl-dvm-android.c）。
 * tl_log_line 的实现在上游 husk-tl-load.c：写 stderr，同时写进
 * tl_log_sink_fd（Java 驱动把它指到 container_boot.log）。
 */
#include "husk-tl-arm32.h"
#include "husk-tl-bionic.h"
#include "husk-tl-internal.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

void tl_log_line(const char *fmt, ...); /* 上游 husk-tl-load.c 提供 */

bool tl_a32_is_elf(const uint8_t *file, size_t n)
{
    (void)file; (void)n;
    return false; /* arm32 翻译未接入：一律按非 arm32 处理 */
}

bool tl_a32_map(tl_lib *L, const char *name, uint8_t *file, size_t flen)
{
    (void)L; (void)name; (void)file; (void)flen;
    tl_log_line("a32: arm32 翻译未接入，%s 未映射",
                name ? name : "?");
    return false;
}

void *tl_a32_sym(tl_lib *L, const char *name)
{
    (void)L; (void)name;
    return NULL; /* arm32 符号查找未接入 */
}

bool tl_a32_init(tl_lib *L)
{
    (void)L;
    return false;
}

void tl_a32_reset(void)
{
    /* 无状态可清 */
}

/* arm32 JNI 入口（上游 husk-tl-arm32.c，未接入）：一律按“不是 arm32
 * 函数”回答，调用方走宿主原生路径（见 husk-tl-dvm.c:1189 与
 * husk-tl-jni-hle.c:555 的分支）。 */
bool tl_a32_is_fn(const void *p)
{
    (void)p;
    return false;
}

int32_t tl_a32_jni_onload(tl_lib *L)
{
    (void)L;
    return 0; /* 未接入：is_fn 恒假，正常流程调不到这里 */
}

bool tl_a32_jni_native(void *fn, dvm_method *m, jobj *self,
                       const jvalue *params, jvalue *ret)
{
    (void)fn; (void)m; (void)self; (void)params; (void)ret;
    return false;
}

/* LuaJIT 只走解释器（上游 husk-tl-sdl-apps.c，未接入）：只在
 * TL_NO_XMEM 环境变量置位时被调到，本模板从不置位；记一行即返回。 */
void tl_luajit_interpreter_only(void)
{
    tl_log_line("luajit: interpreter-only 未接入（TL_NO_XMEM 未置位时不调）");
}

/* ---- Vulkan（MoltenVK）：W2 不配，返回空/假 ---- */

bool tl_vk_available(void)
{
    return false;
}

void *tl_vk_resolve(const char *name)
{
    (void)name;
    return NULL;
}
