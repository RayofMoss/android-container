/* apkcontainer_jit.h — 4.0.0 W3 新写：模板 JIT 判定小帮手。
 *
 * 只做一件事：读本进程的 CS_DEBUGGED 标志（与宿主 LiveProcess/main.m 的
 * GnoixGuestIsJITEnabled 同款机制：csops + CS_DEBUGGED）。模板 verdict 日志
 * 用它判断宿主常驻 TXM 会话是否已挂上。不碰证书、不碰配对文件。
 *
 * 另声明上游 husk-ios-jit.c 里定义、头文件漏声明的
 * husk_ios_jit_get_mapping（定义在上游 .c，HUSK_EXPORT 导出；引擎
 * tl_find_stikdebug_prewarmed 经 dlsym 找的正是它）。模板 verdict 直接
 * 取映射记区大小，顺带防止链接器把它当死代码 strip 掉——被 strip 后
 * 引擎会跌进 libqemu 静态偏移的旧路径。
 */

#ifndef APKCONTAINER_JIT_H
#define APKCONTAINER_JIT_H

#include <stdbool.h>

#include "husk-ios-jit.h"

#ifdef __cplusplus
extern "C" {
#endif

/* 本进程是否被调试器挂住（CS_DEBUGGED 置位）。 */
bool apkcontainer_cs_debugged(void);

/* 上游已定义、头文件未声明的取映射函数（见上文）；返回 NULL 表示无区。 */
HuskDualMapping *husk_ios_jit_get_mapping(void);

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_JIT_H */
