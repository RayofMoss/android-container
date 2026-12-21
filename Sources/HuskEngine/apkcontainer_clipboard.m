/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_clipboard.m — 4.0.0 W10 新写：剪贴板宿主回调（UIPasteboard）。
 *
 * Java 层调 native 的线程不是主线程，UIPasteboard 必须在主线程用，
 * 所以一律 dispatch 到主队列（已在主线程就直接跑，不死锁）。
 * 只在剪贴板权限开时才被引擎挂上（apkcontainer_java.c），关时
 * 引擎保持 NULL 回调，剪贴板调用仍是空操作（W10 之前的状态）。
 */
#import <UIKit/UIKit.h>

#import "apkcontainer_clipboard.h"

#include <stdlib.h>
#include <string.h>

static void apkcontainer_clipboard_on_main(void (^block)(void))
{
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_sync(dispatch_get_main_queue(), block);
    }
}

void apkcontainer_clipboard_set(const char *utf8)
{
    const char *text = utf8 ? utf8 : "";
    apkcontainer_clipboard_on_main(^{
        [UIPasteboard generalPasteboard].string = [NSString stringWithUTF8String:text];
    });
}

char *apkcontainer_clipboard_get(void)
{
    __block NSString *s = nil;
    apkcontainer_clipboard_on_main(^{
        s = [UIPasteboard generalPasteboard].string;
    });
    if (!s) return NULL;
    const char *utf8 = s.UTF8String;
    return utf8 ? strdup(utf8) : NULL;
}
