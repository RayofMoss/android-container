package androidcontainer.shizuku;

import android.os.Binder;
import android.os.IBinder;
import android.os.ParcelFileDescriptor;
import java.io.File;
import java.io.FileOutputStream;
import moe.shizuku.server.IRemoteProcess;

/* w71: Shizuku newProcess result. The command already ran in
 * the sandbox fake-command layer (synchronous); stdout/stderr
 * are served from temp files in guest data, stdin is a
 * discard file. Interactive/long-running processes are not
 * simulated — alive() is false and waitFor() returns at once.
 * That limit is stated in the report, not hidden. */
public class RemoteProcess extends Binder implements IRemoteProcess {
    private final int exitCode;
    private final ParcelFileDescriptor input;
    private final ParcelFileDescriptor output;
    private final ParcelFileDescriptor error;

    public RemoteProcess(String dataDir, int exitCode,
                         String stdout, String stderr) {
        this.exitCode = exitCode;
        attachInterface(this, "moe.shizuku.server.IRemoteProcess");
        input = filePfd(dataDir, stdout,
                        ParcelFileDescriptor.MODE_READ_ONLY);
        error = filePfd(dataDir, stderr,
                        ParcelFileDescriptor.MODE_READ_ONLY);
        output = filePfd(dataDir, "",
                         ParcelFileDescriptor.MODE_WRITE_ONLY
                                 | ParcelFileDescriptor.MODE_CREATE
                                 | ParcelFileDescriptor.MODE_TRUNCATE);
    }

    private static ParcelFileDescriptor filePfd(String dataDir,
                                                String content,
                                                int mode) {
        try {
            File dir = new File(
                    dataDir == null || dataDir.isEmpty()
                            ? "/data" : dataDir, "cache");
            dir.mkdirs();
            File f = File.createTempFile("shizuku-proc-", ".tmp",
                                         dir);
            if ((mode & ParcelFileDescriptor.MODE_READ_WRITE)
                    == ParcelFileDescriptor.MODE_READ_ONLY) {
                FileOutputStream out = new FileOutputStream(f);
                out.write(content == null
                        ? new byte[0]
                        : content.getBytes("UTF-8"));
                out.close();
            }
            return ParcelFileDescriptor.open(f, mode);
        } catch (Exception e) {
            return null;
        }
    }

    public IBinder asBinder() { return this; }
    public ParcelFileDescriptor getOutputStream() { return output; }
    public ParcelFileDescriptor getInputStream() { return input; }
    public ParcelFileDescriptor getErrorStream() { return error; }
    public int waitFor() { return exitCode; }
    public int exitValue() { return exitCode; }
    public void destroy() {}
    public boolean alive() { return false; }
    public boolean waitForTimeout(long timeout, String unit) {
        return true;
    }
}
