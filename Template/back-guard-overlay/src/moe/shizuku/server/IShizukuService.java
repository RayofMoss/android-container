// IShizukuService.java — 手写接口，逐方法对齐 RikkaApps/Shizuku-API 的
// aidl/src/main/aidl/moe/shizuku/server/IShizukuService.aidl（master）。
// 只含方法签名（AIDL 生成的 Stub/Proxy 不需要——本进程内直调，
// asInterface 经 queryLocalInterface 拿到本地对象后直接调这些方法）。
// 注意：这个接口由 shizuku-compat.dex（启动类路径，最先加载）定义，
// 应用 dex 里的同名接口后加载会被 first-wins 跳过，两边解析到同一个
// 类对象，Stub 的 instanceof 检查才能通过。方法一个不能多、一个不能
// 少——多一个 Stub 没实现会导致类链接失败。
package moe.shizuku.server;

import android.os.Bundle;
import android.os.IBinder;

public interface IShizukuService extends android.os.IInterface {
    int getVersion();

    int getUid();

    int checkPermission(String permission);

    IRemoteProcess newProcess(String[] cmd, String[] env, String dir);

    String getSELinuxContext();

    String getSystemProperty(String name, String defaultValue);

    void setSystemProperty(String name, String value);

    int addUserService(IShizukuServiceConnection conn, Bundle args);

    int removeUserService(IShizukuServiceConnection conn, Bundle args);

    void requestPermission(int requestCode);

    boolean checkSelfPermission();

    boolean shouldShowRequestPermissionRationale();

    void attachApplication(IShizukuApplication application, Bundle args);

    void exit();

    void attachUserService(IBinder binder, Bundle options);

    void dispatchPackageChanged(android.content.Intent intent);

    boolean isHidden(int uid);

    void dispatchPermissionConfirmationResult(int requestUid, int requestPid, int requestCode, Bundle data);

    int getFlagsForUid(int uid, int mask);

    void updateFlagsForUid(int uid, int mask, int value);
}
