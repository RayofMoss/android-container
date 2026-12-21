/* apkcontainer_back.c — 4.0.0 W4 新写：应用内左划返回的引擎薄转发。
 *
 * 一行转发：apkcontainer_back() → 上游 tl_javaapp_back()。
 * 上游定义（husk-tl-dvm-android.c:1242）把它排进 Java 应用的输入队列
 * 为 phase 5 事件；上游 husk/AppRunner.java 的 deliver() 收到 phase 5
 * 调 back()：先发 KEYCODE_BACK（下 + 上），没人消费再兜底
 * Activity.huskBack()。本文件不拼按键、不碰队列、不碰 Java 侧。
 */

#include "apkcontainer_back.h"

#include "husk-tl-dvm-javaapp.h"

void apkcontainer_back(void)
{
    tl_javaapp_back();
}

void apkcontainer_bring_home(void)
{
    tl_javaapp_touch(10, 0, 0, 0);
}

void apkcontainer_dump_stack(void)
{
    tl_javaapp_touch(11, 0, 0, 0);
}
