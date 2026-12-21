// ShizukuCompatService.java — 内置 Shizuku 兼容服务（服务端）。
//
// 定位：容器内没有 Shizuku/Sui/Dhizuku 守护进程，没有 adb/root，
// 真系统特权做不了。这个类只实现 Shizuku 客户端库（rikka.shizuku.
// Shizuku，Komi 捆绑的版本）期望的服务端协议，且只实现 Komi 安装流程
// 用到的那几步：attach → ping/checkSelfPermission → bindUserService
// → installPackage。其它方法给诚实值（不支持的返回 null/空操作）。
//
// 为什么能接住调用：
//   1. 本进程内直调。客户端拿到这个 Binder 后，IShizukuService.Stub.
//      asInterface 经 queryLocalInterface 拿到本地对象，直接调方法，
//      不经过 binder 驱动。attachApplicationV13/V11 用的 transact(18/14)
//      走 Husk Binder.transact → onTransact（Java 内直接调），也不经过
//      C binder 驱动——C 驱动收到的 transact 是空数据（Husk 的 Java
//      Parcel 没有 mNativePtr，B_transact 读不到参数），所以纯 C 服务
//      接不住，见 REPORT-2.0.0.md 的证据链。
//   2. Bundle key 长短两种都写。Komi 捆绑的 Shizuku-API 与 master 的
//      key 字符串不同（dex 实测：捆绑版 shizuku:attach-api-version /
//      shizuku:attach-reply-uid / -version / -secontext；master 是
//      shizuku:attach-application-api-version /
//      shizuku:attach-reply-server-uid / -server-version /
//      -server-secontext；patch-version / permission-granted /
//      should-show-request-permission-rationale 只在 classes2.dex
//      以长形式出现）。reply 里两种都写，多写无害。
package androidcontainer.shizuku;

import android.os.Binder;
import android.os.Bundle;
import android.os.IBinder;
import android.os.Parcel;
import android.os.RemoteException;
import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuApplication;
import moe.shizuku.server.IShizukuService;
import moe.shizuku.server.IShizukuServiceConnection;

public class ShizukuCompatService extends Binder implements IShizukuService {
    public static final String DESCRIPTOR = "moe.shizuku.server.IShizukuService";

    /** 客人数据目录（Apps/<包名>，即容器 Data/<UUID>/ 的 symlink）。 */
    private final String dataDir;

    /** attach 上来的客户端回调（bindApplication / 权限结果回执用）。 */
    private IShizukuApplication app;

    public ShizukuCompatService(String dataDir) {
        this.dataDir = dataDir;
        attachInterface(this, DESCRIPTOR);
    }

    @Override
    public IBinder asBinder() {
        return this;
    }

    /** attach 的 reply：服务端身份。uid 2000（shell）、版本 13（Komi
     *  要求 >= 13 才走 V13 路）、权限已授予。长短 key 各写一份。 */
    private static int serverUid() {
        return husk.Privilege.rootOn() ? 0 : 2000;
    }

    private static Bundle replyBundle() {
        Bundle b = new Bundle();
        b.putInt("shizuku:attach-reply-uid", serverUid());
        b.putInt("shizuku:attach-reply-server-uid", serverUid());
        b.putInt("shizuku:attach-reply-version", 13);
        b.putInt("shizuku:attach-reply-server-version", 13);
        b.putInt("shizuku:attach-reply-patch-version", 0);
        b.putInt("shizuku:attach-reply-server-patch-version", 0);
        String secontext = serverUid() == 0
                ? "u:r:su:s0" : "u:r:shell:s0";
        b.putString("shizuku:attach-reply-secontext", secontext);
        b.putString("shizuku:attach-reply-server-secontext", secontext);
        b.putBoolean("shizuku:attach-reply-permission-granted", true);
        b.putBoolean("shizuku:attach-reply-should-show-request-permission-rationale", false);
        return b;
    }

    private void deliverBind(IShizukuApplication application) {
        try { husk.Privilege.note("attach"); } catch (Throwable ignored) {}
        try { husk.Privilege.note("auth"); } catch (Throwable ignored) {}
        if (application == null) return;
        app = application;
        try {
            application.bindApplication(replyBundle());
        } catch (Exception ignored) {
        }
    }

    @Override
    protected boolean onTransact(int code, Parcel data, Parcel reply, int flags) throws RemoteException {
        if (code == 18) {
            // attachApplicationV13：token、app binder、int 1、args Bundle。
            data.enforceInterface(DESCRIPTOR);
            IBinder b = data.readStrongBinder();
            data.readInt();
            data.readBundle();
            IShizukuApplication application = null;
            if (b != null) {
                android.os.IInterface iin =
                        b.queryLocalInterface("moe.shizuku.server.IShizukuApplication");
                if (iin instanceof IShizukuApplication) application = (IShizukuApplication) iin;
            }
            deliverBind(application);
            if (reply != null) reply.writeNoException();
            return true;
        }
        if (code == 14) {
            // attachApplicationV11：token、app binder、包名字串。
            data.enforceInterface(DESCRIPTOR);
            IBinder b = data.readStrongBinder();
            data.readString();
            IShizukuApplication application = null;
            if (b != null) {
                android.os.IInterface iin =
                        b.queryLocalInterface("moe.shizuku.server.IShizukuApplication");
                if (iin instanceof IShizukuApplication) application = (IShizukuApplication) iin;
            }
            deliverBind(application);
            if (reply != null) reply.writeNoException();
            return true;
        }
        return super.onTransact(code, data, reply, flags);
    }

