/* apkcontainer_hostbridge.h — 4.0.0 W7 新写：经典单开启动的宿主桥。
 *
 * 从 3.1.12 HostBridge.m 移植的两个函数（ac_host_write_handoff /
 * ac_host_relaunch_direct），只改前缀；宿主类与方法缺失时不崩溃，
 * 调用方按返回值留屏报错。p12/密码不经过这里。
 */
#ifndef APKCONTAINER_HOSTBRIDGE_H
#define APKCONTAINER_HOSTBRIDGE_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 写启动 handoff（LCMachOHelper writeLaunchHandoffToHost，见 3.1.12
 * HostBridge.m:128 同款）：新 requestID + 当前时间戳；
 * needInternalJIT/ignoreJIT 由调用方按当前 JIT 开关传。
 * 宿主类或方法缺失时静默返回（无返回值可报）。 */
void apkcontainer_host_write_handoff(const char *folderName,
                                     const char *dataUUID,
                                     bool needInternalJIT,
                                     bool ignoreJIT);

/* W15：写启动 handoff 的带返回值变体（给“获取 JIT”用）：与上面同一
 * 个宿主方法、同一组参数，区别是返回是否真的调到了宿主方法，并把
 * 本次生成的 requestID 拷回调用方（供日志与诊断交接文件用）。
 * 返回 true = 宿主类与方法都在、无异常地调完了；false = 宿主类或
 * 方法缺失、或宿主侧抛了异常，调用方应走手动写 plist + UserDefaults
 * 的回落（不要把“调不到”当成“已写好”）。requestIDOut 为 NULL 或
 * 长度为 0 时不拷回，只返回成败。p12/密码不经过这里。 */
bool apkcontainer_host_write_handoff_request(const char *folderName,
                                             const char *dataUUID,
                                             bool needInternalJIT,
                                             bool ignoreJIT,
                                             char *requestIDOut,
                                             size_t requestIDOutSize);

/* 经典通道直连（3.1.9/3.1.12 同款）：先钉 lcMainBundle 再调
 * LCSharedUtils launchToGuestAppWithClassicMode:0，调度成功不自杀、
 * 等系统替换本进程，全程不见桌面；失败才回落
 * LSApplicationWorkspace / openURL gnoix://（回落成功延时自杀）。
 * 返回 true = 已调度；false = 全失败，调用方留屏报错。 */
bool apkcontainer_host_relaunch_direct(void);

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_HOSTBRIDGE_H */
