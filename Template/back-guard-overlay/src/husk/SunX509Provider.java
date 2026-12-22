package husk;

import java.security.Provider;
import java.security.Security;

/**
 * "SunX509" / "SunPKIX": the desktop SunJSSE names for the X.509
 * trust/key manager factories. Android's Conscrypt registers the same
 * factories as PKIX (alias X509) and has no SunX509, so an app ported
 * from desktop Java/.NET that asks TrustManagerFactory.getInstance(
 * "SunX509") dies before its first frame with NoSuchAlgorithmException
 * (com.zcs.virtgo, 2026-12-22). This provider only adds the missing
 * names, pointing at Conscrypt's own implementations; the default
 * algorithm stays PKIX and no trust decision changes.
 */
public final class SunX509Provider extends Provider {
    private static boolean sInstalled;

    public SunX509Provider() {
        super("SunX509Alias", 1.0, "SunX509/SunPKIX names for Conscrypt PKIX factories");
        put("TrustManagerFactory.SunX509",
            "com.android.org.conscrypt.TrustManagerFactoryImpl");
        put("TrustManagerFactory.SunPKIX",
            "com.android.org.conscrypt.TrustManagerFactoryImpl");
        put("KeyManagerFactory.SunX509",
            "com.android.org.conscrypt.KeyManagerFactoryImpl");
        put("KeyManagerFactory.SunPKIX",
            "com.android.org.conscrypt.KeyManagerFactoryImpl");
    }

    /** At start, beside KeyStoreProvider.install(): never throws. */
    public static synchronized void install() {
        if (sInstalled) return;
        sInstalled = true;
        try {
            if (Security.getProvider("SunX509Alias") == null)
                Security.addProvider(new SunX509Provider());
            android.util.Log.i("Husk",
                "tls: SunX509 alias installed (TrustManagerFactory/KeyManagerFactory"
                + " -> Conscrypt PKIX) src=overlay-0a894934");
        } catch (Throwable t) {
            android.util.Log.w("Husk", "SunX509 alias not installed: " + t);
        }
    }
}
