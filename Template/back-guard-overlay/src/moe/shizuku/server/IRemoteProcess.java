// IRemoteProcess.java — 手写接口，对齐
// aidl/src/main/aidl/moe/shizuku/server/IRemoteProcess.aidl。
// newProcess 在兼容服务里不支持（返回 null），但接口必须存在，
// 否则 IShizukuService 的方法签名解析不到。
package moe.shizuku.server;

import android.os.ParcelFileDescriptor;

public interface IRemoteProcess extends android.os.IInterface {
    ParcelFileDescriptor getOutputStream();

    ParcelFileDescriptor getInputStream();

    ParcelFileDescriptor getErrorStream();

    int waitFor();

    int exitValue();

    void destroy();

    boolean alive();

    boolean waitForTimeout(long timeout, String unit);
}
