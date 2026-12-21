/* apkcontainer_back.h — 4.0.0 W4 新写：应用内左划返回的引擎薄转发。
 *
 * 只做一件事：把模板手势的 BACK 送进 Husk Java 引擎。
 * 依据在上游，不在本文件：
 *   上游 husk-tl-dvm-javaapp.h:45 声明 tl_javaapp_back()；
 *   上游 husk-tl-dvm-android.c:1242 定义它为 tl_javaapp_touch(5, 0, 0, 0)；
 *   上游 husk/AppRunner.java:339 deliver() 收到 phase 5 调 back()，
 *   back() 先向 ViewRoot 发 KEYCODE_BACK（= 4，KeyEvent.java:7）的
 *   ACTION_DOWN + ACTION_UP，没人消费再调 Activity.huskBack()
 *   （Activity.java:137 → onBackPressedHusk）。所以本转发不自己拼
 *   按键事件，phase 5 就是上游的返回通道。
 */

#ifndef APKCONTAINER_BACK_H
#define APKCONTAINER_BACK_H

#ifdef __cplusplus
extern "C" {
#endif

/* 左划返回：向 Java 应用发一次 BACK（上游 phase 5）。 */
void apkcontainer_back(void);

/* 冻屏自愈/回主页：phase 10，Java 侧 bringHome。 */
void apkcontainer_bring_home(void);

/* w71 冻屏诊断：phase 11，Java 侧 dump 主线程栈到日志。 */
void apkcontainer_dump_stack(void);

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_BACK_H */
