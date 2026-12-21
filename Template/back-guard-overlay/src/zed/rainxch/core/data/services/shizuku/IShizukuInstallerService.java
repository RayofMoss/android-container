// IShizukuInstallerService.java — 手写接口，对齐 Komi 的
// core/data-aidl/.../shizuku/IShizukuInstallerService.aidl：
//   installPackage(in ParcelFileDescriptor pfd, long fileSize,
//                   String installerPackageName) = 1
//   uninstallPackage(String) = 2
//   destroy() = 3
// （AIDL 生成的 transact 码按声明顺序为 1/2/3；本进程内直调用不上码，
// 但签名必须一致。）
package zed.rainxch.core.data.services.shizuku;

import android.os.ParcelFileDescriptor;

public interface IShizukuInstallerService extends android.os.IInterface {
    int installPackage(ParcelFileDescriptor pfd, long fileSize, String installerPackageName);

    int uninstallPackage(String packageName);

    void destroy();
}
