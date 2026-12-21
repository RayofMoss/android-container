/* apkcontainer_hostbridge.m — 4.0.0 W7 新写：经典单开启动的宿主桥。
 *
 * 从 3.1.12 HostBridge.m 移植（ac_host_write_handoff /
 * ac_host_relaunch_direct），只改前缀与注释；宿主类或方法缺失时
 * 返回 false，@try/@catch 兜住宿主侧抛的异常。全部经 NSClassFromString
 * + objc_msgSend 动态派发，不直接链接宿主框架；绝不在这里记日志、
 * 写盘或缓存任何传入的凭据字节。
 */
#import "apkcontainer_hostbridge.h"
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <signal.h>
#import <string.h>
#import <unistd.h>

static Class apkcontainer_host_class(const char *name)
{
    if (!name || !name[0]) return Nil;
    return NSClassFromString([NSString stringWithUTF8String:name]);
}

void apkcontainer_host_write_handoff(const char *folderName,
                                     const char *dataUUID,
                                     bool needInternalJIT,
                                     bool ignoreJIT)
{
    Class cls = apkcontainer_host_class("LCMachOHelper");
    SEL sel = NSSelectorFromString(
        @"writeLaunchHandoffToHost:dataUUID:requestID:timestamp:needInternalJIT:ignoreJIT:");
    if (!cls || !sel || ![cls respondsToSelector:sel]) return;
    @try {
        NSString *folder = [NSString stringWithUTF8String:folderName];
        NSString *uuid = dataUUID ? [NSString stringWithUTF8String:dataUUID] : @"";
        NSString *requestID = [[NSUUID UUID] UUIDString];
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        ((void (*)(id, SEL, id, id, id, NSTimeInterval, BOOL, BOOL))objc_msgSend)(
            cls, sel, folder, uuid, requestID, now,
            needInternalJIT ? YES : NO, ignoreJIT ? YES : NO);
    } @catch (NSException *e) {
        /* 写 handoff 失败没有返回值：调用方在 relaunch 后无法确认，
         * relaunchHostApp 本身也会写日志；这里不吞异常之外的信息。 */
    }
}

/* W15：写启动 handoff 的带返回值变体（见头文件注释）：与
 * apkcontainer_host_write_handoff 同一个宿主方法、同一组参数，
 * 区别是返回是否真的调到了宿主方法，并把本次生成的 requestID
 * 拷回调用方。宿主方法本身无返回值，true 只表示“类与方法都在、
 * 无异常地调完了”，不表示宿主侧落盘成功——落盘失败宿主方法
 * 自己不报错，调用方不要把 true 读成“交接一定在盘上”。 */
bool apkcontainer_host_write_handoff_request(const char *folderName,
                                             const char *dataUUID,
                                             bool needInternalJIT,
                                             bool ignoreJIT,
                                             char *requestIDOut,
                                             size_t requestIDOutSize)
{
    Class cls = apkcontainer_host_class("LCMachOHelper");
    SEL sel = NSSelectorFromString(
        @"writeLaunchHandoffToHost:dataUUID:requestID:timestamp:needInternalJIT:ignoreJIT:");
    if (!cls || !sel || ![cls respondsToSelector:sel]) return false;
    @try {
        NSString *folder = [NSString stringWithUTF8String:folderName];
        NSString *uuid = dataUUID ? [NSString stringWithUTF8String:dataUUID] : @"";
        NSString *requestID = [[NSUUID UUID] UUIDString];
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        ((void (*)(id, SEL, id, id, id, NSTimeInterval, BOOL, BOOL))objc_msgSend)(
            cls, sel, folder, uuid, requestID, now,
            needInternalJIT ? YES : NO, ignoreJIT ? YES : NO);
        if (requestIDOut && requestIDOutSize > 0) {
            strncpy(requestIDOut, [requestID UTF8String], requestIDOutSize - 1);
            requestIDOut[requestIDOutSize - 1] = '\0';
        }
        return true;
    } @catch (NSException *e) {
        return false;
    }
}

/* relaunchHostApp 同款自杀（只用于回落路）：exit(31) + SIGKILL 兜底。 */
static void apkcontainer_host_terminate_self(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
#if defined(__arm64__)
        __asm__ __volatile__ (
            "mov x0, #31\n"
            "mov x16, #26\n"
            "svc #0x80"
        );
#endif
        kill(getpid(), SIGKILL);
    });
}

