/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_haptic.h — W21 新写：触感宿主回调（UIImpactFeedbackGenerator）。
 *
 * Java 层 husk.Native.vibrate(ms) 经引擎 cfg.vibrate 回调到这里：
 * 左划返回成功时 AppRunner 调 vibrate(30)（中等强度确认），根页面
 * 返回被吞时调 vibrate(10)（轻震）；应用自己的 Vibrator /
 * performHapticFeedback 也走同一回调。时长只映射强度，不做连续震。
 */
#ifndef APKCONTAINER_HAPTIC_H
#define APKCONTAINER_HAPTIC_H

#ifdef __cplusplus
extern "C" {
#endif

/* 预热触感发生器（边缘手指落下时调，不震）。 */
void apkcontainer_haptic_prepare(void);
/* 震一下：ms<=10 轻震，ms>10 中等强度；ms<=0 不震。 */
void apkcontainer_haptic_vibrate(int ms);

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_HAPTIC_H */
