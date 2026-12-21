/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * W51: guest permission bridge. Shadow classes (Activity,
 * ContextImpl, LocationManager, NotificationManager,
 * AudioRecord, AppRunner) call here; natives gate on the
 * switch mask and forward to the template's iOS system
 * authorization + data paths. src=overlay-0e04bc77 in logs proves
 * this dex is the loaded one.
 */
package husk;

public final class Permissions {
    private Permissions() {}

    public static native int mask();
    public static native int check(String permission);
    public static native int requestOne(String permission);
    public static native int status(String permission);
    public static native double[] location();
    public static native int notify(String ident, String title, String body);
    public static native void cancelNotify(String ident, int all);
    public static native int micStart(int sampleRate, int channels);
    public static native int micRead(byte[] buf, int off, int len);
    public static native void micStop();
    public static native long micSamples();
    public static native String capture(int kind, String outPath);
    public static native void logProof();

    private static long sCheck, sReq, sGrant, sDeny;

    public static int checkSafe(String p) {
        try {
            int r = check(p);
            sCheck++;
            return r;
        } catch (Throwable t) {
            return 0;
        }
    }

    /** Blocks the calling thread on the iOS prompt; callers
     *  run this off the guest main thread. */
    public static int[] requestAll(String[] perms) {
        int[] r = new int[perms.length];
        for (int i = 0; i < perms.length; i++) {
            try {
                r[i] = requestOne(perms[i]);
            } catch (Throwable t) {
                r[i] = -1;
            }
            sReq++;
            if (r[i] == 0) sGrant++; else sDeny++;
        }
        android.util.Log.i("Husk", "perm-guest: req=" + sReq
                + " grant=" + sGrant + " deny=" + sDeny
                + " check=" + sCheck + " mask=" + safeMask()
                + " src=overlay-0e04bc77");
        try { logProof(); } catch (Throwable ignored) {}
        return r;
    }

    public static int safeMask() {
        try { return mask(); } catch (Throwable t) { return 1535; }
    }

    /** Activity.requestPermissions: prompt off main, result on main. */
    public static void requestThen(android.app.Activity a, int request,
                                   String[] perms) {
        final String[] ps = perms != null ? perms : new String[0];
        new Thread(() -> {
            final int[] r = requestAll(ps);
            a.runOnUiThread(() -> a.onRequestPermissionsResult(request, ps, r));
        }, "apkcontainer-perm").start();
    }

    /** AppRunner camera/pick: picker off main, result on main. */
    public static void captureThen(android.app.Activity caller, int request,
                                   int kind, String outPath,
                                   android.net.Uri output) {
        new Thread(() -> {
            String path = "";
            try { path = capture(kind, outPath); } catch (Throwable ignored) {}
            final String delivered = path != null ? path : "";
            if (caller == null || request < 0) return;
            caller.runOnUiThread(() -> {
                if (delivered.isEmpty()) {
                    caller.huskActivityResult(request,
                            android.app.Activity.RESULT_CANCELED, null);
                    return;
                }
                android.content.Intent result = new android.content.Intent();
                if (output != null) {
                    result.setData(output);
                } else {
                    result.setData(android.net.Uri.fromFile(
                            new java.io.File(delivered)));
                }
                if (kind == 0 && output == null) {
                    try {
                        android.graphics.Bitmap thumb =
                            android.graphics.BitmapFactory.decodeFile(delivered);
                        if (thumb != null) result.putExtra("data", thumb);
                    } catch (Throwable ignored) {}
                }
                caller.huskActivityResult(request,
                        android.app.Activity.RESULT_OK, result);
            });
        }, "apkcontainer-capture").start();
    }

    public static boolean rationale(String p) {
        try { return status(p) == 2; } catch (Throwable t) { return false; }
    }
}
