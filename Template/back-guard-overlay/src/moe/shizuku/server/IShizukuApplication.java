// IShizukuApplication.java — 手写接口，对齐
// aidl/src/main/aidl/moe/shizuku/server/IShizukuApplication.aidl。
package moe.shizuku.server;

import android.os.Bundle;

public interface IShizukuApplication extends android.os.IInterface {
    void bindApplication(Bundle data);

    void dispatchRequestPermissionResult(int requestCode, Bundle data);

    void showPermissionConfirmation(int requestUid, int requestPid, String requestPackageName, int requestCode);
}
