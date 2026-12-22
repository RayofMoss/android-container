/* HuskEngine.h — 4.0.0 引擎目标的公开头（umbrella）。
 *
 * C 代码本身全部取自 Husk 上游（src/translation-layer/ 与
 * src/translation-layer-next/，只读复制，见各文件头的 SPDX）。
 * 本文件与 apkcontainer_seam.c 是 4.0.0 新写的薄层。
 */
#ifndef HUSK_ENGINE_H
#define HUSK_ENGINE_H

#include "husk-tl.h"
#include "husk-tl-internal.h"
#include "husk-tl-aot.h"
#include "husk-tl-codesign.h"
#include "husk-tl-ld.h"
#include "husk-tl-a64.h"
#include "husk-tl-arm32.h"
#include "husk-tl-bionic.h"
#include "husk-tl-codewrite.h"
#include "husk-tl-va.h"
#include "husk-tl-xmem.h"
/* W2：DVM / Java 应用（上游 translation-layer-next）+ 框架/资源 */
#include "husk-tl-dvm.h"
#include "husk-tl-dvm-javaapp.h"#include "husk-tl-dvm-internal.h"
#include "husk-tl-jni.h"
#include "husk-tl-aosp.h"
#include "husk-tl-audio.h"
#include "husk-tl-servicemanager.h"
#include "husk-tl-dexindex.h"
#include "husk-tl-blit.h"
#include "husk-tl-dex.h"
#include "husk-tl-framework.h"
#include "husk-tl-prefs.h"
#include "husk-tl-res.h"
#include "husk-tl-sound.h"
/* 4.0.0 新写：Java 启动驱动 */
#include "apkcontainer_java.h"
/* W4 新写：左划返回薄转发（apkcontainer_back → tl_javaapp_back） */
#include "apkcontainer_back.h"
/* W3：子进程 JIT——上游 ios-jit（prewarm/双映射/mapJITWorks 探测）
 * + 本工程新写的小帮手（CS_DEBUGGED 读数）。 */
#include "husk-ios-jit.h"
#include "apkcontainer_jit.h"
/* W7 新写：经典单开启动的宿主桥（handoff + relaunch 直连）。 */
#include "apkcontainer_hostbridge.h"
/* W10 新写：应用权限掩码与判定 + 剪贴板宿主回调。 */
#include "husk-tl-permissions.h"
#include "apkcontainer_clipboard.h"
#include "apkcontainer_perm.h"
/* W21 新写：触感宿主回调（左划返回确认/根页面轻震）。 */
#include "apkcontainer_haptic.h"
/* w71: Shizuku/root sandbox switches. */
#include "apkcontainer_privilege.h"
/* w71: modifier + ad blocking + speed clock. */
#include "apkcontainer_mod_adblock.h"
#include "husk-tl-http.h" /* geek capture switch */
/* w71: engine-probe shim fallback + proof. */
#include "apkcontainer-engine-shims.h"

#endif /* HUSK_ENGINE_H */
