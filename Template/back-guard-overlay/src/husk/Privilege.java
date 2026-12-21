/*
 * Privilege.java — w71 built-in Shizuku + root simulation
 * (guest side). Switches are set by the template before launch
 * and read through the native flags; both default off, in
 * which case Shizuku service is absent and su does not exist
 * (w56 behaviour). Everything is container-sandbox only.
 * Proof line src=overlay-0e04bc77.
 */
package husk;

import android.os.IBinder;

public final class Privilege {
    private Privilege() {}

    public static native int flags();
    public static native void note(String kind);
    public static native void logProof();
    /** "codestdoutstderr" */
    public static native String exec(String[] cmd, int uid);
    public static native IBinder systemService(String name);
    public static native String serviceList();

    public static boolean shizukuOn() {
        try { return (flags() & 1) != 0; }
        catch (Throwable t) { return false; }
    }

    public static boolean rootOn() {
        try { return (flags() & 2) != 0; }
        catch (Throwable t) { return false; }
    }

    private static androidcontainer.shizuku.ShizukuCompatService sShizuku;

    /** The local Shizuku binder, or null when the switch is off. */
    public static synchronized IBinder shizukuBinder() {
        if (!shizukuOn()) return null;
        if (sShizuku == null) {
            String dataDir = "";
            try { dataDir = Native.dataDir(); } catch (Throwable ignored) {}
            sShizuku = new androidcontainer.shizuku.ShizukuCompatService(
                    dataDir == null ? "" : dataDir);
        }
        return sShizuku;
    }

    /** Startup proof: guest dex loaded, switches, ServiceManager
     *  usable (the old IServiceManager NPE), Shizuku ping when on.
     *  Never throws into AppRunner. */
    public static void proof() {
        int sm = 0, ping = 0;
        try {
            sm = android.os.ServiceManager.getService("activity") != null
                    ? 1 : 0;
        } catch (Throwable ignored) {}
        try {
            IBinder b = shizukuBinder();
            ping = b != null && b.pingBinder() ? 1 : 0;
        } catch (Throwable ignored) {}
        android.util.Log.i("Husk",
                "privilege-guest: shizuku=" + (shizukuOn() ? 1 : 0)
                + " root=" + (rootOn() ? 1 : 0)
                + " sm=" + sm + " shizukuPing=" + ping
                + " src=overlay-0e04bc77");
        try { logProof(); } catch (Throwable ignored) {}
    }

    /** Run a command with a simulated identity; returns
     *  {exitCode, stdout, stderr}. */
    public static String[] run(String[] cmd, int uid) {
        try {
            String r = exec(cmd, uid);
            if (r != null) {
                String[] parts = r.split("\u0001", 3);
                if (parts.length == 3) return parts;
            }
        } catch (Throwable ignored) {}
        return new String[] {"127", "", "not found\n"};
    }
}
