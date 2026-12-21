// IShizukuServiceConnection.java — 手写接口，对齐
// aidl/src/main/aidl/moe/shizuku/server/IShizukuServiceConnection.aidl。
package moe.shizuku.server;

import android.os.IBinder;

public interface IShizukuServiceConnection extends android.os.IInterface {
    void connected(IBinder service);

    void died();
}
