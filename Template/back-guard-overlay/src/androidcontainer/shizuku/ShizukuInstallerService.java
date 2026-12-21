// ShizukuInstallerService.java — Komi 安装流程的服务端。
//
// Komi 调 installPackage(PFD, fileSize, installerPackageName) 时，
// 这里把 PFD 里的 APK 字节落到 <容器>/shizuku/incoming-<uuid>.apk，
// 写一个 install-req-<uuid>.txt 请求文件，再等 Swift 层（0.5 秒轮询）
// 收编进应用库后写回 install-res-<uuid>.txt（"0" 成功 / "-1" 失败）。
// 等待上限 120 秒（正常 2–3 秒）；超时回 -1，Komi 回退 SilentInstaller。
// uninstallPackage 同理（uninstall-req-*/uninstall-res-*）。
// 全是纯 Java 文件操作，不需要 JNI native 注册（dvm_intrinsic 没有
// 运行包注册口子，见 REPORT-2.0.0.md）。
package androidcontainer.shizuku;

import android.os.Binder;
import android.os.IBinder;
import android.os.ParcelFileDescriptor;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.FileWriter;
import java.io.InputStream;
import java.io.OutputStream;
import zed.rainxch.core.data.services.shizuku.IShizukuInstallerService;

public class ShizukuInstallerService extends Binder implements IShizukuInstallerService {
    public static final String DESCRIPTOR =
            "zed.rainxch.core.data.services.shizuku.IShizukuInstallerService";

    private final String dataDir;

    public ShizukuInstallerService(String dataDir) {
        this.dataDir = dataDir;
        attachInterface(this, DESCRIPTOR);
    }

    @Override
    public IBinder asBinder() {
        return this;
    }

    @Override
    public int installPackage(ParcelFileDescriptor pfd, long fileSize, String installerPackageName) {
        if (pfd == null) return -1;
        try {
            File dir = new File(dataDir, "shizuku");
            dir.mkdirs();
            String uuid = java.util.UUID.randomUUID().toString();
            File apk = new File(dir, "incoming-" + uuid + ".apk");
            InputStream in = new ParcelFileDescriptor.AutoCloseInputStream(pfd);
            OutputStream out = new FileOutputStream(apk);
            byte[] buf = new byte[65536];
            long total = 0;
            int n;
            while ((n = in.read(buf)) >= 0) {
                out.write(buf, 0, n);
                total += n;
            }
            out.close();
            in.close();
            if (fileSize > 0 && total != fileSize) return -1;
            File req = new File(dir, "install-req-" + uuid + ".txt");
            FileWriter w = new FileWriter(req);
            w.write("apk=" + apk.getAbsolutePath() + "\n");
            w.write("size=" + total + "\n");
            w.write("installer=" + installerPackageName + "\n");
            w.close();
            File res = new File(dir, "install-res-" + uuid + ".txt");
            for (int i = 0; i < 480; i++) {
                if (res.exists()) return "0".equals(readAll(res).trim()) ? 0 : -1;
                Thread.sleep(250);
            }
            return -1;
        } catch (Exception e) {
            return -1;
        }
    }

    @Override
    public int uninstallPackage(String packageName) {
        try {
            File dir = new File(dataDir, "shizuku");
            dir.mkdirs();
            String uuid = java.util.UUID.randomUUID().toString();
            File req = new File(dir, "uninstall-req-" + uuid + ".txt");
            FileWriter w = new FileWriter(req);
            w.write("package=" + packageName + "\n");
            w.close();
            File res = new File(dir, "uninstall-res-" + uuid + ".txt");
            for (int i = 0; i < 120; i++) {
                if (res.exists()) return "0".equals(readAll(res).trim()) ? 0 : -1;
                Thread.sleep(250);
            }
            return -1;
        } catch (Exception e) {
            return -1;
        }
    }

    @Override
    public void destroy() {
    }

    private static String readAll(File f) throws java.io.IOException {
        FileInputStream in = new FileInputStream(f);
        byte[] buf = new byte[(int) f.length()];
        int off = 0;
        int n;
        while (off < buf.length && (n = in.read(buf, off, buf.length - off)) >= 0) off += n;
        in.close();
        return new String(buf, 0, off, "UTF-8");
    }
}
