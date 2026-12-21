/* apkcontainer_jit.c — 4.0.0 W3 新写：模板 JIT 判定小帮手。
 *
 * apkcontainer_cs_debugged：经 csops 读本进程代码签名标志，看 CS_DEBUGGED
 *（0x10000000）是否置位。机制与宿主 LiveProcess/main.m 的
 * GnoixGuestIsJITEnabled 完全相同；csops 不在 iOS SDK 头里导出，故 extern
 * 声明（与上游 husk-tl-xmem.c 的做法一致）。只读标志，不改任何状态。
 */

#include "apkcontainer_jit.h"

#include <sys/types.h>
#include <unistd.h>

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

#define APKCONTAINER_CS_OPS_STATUS 0
#define APKCONTAINER_CS_DEBUGGED 0x10000000u

bool apkcontainer_cs_debugged(void)
{
    uint32_t flags = 0;
    if (csops(getpid(), APKCONTAINER_CS_OPS_STATUS, &flags, sizeof(flags)) != 0) {
        return false;
    }
    return (flags & APKCONTAINER_CS_DEBUGGED) != 0;
}
