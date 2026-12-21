/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_haptic.m — W21 新写：触感宿主回调。
 *
 * Java 线程调进来，UIImpactFeedbackGenerator 必须在主线程用，一律
 * dispatch 到主队列（异步，不阻塞 Java 线程）。发生器只建一个、
 * 只在主线程碰；每次震完立即 prepare，为下一次做准备。
 * 强度映射：<=10ms 轻震（0.35，根页面返回被吞/轻触感），
 * >10ms 中等（0.75，返回成功确认）；不按时长连续震。
 */
#import <UIKit/UIKit.h>

#import "apkcontainer_haptic.h"

static UIImpactFeedbackGenerator *apkcontainer_haptic_generator(void)
{
    static UIImpactFeedbackGenerator *generator = nil;
    if (!generator) {
        generator = [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleMedium];
    }
    return generator;
}

void apkcontainer_haptic_prepare(void)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        [apkcontainer_haptic_generator() prepare];
    });
}

void apkcontainer_haptic_vibrate(int ms)
{
    if (ms <= 0) return;
    CGFloat intensity = ms <= 10 ? 0.35 : 0.75;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIImpactFeedbackGenerator *generator = apkcontainer_haptic_generator();
        [generator impactOccurredWithIntensity:intensity];
        [generator prepare];
    });
}