bool apkcontainer_host_relaunch_direct(void)
{
    Class helper = apkcontainer_host_class("LCMachOHelper");
    NSString *bundleId = nil;
    @try {
        /* 1. 钉 lcMainBundle（relaunchHostApp 同款）：指回宿主真实
         * Bundle，防唤醒外部 LiveContainer。 */
        if (helper && [helper respondsToSelector:NSSelectorFromString(@"hostRealBundle")]) {
            NSBundle *realHost = ((id (*)(id, SEL))objc_msgSend)(
                helper, NSSelectorFromString(@"hostRealBundle"));
            if (!realHost) realHost = [NSBundle mainBundle];
            if (realHost && [helper respondsToSelector:NSSelectorFromString(@"getLiveContainerSharedHandle")]) {
                void *lcHandle = ((void *(*)(id, SEL))objc_msgSend)(
                    helper, NSSelectorFromString(@"getLiveContainerSharedHandle"));
                if (lcHandle) {
                    NSBundle * __strong *pMainBundle = (NSBundle * __strong *)dlsym(lcHandle, "lcMainBundle");
                    if (pMainBundle) *pMainBundle = realHost;
                }
            }
        }
        if (helper && [helper respondsToSelector:NSSelectorFromString(@"hostBundleIdentifier")]) {
            bundleId = ((id (*)(id, SEL))objc_msgSend)(
                helper, NSSelectorFromString(@"hostBundleIdentifier"));
        }
    } @catch (NSException *e) {
    }
    if (!bundleId.length) bundleId = [[NSBundle mainBundle] bundleIdentifier];

    /* 2. 经典通道直连：出口同款，不直接链接 LiveContainerShared。 */
    @try {
        Class utils = apkcontainer_host_class("LCSharedUtils");
        SEL launchSel = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
        if (utils && [utils respondsToSelector:launchSel]) {
            BOOL ok = ((BOOL (*)(id, SEL, NSUInteger))objc_msgSend)(utils, launchSel, 0);
            if (ok) {
                /* 调度成功：不自杀，等系统在新进程就绪后替换本进程
                 *（出口 3.1.5 同款，全程不见桌面）。 */
                return true;
            }
        }
    } @catch (NSException *e) {
    }

    /* 3. 回落：LSApplicationWorkspace 唤醒（relaunchHostApp 方案 2
     * 同款）。回落路没有“系统替换”的保障，成功后仍按旧做法延时自杀。 */
    @try {
        Class wsClass = apkcontainer_host_class("LSApplicationWorkspace");
        if (!wsClass) wsClass = objc_lookUpClass("LSApplicationWorkspace");
        id workspace = nil;
        if (wsClass && [wsClass respondsToSelector:@selector(defaultWorkspace)]) {
            workspace = ((id (*)(id, SEL))objc_msgSend)(wsClass, @selector(defaultWorkspace));
        }
        if (workspace) {
            Class configClass = apkcontainer_host_class("_LSOpenConfiguration");
            if (!configClass) configClass = objc_lookUpClass("_LSOpenConfiguration");
            id config = configClass ? [[configClass alloc] init] : nil;
            SEL openSel = @selector(openApplicationWithBundleIdentifier:configuration:completionHandler:);
            if (![workspace respondsToSelector:openSel]) {
                openSel = NSSelectorFromString(@"openApplicationWithBundleIdentifier:usingConfiguration:completionHandler:");
            }
            if ([workspace respondsToSelector:openSel]) {
                typedef void (*OpenAppFunc)(id, SEL, NSString *, id, void (^)(BOOL, NSError *));
                OpenAppFunc openApp = (OpenAppFunc)[workspace methodForSelector:openSel];
                __block BOOL scheduled = NO;
                openApp(workspace, openSel, bundleId, config, ^(BOOL ok, NSError *error) {
                    (void)error;
                    if (ok) {
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)),
                                       dispatch_get_main_queue(), ^{ apkcontainer_host_terminate_self(); });
                    }
                });
                /* openApplication 是异步：回调没到也算已调度（旧做法同款，
                 * 它在回调里才自杀）；这里只认“调出去了”。 */
                scheduled = YES;
                if (scheduled) return true;
            } else {
                SEL openIDSel = @selector(openApplicationWithBundleID:);
                if ([workspace respondsToSelector:openIDSel]) {
                    ((BOOL (*)(id, SEL, NSString *))[workspace methodForSelector:openIDSel])(
                        workspace, openIDSel, bundleId);
                    return true;
                }
            }
        }
    } @catch (NSException *e) {
    }

    /* 4. 回落：openURL gnoix:// 唤醒信号（relaunchHostApp 方案 3 同款）。 */
    @try {
        Class appClass = apkcontainer_host_class("UIApplication");
        id app = nil;
        if (appClass && [appClass respondsToSelector:@selector(sharedApplication)]) {
            app = ((id (*)(id, SEL))objc_msgSend)(appClass, @selector(sharedApplication));
        }
        NSURL *url = [NSURL URLWithString:@"gnoix://livecontainer-relaunch"];
        SEL openSel = NSSelectorFromString(@"openURL:options:completionHandler:");
        if (app && url && [app respondsToSelector:openSel]) {
            ((void (*)(id, SEL, id, id, id))objc_msgSend)(
                app, openSel, url, @{},
                ^(BOOL ok) {
                    if (ok) {
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)),
                                       dispatch_get_main_queue(), ^{ apkcontainer_host_terminate_self(); });
                    }
                });
            return true;
        }
    } @catch (NSException *e) {
    }

    /* 全失败：什么都没调度，不自杀，调用方留屏报错。 */
    return false;
}