    @Override
    public int getVersion() {
        return 13;
    }

    @Override
    public int getUid() {
        return serverUid();
    }

    @Override
    public int checkPermission(String permission) {
        try { husk.Privilege.note("auth"); } catch (Throwable ignored) {}
        return 0; // PERMISSION_GRANTED
    }

    @Override
    public IRemoteProcess newProcess(String[] cmd, String[] env, String dir) {
        /* w71: run in the sandbox fake-command layer with the
         * server identity (shell, or root when Root is on).
         * Unknown commands answer 127, not a fake success. */
        try { husk.Privilege.note("process"); } catch (Throwable ignored) {}
        String[] r = husk.Privilege.run(
                cmd == null ? new String[0] : cmd, serverUid());
        int code;
        try { code = Integer.parseInt(r[0]); }
        catch (Exception e) { code = 127; }
        return new RemoteProcess(dataDir, code, r[1], r[2]);
    }

    @Override
    public String getSELinuxContext() {
        return serverUid() == 0 ? "u:r:su:s0" : "u:r:shell:s0";
    }

    @Override
    public String getSystemProperty(String name, String defaultValue) {
        try {
            return android.os.SystemProperties.get(name, defaultValue);
        } catch (Throwable t) {
            return defaultValue;
        }
    }

    @Override
    public void setSystemProperty(String name, String value) {
        try { android.os.SystemProperties.set(name, value); }
        catch (Throwable ignored) {}
    }

    @Override
    public int addUserService(IShizukuServiceConnection conn, Bundle args) {
        /* w71: try to instantiate the guest's user-service class
         * in-process (same sandbox); Komi's installer keeps the
         * shim below when instantiation is not possible. */
        try { husk.Privilege.note("userService"); }
        catch (Throwable ignored) {}
        IBinder service = instantiateUserService(args);
        if (service == null)
            service = new ShizukuInstallerService(dataDir);
        try {
            conn.connected(service);
        } catch (Exception e) {
            return -1;
        }
        int version = 1;
        try {
            if (args != null)
                version = args.getInt(
                        "shizuku:user-service-arg-version", 1);
        } catch (Throwable ignored) {}
        return version;
    }

    private IBinder instantiateUserService(Bundle args) {
        try {
            if (args == null) return null;
            Object component = args.get(
                    "shizuku:user-service-arg-component");
            String className = null;
            if (component instanceof android.content.ComponentName)
                className = ((android.content.ComponentName) component)
                        .getClassName();
            else if (component instanceof String)
                className = (String) component;
            if (className == null || className.isEmpty()) return null;
            ClassLoader loader = Thread.currentThread()
                    .getContextClassLoader();
            Class<?> cls = loader != null
                    ? Class.forName(className, true, loader)
                    : Class.forName(className);
            Object instance;
            try {
                instance = cls.getConstructor(android.content.Context.class)
                        .newInstance((Object) null);
            } catch (NoSuchMethodException e) {
                instance = cls.getDeclaredConstructor().newInstance();
            }
            if (instance instanceof IBinder) return (IBinder) instance;
            if (instance instanceof android.os.IInterface)
                return ((android.os.IInterface) instance).asBinder();
            return null;
        } catch (Throwable t) {
            return null;
        }
    }

    @Override
    public int removeUserService(IShizukuServiceConnection conn, Bundle args) {
        return 0;
    }

    @Override
    public void requestPermission(int requestCode) {
        try { husk.Privilege.note("auth"); } catch (Throwable ignored) {}
        // 容器内不需要用户另行授权：直接回已授予。
        if (app == null) return;
        Bundle data = new Bundle();
        data.putBoolean("shizuku:request-permission-reply-allowed", true);
        data.putBoolean("shizuku:request-permission-reply-is-onetime", false);
        try {
            app.dispatchRequestPermissionResult(requestCode, data);
        } catch (Exception ignored) {
        }
    }

    @Override
    public boolean checkSelfPermission() {
        try { husk.Privilege.note("auth"); } catch (Throwable ignored) {}
        return true;
    }

    @Override
    public boolean shouldShowRequestPermissionRationale() {
        return false;
    }

    @Override
    public void attachApplication(IShizukuApplication application, Bundle args) {
        deliverBind(application);
    }

    @Override
    public void exit() {
    }

    @Override
    public void attachUserService(IBinder binder, Bundle options) {
    }

    @Override
    public void dispatchPackageChanged(android.content.Intent intent) {
    }

    @Override
    public boolean isHidden(int uid) {
        return false;
    }

    @Override
    public void dispatchPermissionConfirmationResult(int requestUid, int requestPid, int requestCode, Bundle data) {
    }

    @Override
    public int getFlagsForUid(int uid, int mask) {
        return 0;
    }

    @Override
    public void updateFlagsForUid(int uid, int mask, int value) {
    }
}
