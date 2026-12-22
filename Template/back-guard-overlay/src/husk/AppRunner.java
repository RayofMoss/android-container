/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * W21 overlay copy of Husk's husk.AppRunner (core dex class shadowed by
 * back-guard-overlay.dex, which boots before the core dex and is always
 * loaded, independent of the GPU-count toggle).
 *
 * Behaviour is unchanged except for the left-edge back gesture (phase 5):
 * the back event is still dispatched normally first, so in-app navigation,
 * dialogs, popups and fragment back stacks consume it as before. Only if
 * that dispatch tries to finish the last/root activity is the finish
 * ignored, so swiping back at the root page does not close the app.
 * Explicit finish/finishAffinity/finishAll outside a back dispatch are
 * untouched, as is finishing a non-root activity.
 *
 * Haptic result is reported through husk.Native.vibrate: 30ms for a back
 * that was not root-ignored (the template maps that to a medium impact),
 * 10ms for a root back that was swallowed (light impact).
 */
package husk;

import android.app.Activity;
import android.app.Application;
import android.content.*;
import android.content.pm.ProviderInfo;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.KeyEvent;
import android.view.MotionEvent;
import java.util.ArrayList;

/**
 * Runs the app as ActivityThread would: the Application (with its content providers first), then the launcher activity, then the
 * main looper; activities started later go on a stack and come back off it as they finish. Input from Husk is delivered here.
 */
public final class AppRunner {
    private static final ArrayList<Activity> sStack = new ArrayList<>();
    private static Application sApp;
    private static Handler sHandler;
    private static final int[] ids = new int[16];
    private static final float[] xs = new float[16], ys = new float[16];
    private static int down;
    private static long downTime;
    private static boolean sPausedByHost;
    /* W21: >0 only while a phase-5 back event is being dispatched. */
    private static int sBackDispatchDepth;
    /* W32 input diagnostics */
    private static long sInDown, sInUp, sInCancel, sInMove, sInReject, sInHandled, sInUnhandled;
    /* W21: set when the current back dispatch tried to finish the root. */
    private static boolean sRootBackIgnored;
    /* w71: home (launcher/main) activity + back grace window.
     * Root back must never finish the home activity: finish is
     * intercepted on the finish path itself (Activity.finish
     * pre-check + here), including async finishes posted shortly
     * after a back dispatch, moveTaskToBack, and key-event BACK. */
    private static Activity sHomeActivity;
    private static String sLauncherClass;
    private static Intent sLauncherIntent;
    private static Manifest.Component sLauncherInfo;
    private static long sBackGraceUntilMs;
    private static boolean sHomeBroughtInWindow;
    private static int sBackInner, sBackHome, sBackStay;
    /* Triple stay-swipe exit (Moss): at home, 3 left swipes
     * within 3s of each other exit to Gnoix;
     * tap/inner/home/timeout resets. w71: classification is
     * per-dispatch sequenced (a fast next swipe must not
     * overwrite the previous swipe's root-ignored flags
     * before its delayed classification runs). */
    private static int sExitCount;
    private static long sExitLastMs, sLastTouchDownMs;
    private static int sBackSeq, sRootIgnoredSeq,
        sHomeBroughtSeq;

    /** Another APK is about to start: forget this app's activities, loader and factory. */
    public static void resetSession() {
        sWatchdogGen++;
        sStack.clear();
        sApp = null;
        sHandler = null;
        down = 0;
        downTime = 0;
        sPausedByHost = false;
        sBackDispatchDepth = 0;
        sRootBackIgnored = false;
        sHomeActivity = null;
        sLauncherClass = null;
        sLauncherIntent = null;
        sLauncherInfo = null;
        sBackGraceUntilMs = 0;
        sHomeBroughtInWindow = false;
        sBackInner = sBackHome = sBackStay = 0;
        sExitCount = 0; sExitLastMs = 0; sLastTouchDownMs = 0;
        sBackSeq = sRootIgnoredSeq = sHomeBroughtSeq = 0;
        /* W32 B4: input diagnostics are per-session; a previous
         * session's counts must not leak into the next one. */
        sInDown = sInUp = sInCancel = sInMove = 0;
        sInReject = sInHandled = sInUnhandled = 0;
        java.util.Arrays.fill(ids, 0);
        java.util.Arrays.fill(xs, 0f);
        java.util.Arrays.fill(ys, 0f);
        android.util.Log.d("Husk", "input: session reset (Java sIn counters cleared)");
        sLoader = null;
        sAdopted = null;
        sFactory = android.app.AppComponentFactory.DEFAULT;
        Looper.setInputSink(null);
        Manifest.reset();
    }

    private static ClassLoader sLoader;
    /** The app's class loader, as Android gives every app: a PathClassLoader over its APK and splits. Its classes say they come from
     *  it (Class.getClassLoader), and resources in the APKs are found through it. */
    public static ClassLoader classLoader() {
        // a packer's stub may have put a loader over the app's real code into LoadedApk.mClassLoader: components come from it
        ClassLoader swapped = android.app.LoadedApk.self().getClassLoader();
        if (swapped != baseClassLoader() && swapped != sAdopted) {
            sAdopted = swapped;
            Native.setAppClassLoader(swapped);
            Thread.currentThread().setContextClassLoader(swapped);
            android.util.Log.d("Husk", "the app installed a class loader of its own: " + swapped);
        }
        return swapped;
    }
    private static ClassLoader sAdopted;
    /** The loader the app was launched with (its APK and splits, or what its component factory gave). */
    public static ClassLoader baseClassLoader() { return sLoader != null ? sLoader : AppRunner.class.getClassLoader(); }
    private static void installClassLoader() {
        try {
            StringBuilder path = new StringBuilder(Native.apkPath());
            String[] splits = Native.splitPaths();
            if (splits != null) for (String sp : splits) path.append(java.io.File.pathSeparatorChar).append(sp);
            sLoader = (ClassLoader) Class.forName("dalvik.system.PathClassLoader").getConstructor(String.class, String.class, ClassLoader.class)
                    .newInstance(path.toString(), android.content.pm.ApplicationInfo.self().nativeLibraryDir, AppRunner.class.getClassLoader());
            Native.setAppClassLoader(sLoader);
            Thread.currentThread().setContextClassLoader(sLoader);
        } catch (Throwable t) { android.util.Log.w("Husk", "the app's class loader: " + t); }
    }

    /** android:appComponentFactory, as LoadedApk uses it: it may replace the class loader, then makes the app's components.
     *  Protectors decrypt the app's real code there ("Protected app component factory was not installed" otherwise), and
     *  androidx's CoreComponentFactory builds components through it. DEFAULT when the manifest names none. */
    private static android.app.AppComponentFactory sFactory = android.app.AppComponentFactory.DEFAULT;
    private static void installComponentFactory() {
        String f = Manifest.appComponentFactory;
        // androidx's CoreComponentFactory only builds components the default way (most AndroidX apps name it): leave those apps
        // on the path they have always taken
        if (f == null || f.isEmpty() || f.equals("androidx.core.app.CoreComponentFactory")) return;
        try {
            sFactory = (android.app.AppComponentFactory) Class.forName(f, true, classLoader()).newInstance();
            ClassLoader cl = sFactory.instantiateClassLoader(classLoader(), android.content.pm.ApplicationInfo.self());
            if (cl != null && cl != classLoader()) {
                sLoader = cl;
                Native.setAppClassLoader(cl);
                Thread.currentThread().setContextClassLoader(cl);
                android.util.Log.d("Husk", "component factory " + f + " gave the app a class loader of its own");
            }
        } catch (Throwable t) {
            android.util.Log.w("Husk", "component factory " + f + " did not start: " + t);
            sFactory = android.app.AppComponentFactory.DEFAULT;
        }
    }
    private static boolean usesFactory() { return sFactory != android.app.AppComponentFactory.DEFAULT; }

    public static void run(String activityClass, String applicationClass) throws Exception {
        android.webkit.MimeTypeMap.huskInstallDefault();
        KeyStoreProvider.install();
        SunX509Provider.install();
        Looper.prepareMainLooper();
        sHandler = new Handler(Looper.getMainLooper());
        /* as RuntimeInit: there is always a default handler (apps wrap it and call through). Android's kills the app; this one
           reports the exception and lets the thread end, as Husk did before. */
        if (Thread.getDefaultUncaughtExceptionHandler() == null) Thread.setDefaultUncaughtExceptionHandler(new UncaughtLogger());
        Manifest.read();
        installClassLoader();
        installComponentFactory();
        android.app.LoadedApk.self().huskSetClassLoader(baseClassLoader());
        ContextImpl base = ContextImpl.app();
        String appCls = applicationClass != null ? applicationClass : Manifest.applicationClass;
        Application app;
        try {
            if (appCls != null && usesFactory()) app = sFactory.instantiateApplication(classLoader(), appCls);
            else app = appCls != null ? (Application) Class.forName(appCls, true, classLoader()).newInstance() : new Application();
        }
        catch (ClassNotFoundException e) { android.util.Log.w("Husk", "no application class " + appCls); app = new Application(); }
        sApp = app;
        android.app.ActivityThread.huskBind(app);
        Application.huskSet(app);
        ContextImpl.setApplication(app);
        app.huskAttach(base);
        /* w71: Shizuku/root proof before providers, so a
         * ShizukuProvider sees the service state in the log.
         * Never throws into startup. */
        try { Privilege.proof(); } catch (Throwable ignored) {}
        installProviders(app);
        Looper.setInputSink(AppRunner::deliver);
        applyInsets();
        try {
            app.onCreate();
        } catch (Throwable t) {
            /* w71: in-process guest restart re-runs
             * Application.onCreate with guest statics still
             * alive (Koin GlobalContext already started);
             * the throw killed the main thread before the
             * first frame (crash-before-frame, swaps=0).
             * Log and continue to the launcher activity:
             * the previous DI graph is still registered. */
            android.util.Log.e("Husk",
                "back: application onCreate threw, "
                + "continuing to launcher: " + t);
            android.util.Log.i("Husk",
                "boot: stage=app-oncreate result=threw "
                + "src=overlay-0a894934");
        }
        /* as the system after boot: receivers in the manifest hear the device is up and the user is present, so WorkManager
           and the app's own start-up jobs run before the first activity */
        Broadcasts.send(app, new Intent(Intent.ACTION_BOOT_COMPLETED), true);
        Broadcasts.send(app, new Intent(Intent.ACTION_LOCKED_BOOT_COMPLETED), true);
        Broadcasts.send(app, new Intent("android.intent.action.USER_UNLOCKED"), true);
        Manifest.Component launcher = Manifest.activity(activityClass);
        Intent main = new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER);
        // started through the launcher's alias, the activity's component is the alias (Android compares that, not the class, when
        // the app later starts the target by name: LinkedIn's MainActivity starts a new one of itself and finishes)
        Manifest.Component entry = Manifest.launcher();
        String startedAs = entry != null && "activity-alias".equals(entry.kind) && activityClass.equals(entry.parentActivity) ? entry.name : activityClass;
        main.setComponent(new ComponentName(Native.packageName(), startedAs));
        main.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        sLauncherClass = activityClass;
        sLauncherIntent = main;
        sLauncherInfo = launcher;
        /* First-frame watchdog starts BEFORE launch: a guest
         * blocked inside onCreate/onResume (Kazumi: Flutter
         * plugin registration, poll=0, frames=0) never reaches
         * Looper.loop, so a watchdog started after launch --
         * and one requiring heartbeat/frame > 0 -- is blind
         * exactly there. */
        startFreezeWatchdog();
        sHomeActivity = launch(activityClass, main, null, -1, launcher);
        stage("looper");
        Looper.loop();
    }
    public static Application application() { Application a = android.app.ActivityThread.currentActivityThread().huskInitialApplication(); return a != null ? a : sApp; }
    /** LoadedApk.makeApplication: the app's Application class (or the plain one) made through the loader and attached, not created
     *  (whoever asked calls onCreate, as Instrumentation.callApplicationOnCreate does). */
    public static Application makeApplication(String cls, ClassLoader loader) {
        Application app;
        try {
            if (cls == null || cls.isEmpty()) app = new Application();
            else if (usesFactory()) app = sFactory.instantiateApplication(loader, cls);
            else app = (Application) Class.forName(cls, true, loader).newInstance();
        } catch (Throwable t) {
            android.util.Log.w("Husk", "makeApplication " + cls + ": " + t);
            app = new Application();
        }
        if (app.getBaseContext() == null) app.huskAttach(ContextImpl.app());
        android.app.ActivityThread.currentActivityThread().huskAddApplication(app);
        return app;
    }
    static final class UncaughtLogger implements Thread.UncaughtExceptionHandler {
        public void uncaughtException(Thread t, Throwable e) {
            android.util.Log.e("AndroidRuntime", "FATAL EXCEPTION: " + t.getName(), e);
            if (t == Looper.getMainLooper().getThread()) { if (e instanceof RuntimeException) throw (RuntimeException) e; if (e instanceof Error) throw (Error) e; throw new RuntimeException(e); }
        }
    }

    private static void installProviders(Application app) {
        /* as ActivityThread: providers with a higher initOrder first (Reddit builds its object graph in one that the startup
           initializers then wait for), the rest in manifest order */
        java.util.ArrayList<Manifest.Component> ordered = new java.util.ArrayList<>(Manifest.providers);
        java.util.Collections.sort(ordered, (x, y) -> Integer.compare(y.initOrder, x.initOrder));
        for (Manifest.Component p : ordered) {
            if (!p.enabled) continue;
            try {
                ContentProvider cp = usesFactory() ? sFactory.instantiateProvider(classLoader(), p.name)
                        : (ContentProvider) Class.forName(p.name, true, classLoader()).newInstance();
                ProviderInfo info = new ProviderInfo();
                info.name = p.name; info.authority = p.authorities; info.packageName = Native.packageName(); info.exported = p.exported; info.metaData = p.metaData; info.grantUriPermissions = p.grantUriPermissions;
                info.applicationInfo = app.getApplicationInfo();
                cp.attachInfo(app, info);
                ContentResolver.register(p.authorities, cp);
            } catch (Throwable t) {
                android.util.Log.w("Husk", "content provider " + p.name + " did not start: " + t);
            }
        }
    }

    // ---- activities
    public static int stackSize() { return sStack.size(); }
    public static Activity top() { return sStack.isEmpty() ? null : sStack.get(sStack.size() - 1); }
    public static CharSequence appLabel(Context c) {
        try { if (Manifest.appLabel != 0) return c.getResources().getText(Manifest.appLabel); } catch (Exception e) {}
        return Native.packageName();
    }
    static Activity launch(String cls, Intent intent, Activity caller, int request, Manifest.Component info) throws Exception {
        android.util.Log.d("Husk", "launch " + cls);
        Activity prev = top();
        Activity a = usesFactory() ? sFactory.instantiateActivity(classLoader(), cls, intent) : (Activity) Class.forName(cls, true, classLoader()).newInstance();
        ContextImpl base = ContextImpl.forActivity();
        a.huskAttach(base, sApp, intent, info, caller, request);
        if (prev != null && prev.isResumedHusk()) prev.huskPause();
        sStack.add(a);
        a.huskCreate(null);
        if (!a.isFinishing()) { a.huskStart(); a.huskResume(); }
        if (prev != null && !a.isFinishing()) {
            final Activity p = prev;
            // the one below stops once the new one covers it (a translucent or floating window leaves it visible)
            if (!a.getWindow().isFloating()) p.huskStop();
        }
        return a;
    }
    /** The component an activity was started as: its class, or the alias it was reached through. */
    private static String startedAs(Activity a) {
        Intent i = a.getIntent();
        return i != null && i.getComponent() != null ? i.getComponent().getClassName() : a.getClass().getName();
    }
    /** Context.startActivity: an activity of the app's own, or something the host can open (a web page, mail, the store). */
    public static void startActivity(Context from, Intent i, int request, Bundle opts) {
        Manifest.Component c = Manifest.resolve(i);
        android.util.Log.d("Husk", "startActivity " + i + (c != null ? " -> " + c.name : " (not an activity of this app)"));
        if (c != null) {
            final Activity caller = from instanceof Activity ? (Activity) from : top();
            final Intent intent = new Intent(i);
            if (intent.getComponent() == null) intent.setComponent(new ComponentName(Native.packageName(), c.name));
            sHandler.post(() -> {
                try {
                    if ((intent.getFlags() & Intent.FLAG_ACTIVITY_CLEAR_TOP) != 0) {
                        for (int k = sStack.size() - 1; k >= 0; k--) if (startedAs(sStack.get(k)).equals(intent.getComponent().getClassName())) {
                            Activity existing = sStack.get(k);
                            while (top() != existing) finishNow(top(), false);
                            existing.setIntent(intent);
                            existing.huskActivityResult(-1, 0, null);
                            if (!existing.isResumedHusk()) { existing.huskRestart(); existing.huskStart(); existing.huskResume(); }
                            return;
                        }
                    }
                    if ((intent.getFlags() & 0x20000000 /* SINGLE_TOP */) != 0 || c.launchMode == 1) {
                        Activity t = top();
                        if (t != null && !t.isFinishing() && startedAs(t).equals(intent.getComponent().getClassName())) { t.huskNewIntent(intent); return; }
                    }
                    // an <activity-alias> starts the activity it names; the intent keeps the alias as its component, as on Android
                    launch("activity-alias".equals(c.kind) && c.parentActivity != null ? c.parentActivity : c.name, intent, caller, request, c);
                } catch (Throwable t) {
                    android.util.Log.e("Husk", "starting " + c.name + " failed", t);
                    if (t instanceof RuntimeException) throw (RuntimeException) t;
                    throw new RuntimeException(t);
                }
            });
            return;
        }
        android.net.Uri u = i.getData();
        String action = i.getAction();
        if (u != null && (Intent.ACTION_VIEW.equals(action) || Intent.ACTION_SENDTO.equals(action) || action == null || "android.intent.action.DIAL".equals(action))) {
            String s = u.toString();
            if (s.startsWith("market://")) s = "https://play.google.com/store/apps/" + s.substring(9);
            Native.openUrl(s);
            return;
        }
        if (Intent.ACTION_SEND.equals(action)
                || Intent.ACTION_SEND_MULTIPLE.equals(action)) {
            new Thread(() -> Full.shareIntent(i),
                       "apkcontainer-share").start();
            return;
        }
        if ("android.intent.action.CHOOSER".equals(action)) {
            Intent inner = null;
            try { inner = i.getParcelableExtra("android.intent.extra.INTENT"); }
            catch (Throwable ignored) {}
            if (inner != null) { startActivity(from, inner, request, opts); return; }
        }
        if ("android.media.action.VIDEO_CAPTURE".equals(action)) {
            final Activity caller = from instanceof Activity ? (Activity) from : top();
            new Thread(() -> {
                String out = "";
                try {
                    android.net.Uri output = i.getParcelableExtra("output");
                    if (output != null && output.getPath() != null) out = output.getPath();
                } catch (Throwable ignored) {}
                String path = Full.videoCapture(out);
                if (caller != null && request >= 0) {
                    Intent data = new Intent();
                    if (path != null) data.setData(android.net.Uri.fromFile(new java.io.File(path)));
                    final int rc = path != null ? Activity.RESULT_OK : Activity.RESULT_CANCELED;
                    sHandler.post(() -> caller.huskActivityResult(request, rc, data));
                }
            }, "apkcontainer-videocapture").start();
            return;
        }
        if ("android.intent.action.CREATE_DOCUMENT".equals(action)) {
            final Activity caller = from instanceof Activity ? (Activity) from : top();
            new Thread(() -> {
                android.net.Uri uri = Full.createDocument(i);
                if (caller != null && request >= 0) {
                    Intent data = new Intent();
                    if (uri != null) data.setData(uri);
                    final int rc = uri != null ? Activity.RESULT_OK : Activity.RESULT_CANCELED;
                    sHandler.post(() -> caller.huskActivityResult(request, rc, data));
                }
            }, "apkcontainer-createdoc").start();
            return;
        }
        if (Intent.ACTION_INSERT.equals(action) && i.getData() != null
                && Full.isCalendarUri(i.getData())) {
            new Thread(() -> Full.calendarInsertIntent(i),
                       "apkcontainer-calinsert").start();
            return;
        }
        if ("android.speech.action.RECOGNIZE_SPEECH".equals(action)) {
            final Activity caller = from instanceof Activity ? (Activity) from : top();
            new Thread(() -> {
                final java.util.List<String> results =
                    new java.util.ArrayList<>();
                final Object lock = new Object();
                android.speech.SpeechRecognizer sr =
                    android.speech.SpeechRecognizer.createSpeechRecognizer(null);
                sr.setRecognitionListener(new android.speech.RecognitionListener() {
                    public void onReadyForSpeech(android.os.Bundle b) {}
                    public void onBeginningOfSpeech() {}
                    public void onRmsChanged(float v) {}
                    public void onBufferReceived(byte[] b) {}
                    public void onEndOfSpeech() {}
                    public void onError(int e) { synchronized (lock) { lock.notifyAll(); } }
                    public void onResults(android.os.Bundle b) {
                        java.util.List<String> r = b.getStringArrayList(
                            android.speech.SpeechRecognizer.RESULTS_RECOGNITION);
                        if (r != null) results.addAll(r);
                        synchronized (lock) { lock.notifyAll(); }
                    }
                    public void onPartialResults(android.os.Bundle b) {}
                    public void onEvent(int t, android.os.Bundle b) {}
                });
                sr.startListening(i);
                synchronized (lock) {
                    try { lock.wait(30000); } catch (Throwable ignored) {}
                }
                if (caller != null && request >= 0) {
                    Intent data = new Intent();
                    data.putStringArrayListExtra(
                        android.speech.RecognizerIntent.EXTRA_RESULTS,
                        new java.util.ArrayList<>(results));
                    final int rc = results.isEmpty()
                        ? Activity.RESULT_CANCELED : Activity.RESULT_OK;
                    sHandler.post(() -> caller.huskActivityResult(request, rc, data));
                }
            }, "apkcontainer-recognize").start();
            return;
        }
        /* W51: camera capture + image pick through iOS
         * UIImagePickerController/PHPicker. Camera2/Camera1
         * preview streams are NOT wired (see REPORT-W51). */
        boolean imageCapture = "android.media.action.IMAGE_CAPTURE".equals(action)
                || "android.media.action.IMAGE_CAPTURE_SECURE".equals(action);
        boolean allowMultiple = i.getBooleanExtra(
                "android.intent.extra.ALLOW_MULTIPLE", false);
        boolean imagePick = (Intent.ACTION_PICK.equals(action)
                || Intent.ACTION_GET_CONTENT.equals(action)
                || Intent.ACTION_OPEN_DOCUMENT.equals(action))
                && i.getType() != null && i.getType().startsWith("image/")
                && !allowMultiple;
        if (imageCapture || imagePick) {
            final Activity caller = from instanceof Activity ? (Activity) from : top();
            final int kind = imageCapture ? 0 : 1;
            String outPath = "";
            android.net.Uri output = null;
            try { output = i.getParcelableExtra("output"); } catch (Throwable ignored) {}
            if (output != null && "file".equals(output.getScheme())
                    && output.getPath() != null) outPath = output.getPath();
            Permissions.captureThen(caller, request, kind, outPath, output);
            return;
        }
        if (Documents.handles(i)) {
            final Activity caller = from instanceof Activity ? (Activity) from : top();
            sHandler.post(() -> Documents.pick(caller, i, request));
            return;
        }
        /* a screen of the system's (the account chooser, Settings pages, the permission dialog): Husk has none of them -- asked for a
           result, the caller hears the user backed out, as it would on a phone; otherwise nothing opens */
        String pkg = i.getComponent() != null ? i.getComponent().getPackageName() : i.getPackage();
        boolean system = "android".equals(pkg) || "com.android.settings".equals(pkg) || "com.android.permissioncontroller".equals(pkg)
            || (action != null && (action.startsWith("android.settings.") || action.startsWith("android.provider.Settings")))
            // the platform's own dialogs (turn on Bluetooth, NFC, device admin, the camera, request a role...): a phone always has
            // a screen for these; Husk has none, so the caller hears the user said no (#170: SwagCycle asked for Bluetooth)
            || (action != null && action.startsWith("android.") && pkg == null && i.getComponent() == null);
        if (system) {
            final Activity caller = from instanceof Activity ? (Activity) from : top();
            if (request >= 0 && caller != null) sHandler.post(() -> caller.huskActivityResult(request, Activity.RESULT_CANCELED, null));
            return;
        }
        throw new ActivityNotFoundException("No Activity found to handle " + i);
    }
    /* w71: true while a back dispatch is running or within the
     * grace window after it (async finish posted by app code,
     * e.g. a back callback that posts finish() to a handler). */
    private static boolean backActiveOrGrace() {
        return sBackDispatchDepth > 0
            || SystemClock.uptimeMillis() <= sBackGraceUntilMs;
    }
    private static boolean isHome(Activity a) {
        return a != null && (a == sHomeActivity
            || (sLauncherClass != null
                && sLauncherClass.equals(a.getClass().getName())));
    }
    /** Finish-path intercept, called by Activity.finish() BEFORE
     * mFinished is set: root/home finish from a back is swallowed
     * and the home activity is brought to front + redrawn. */
    public static boolean shouldIgnoreFinish(Activity a) {
        if (!backActiveOrGrace() || a == null || top() != a) return false;
        if (sStack.size() != 1 && !isHome(a)) return false;
        onRootFinishIgnored(a);
        return true;
    }
    private static void onRootFinishIgnored(Activity a) {
        sRootBackIgnored = true;
        sRootIgnoredSeq = sBackSeq;
        clearFinished(a);
        bringHome("finish");
        android.util.Log.i("Husk",
            "back: root finish ignored, home kept level="
            + (sStack.size() <= 1 ? "stay" : "home")
            + " stack=" + sStack.size() + " src=overlay-0a894934");
    }
    private static void clearFinished(Activity a) {
        try {
            java.lang.reflect.Field f =
                Activity.class.getDeclaredField("mFinished");
            f.setAccessible(true);
            f.setBoolean(a, false);
        } catch (Throwable t) {
            android.util.Log.w("Husk",
                "back: could not clear mFinished: " + t);
        }
    }
    /** Bring the home activity to front: pop activities above it,
     * resume it, force a redraw. Stack empty: relaunch launcher. */
    public static void bringHome(String why) {
        sHomeBroughtInWindow = true;
        sHomeBroughtSeq = sBackSeq;
        if (sStack.isEmpty()) {
            relaunchHome(why);
            return;
        }
        Activity home = sHomeActivity;
        if (home == null || !sStack.contains(home)) {
            home = sStack.get(0);
            sHomeActivity = home;
        }
        while (top() != null && top() != home) finishNow(top(), false);
        clearFinished(home);
        if (!home.isResumedHusk()) {
            if (!home.huskVisible()) { home.huskRestart(); home.huskStart(); }
            home.huskResume();
        }
        try {
            android.view.View decor =
                home.getWindow().peekDecorView();
            if (decor != null) {
                decor.requestLayout();
                decor.invalidate();
            }
        } catch (Throwable ignored) {}
    }
    private static void relaunchHome(String why) {
        if (sLauncherClass == null || sHandler == null) return;
        android.util.Log.i("Husk",
            "back: level=home relaunch=1 why=" + why
            + " stack=0 src=overlay-0a894934");
        sHandler.post(() -> {
            if (!sStack.isEmpty()) return;
            try {
                Intent main = sLauncherIntent != null
                    ? new Intent(sLauncherIntent)
                    : new Intent(Intent.ACTION_MAIN)
                        .addCategory(Intent.CATEGORY_LAUNCHER);
                sHomeActivity = launch(sLauncherClass, main, null, -1,
                                       sLauncherInfo);
            } catch (Throwable t) {
                android.util.Log.e("Husk",
                    "back: relaunch home failed", t);
            }
        });
    }
    /* W21/w71: root finish from back is ignored (see above). */
    private static boolean ignoreRootFinishFromBack(Activity a) {
        if (!backActiveOrGrace() || a == null || top() != a) return false;
        if (sStack.size() != 1 && !isHome(a)) return false;
        onRootFinishIgnored(a);
        return true;
    }
    /** Activity.finish: the one below comes back (with the result when it asked for one). */
    public static void finish(Activity a) {
        if (ignoreRootFinishFromBack(a)) return;
        sHandler.post(() -> {
            /* Re-check at execution: an async finish that lands in
             * the back grace window must not empty the stack. */
            if (ignoreRootFinishFromBack(a)) return;
            finishNow(a, true);
        });
    }
    /** moveTaskToBack from a root back must not exit the session. */
    public static boolean moveTaskToBack(Activity a) {
        if (backActiveOrGrace() && (isHome(a) || sStack.size() <= 1)) {
            sRootBackIgnored = true;
            sRootIgnoredSeq = sBackSeq;
            bringHome("moveTaskToBack");
            android.util.Log.i("Husk",
                "back: moveTaskToBack ignored, home kept level=stay"
                + " stack=" + sStack.size() + " src=overlay-0a894934");
            return true;
        }
        Native.exit();
        return true;
    }
    private static void finishNow(Activity a, boolean resumeBelow) {
        android.util.Log.d("Husk", "finish " + a.getClass().getName());
        int idx = sStack.indexOf(a);
        if (idx < 0) return;
        boolean wasTop = idx == sStack.size() - 1;
        if (a.isResumedHusk()) a.huskPause();
        sStack.remove(idx);
        Activity below = top();
        /* Splash/login (home) finished after starting main: the
         * new top becomes home, so root back stops there. */
        if (a == sHomeActivity && below != null) sHomeActivity = below;
        if (wasTop && below != null && resumeBelow) {
            Activity caller = a.huskCaller();
            if (caller != null && a.huskRequestCode() >= 0 && caller == below) below.huskActivityResult(a.huskRequestCode(), a.huskResultCode(), a.huskResultData());
            if (!below.isResumedHusk()) {
                if (!below.huskVisible()) { below.huskRestart(); below.huskStart(); }
                below.huskResume();
            }
        }
        a.huskStop();
        a.huskDestroy();
        // the app ends with its last activity, unless one it started just before (finish(); startActivity(...)) is still to come;
        // w71: in a back grace window an empty stack relaunches home instead of ending the session.
        if (sStack.isEmpty()) sHandler.post(() -> {
            if (!sStack.isEmpty()) return;
            if (backActiveOrGrace()) relaunchHome("empty-stack");
            else Native.exit();
        });
    }
    public static void finishAll() {
        if (backActiveOrGrace() && top() != null
                && ignoreRootFinishFromBack(
                    sHomeActivity != null ? sHomeActivity : top())) return;
        sHandler.post(() -> {
            if (backActiveOrGrace()) { bringHome("finishAll"); return; }
            while (!sStack.isEmpty()) finishNow(top(), false);
        });
    }
    /** Activity.finishAffinity(): the activity and those under it in the task go; activities it started, above it, stay. */
    public static void finishAffinity(Activity a) {
        if (ignoreRootFinishFromBack(a)) return;
        if (backActiveOrGrace() && sStack.contains(sHomeActivity)) {
            bringHome("finishAffinity");
            return;
        }
        sHandler.post(() -> {
            if (backActiveOrGrace()
                    && sStack.contains(sHomeActivity)) {
                bringHome("finishAffinity-async");
                return;
            }
            int i = sStack.indexOf(a);
            if (i < 0) return;
            for (int k = i; k >= 0; k--) if (k < sStack.size()) finishNow(sStack.get(k), sStack.size() - 1 == k);
        });
    }
    public static void recreate(Activity a) {
        sHandler.post(() -> {
            int idx = sStack.indexOf(a);
            if (idx < 0) return;
            Bundle state = new Bundle();
            if (a.isResumedHusk()) a.huskPause();
            a.huskStop();
            a.huskDestroy();
            sStack.remove(idx);
            try { launch(a.getClass().getName(), a.getIntent(), a.huskCaller(), a.huskRequestCode(), Manifest.activity(a.getClass().getName())); }
            catch (Exception e) { throw new RuntimeException(e); }
        });
    }

    /* w71 freeze diagnosis: a daemon thread watches the main
     * looper heartbeat (MessageQueue.next calls) and the
     * choreographer frame clock. Main thread blocked in a long
     * dispatch -> heartbeat stale; frame chain stalled while
     * input still flows -> frames stale. Either way dump the
     * main thread stack to the log (throttled), so the next
     * freeze log names the blocker instead of guessing. */
    private static volatile long sLastDumpMs = 0;
    private static volatile long sLastInputMs = 0;
    public static void dumpMainStack(String why) {
        long now = SystemClock.uptimeMillis();
        if (now - sLastDumpMs < 5000) return;
        sLastDumpMs = now;
        try {
            Thread main = Looper.getMainLooper().getThread();
            StringBuilder sb = new StringBuilder();
            sb.append("freeze-stack: why=").append(why)
              .append(" thread=").append(main.getName())
              .append(" state=").append(main.getState())
              .append(" src=overlay-0a894934\n");
            StackTraceElement[] st = main.getStackTrace();
            int n = Math.min(st.length, 40);
            for (int i = 0; i < n; i++)
                sb.append("freeze-stack:   at ").append(st[i]).append("\n");
            if (st.length > n)
                sb.append("freeze-stack:   ... ").append(st.length - n)
                  .append(" more\n");
            android.util.Log.i("Husk", sb.toString());
        } catch (Throwable t) {
            android.util.Log.w("Husk", "freeze-stack: dump failed " + t);
        }
    }
    /* Last lifecycle stage entered, for the first-frame
     * verdict line (where the main thread is stuck). */
    private static volatile String sStage = "boot";
    public static void stage(String stage) {
        if (!stage.equals(sStage)) {
            sStage = stage;
            android.util.Log.i("Husk", "boot: stage=" + stage
                + " src=overlay-0a894934");
        }
    }
    private static volatile int sWatchdogGen;
    private static void startFreezeWatchdog() {
        final int gen = ++sWatchdogGen;
        Thread t = new Thread(() -> {
            long lastBeat = -1, beatStaleSince = 0;
            long lastFrame = -1, frameStaleSince = 0;
            int dumps = 0;
            long watchStart = SystemClock.uptimeMillis();
            boolean firstFrameReported = false;
            long firstFrameNoneAt = 0;
            /* w71: one watchdog per session generation; the
             * old thread kept dumping heartbeat-stale for a
             * dead session (main state=NEW) every second. */
            while (gen == sWatchdogGen && dumps < 6) {
                try { Thread.sleep(1000); } catch (InterruptedException e) { return; }
                long now = SystemClock.uptimeMillis();
                long beat = android.os.MessageQueue.huskHeartbeat();
                long frame = android.view.Choreographer.huskLastFrameMs();
                if (beat != lastBeat) { lastBeat = beat; beatStaleSince = now; }
                if (frame != lastFrame) { lastFrame = frame; frameStaleSince = now; }
                /* First frame verdict: ok once a choreographer
                 * frame lands; none (with main stack) when 5s
                 * pass with frame=0 -- including beat=0, the
                 * blocked-before-Looper.loop shape. */
                if (!firstFrameReported && frame > 0) {
                    firstFrameReported = true;
                    android.util.Log.i("Husk", "first-frame: result=ok waitedMs="
                        + (now - watchStart) + " beat=" + beat
                        + " stage=" + sStage + " src=overlay-0a894934");
                } else if (!firstFrameReported && frame == 0
                        && now - watchStart > 5000
                        && now - firstFrameNoneAt > 10000) {
                    firstFrameNoneAt = now;
                    android.util.Log.i("Husk", "first-frame: result=none waitedMs="
                        + (now - watchStart) + " beat=" + beat
                        + " scheduled=" + (android.view.Choreographer.huskScheduled() ? 1 : 0)
                        + " stage=" + sStage + " src=overlay-0a894934");
                    dumpMainStack("first-frame-none");
                    dumps++;
                }
                boolean beatStale = lastBeat > 0 && now - beatStaleSince > 3000;
                /* static page: no frames is normal; only a
                 * frame stall WITH recent user input counts */
                boolean frameStale = lastFrame > 0 && now - frameStaleSince > 4000
                    && now - beatStaleSince < 2000
                    && sLastInputMs > 0 && now - sLastInputMs < 6000;
                if (beatStale) {
                    android.util.Log.i("Husk", "freeze-detected: stage=java action=stack beatStaleMs="
                        + (now - beatStaleSince) + " src=overlay-0a894934");
                    dumpMainStack("heartbeat-stale");
                    dumps++;
                    beatStaleSince = now; /* re-arm */
                } else if (frameStale) {
                    android.util.Log.i("Husk", "freeze-detected: stage=java action=stack frameStaleMs="
                        + (now - frameStaleSince) + " src=overlay-0a894934");
                    dumpMainStack("frame-stale");
                    dumps++;
                    frameStaleSince = now;
                }
            }
        }, "husk-freeze-watchdog");
        t.setDaemon(true);
        t.start();
    }

    // ---- input from Husk
    /** events: [n, then n x (phase, id, xbits, ybits)] -- phase 0 down, 1 move, 2 up, 3 cancel; 4 key (id = code, x = down); 5 back; 6 host pause (id 1) / resume (0); 7 text waiting; 8 insets changed; 9 web view events waiting */
    private static void deliver(int[] ev) {
        int n = ev[0];
        if (n > 0) sLastInputMs = SystemClock.uptimeMillis();
        for (int k = 0; k < n; k++) {
            int phase = ev[1 + 4 * k], id = ev[2 + 4 * k];
            float x = Float.intBitsToFloat(ev[3 + 4 * k]), y = Float.intBitsToFloat(ev[4 + 4 * k]);
            try {
                if (phase == 5) { back(); continue; }
                if (phase == 10) {
                    bringHome("freeze");
                    android.util.Log.i("Husk",
                        "freeze: recovered stage=home stack="
                        + sStack.size() + " src=overlay-0a894934");
                    continue;
                }
                if (phase == 11) { dumpMainStack("swift-watchdog"); continue; }
                if (phase == 6) { hostPause(id != 0); continue; }
                if (phase == 7) { InputMethods.deliverPending(); continue; }
                if (phase == 8) { applyInsets(); continue; }
                if (phase == 9) { Web.deliver(); continue; }
                if (phase == 4) {
                    long t = SystemClock.uptimeMillis();
                    KeyEvent ke = new KeyEvent(t, t, ev[3 + 4 * k] != 0 ? KeyEvent.ACTION_DOWN : KeyEvent.ACTION_UP, id, 0);
                    /* w71: key-event BACK (keyboard ESC/gamepad)
                     * gets the same root guard as phase-5 back. */
                    boolean isBack = id == KeyEvent.KEYCODE_BACK;
                    if (isBack) {
                        sRootBackIgnored = false;
                        sHomeBroughtInWindow = false;
                        sBackDispatchDepth++;
                    }
                    try {
                        if (!InputMethods.key(ke)) ViewRootDispatch.key(ke);
                    } finally {
                        if (isBack) {
                            sBackDispatchDepth--;
                            sBackGraceUntilMs =
                                SystemClock.uptimeMillis() + 2000;
                            Native.vibrate(sRootBackIgnored ? 10 : 30);
                        }
                    }
                    continue;
                }
                touch(phase, id, x, y);
            } catch (RuntimeException e) {
                android.util.Log.e("Husk", "input threw", e);
                throw e;
            }
        }
    }
    /** The screen's notch / home indicator areas and the keyboard, from the host. */
    private static void applyInsets() {
        int[] in = Native.insets();
        if (in == null || in.length < 4) return;
        ViewRoot.setInsets(in[0], in[1], in[2], in[3]);
        if (in.length > 4) ViewRoot.setImeHeight(in[4]);
    }
    private static void back() {
        ViewRoot r = ViewRoot.top();
        Activity a = top();
        if (a == null) {
            /* Empty stack on back: relaunch home, never end. */
            sExitCount = 0;
            sBackGraceUntilMs = SystemClock.uptimeMillis() + 2000;
            relaunchHome("back-empty");
            return;
        }
        final int stackBefore = sStack.size();
        final Activity topBefore = a;
        final boolean wasHomeTop = isHome(a);
        /* Root = single activity, home on top, or main over a
         * splash/launcher that never finished (stack=2, home
         * at the bottom): BACK consumed there with no
         * navigation change is home stay, and the top is
         * learned as home so its finish is guarded too.
         * Deeper stacks stay inner. */
        final boolean rootBefore = stackBefore <= 1 || wasHomeTop
            || (stackBefore == 2 && isHome(sStack.get(0)));
        final long backDispatchMs = SystemClock.uptimeMillis();
        final int seq = ++sBackSeq;
        sRootBackIgnored = false;
        sHomeBroughtInWindow = false;
        sBackDispatchDepth++;
        try {
            if (r != null && r.getView() == a.getWindow().peekDecorView()) {
                a.huskBack();
            } else {
                long t = SystemClock.uptimeMillis();
                boolean h = ViewRoot.dispatchKey(new KeyEvent(t, t, KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_BACK, 0));
                h |= ViewRoot.dispatchKey(new KeyEvent(t, t, KeyEvent.ACTION_UP, KeyEvent.KEYCODE_BACK, 0));
                if (!h) a.huskBack();
            }
        } finally {
            sBackDispatchDepth--;
            /* Async finishes posted by this back land in grace. */
            sBackGraceUntilMs = SystemClock.uptimeMillis() + 2000;
        }
        /* W21 haptic: medium real back, light at root (the
         * first two stay swipes vibrate light + hint). */
        Native.vibrate(sRootBackIgnored || rootBefore ? 10 : 30);
        /* Three-level proof, classified after posted finishes run:
         * inner = in-app page popped; home = returned to home;
         * stay = already home, swallowed + light vibrate. */
        if (sHandler != null) sHandler.postDelayed(() -> {
            String level;
            boolean navChanged = sStack.size() != stackBefore
                || top() != topBefore;
            boolean rootIgnored = sRootIgnoredSeq == seq
                || sHomeBroughtSeq == seq;
            if (navChanged) {
                /* Popped to somewhere: home only if we landed
                 * on home from deeper; a root activity replaced
                 * by another page is inner navigation. */
                level = isHome(top()) && !rootBefore
                    ? "home" : "inner";
                if (rootIgnored && isHome(top()) && rootBefore)
                    level = "stay";
            } else if (rootBefore) {
                if (!wasHomeTop && top() != null
                        && sStack.size() == 2
                        && isHome(sStack.get(0))) {
                    /* Learned home: splash below, main on top. */
                    sHomeActivity = top();
                }
                /* w71 root cause: at home many apps consume
                 * BACK without calling finish (no-op, double-
                 * back toast, drawer/WebView handled), so
                 * sRootBackIgnored stayed false and the old
                 * code classified home as "inner", resetting
                 * the triple-swipe count every time. No
                 * navigation change at root IS stay. Deeper
                 * than root with no change (dialog/drawer)
                 * stays inner and resets. */
                level = "stay";
            } else {
                level = "inner";
            }
            if ("inner".equals(level)) sBackInner++;
            else if ("home".equals(level)) sBackHome++;
            else sBackStay++;
            android.util.Log.i("Husk",
                "back: level=" + level + " inner=" + sBackInner
                + " home=" + sBackHome + " stay=" + sBackStay
                + " stack=" + sStack.size()
                + " root=" + (rootBefore ? 1 : 0)
                + " src=overlay-0a894934");
            /* Triple stay-swipe exit counting. A tap after this
             * swipe (before classification) cancels the count. */
            if (!"stay".equals(level)
                    || sLastTouchDownMs > backDispatchMs) {
                if (sExitCount > 0) android.util.Log.i("Husk",
                    "back: count-reset reason="
                    + (!"stay".equals(level) ? level : "tap")
                    + " was=" + sExitCount
                    + " src=overlay-0a894934");
                sExitCount = 0;
            } else {
                /* Window is between swipes, not between the
                 * delayed classifications. */
                if (backDispatchMs - sExitLastMs > 3000)
                    sExitCount = 1;
                else sExitCount++;
                sExitLastMs = backDispatchMs;
                if (sExitCount >= 3) {
                    sExitCount = 0;
                    android.util.Log.i("Husk",
                        "back: level=exit count=3 src=overlay-0a894934");
                    Native.openUrl("apkcontainer://back-exit");
                } else {
                    android.util.Log.i("Husk",
                        "back: level=stay count=" + sExitCount
                        + " src=overlay-0a894934");
                    Native.openUrl("apkcontainer://back-hint?count="
                        + sExitCount);
                }
            }
        }, 250);
    }
    private static void hostPause(boolean pause) {
        if (pause == sPausedByHost) return;
        sPausedByHost = pause;
        Activity a = top();
        if (a == null) return;
        if (pause) { if (a.isResumedHusk()) a.huskPause(); }
        else if (!a.isResumedHusk()) a.huskResume();
    }
    private static void touch(int phase, int id, float x, float y) {
        long now = SystemClock.uptimeMillis();
        int idx = -1;
        for (int i = 0; i < down; i++) if (ids[i] == id) idx = i;
        int action;
        if (phase == 0) {
            sLastTouchDownMs = now;
            if (sExitCount > 0) android.util.Log.i("Husk",
                "back: count-reset reason=touch was="
                + sExitCount + " src=overlay-0a894934");
            sExitCount = 0;
            sInDown++;
            if (idx >= 0 || down >= 16) {
                sInReject++;
                android.util.Log.d("Husk", "input: reject down id=" + id
                    + " dup=" + (idx >= 0) + " down=" + down + " reject=" + sInReject);
                return;
            }
            idx = down++; ids[idx] = id; xs[idx] = x; ys[idx] = y;
            if (down == 1) downTime = now;
            action = down == 1 ? MotionEvent.ACTION_DOWN : MotionEvent.ACTION_POINTER_DOWN | (idx << 8);
        } else if (phase == 1) {
            sInMove++;
            if (idx < 0) { sInReject++; return; }
            xs[idx] = x; ys[idx] = y;
            action = MotionEvent.ACTION_MOVE;
        } else {
            if (phase == 3) sInCancel++; else sInUp++;
            if (idx < 0) {
                sInReject++;
                android.util.Log.d("Husk", "input: reject phase=" + phase
                    + " unknown id=" + id + " down=" + down + " reject=" + sInReject);
                return;
            }
            xs[idx] = x; ys[idx] = y;
            action = phase == 3 ? MotionEvent.ACTION_CANCEL : down == 1 ? MotionEvent.ACTION_UP : MotionEvent.ACTION_POINTER_UP | (idx << 8);
        }
        MotionEvent e = MotionEvent.huskObtain(downTime, now, action, down, java.util.Arrays.copyOf(ids, down), java.util.Arrays.copyOf(xs, down), java.util.Arrays.copyOf(ys, down));
        boolean handled = ViewRoot.dispatchTouch(e);
        if (handled) sInHandled++; else sInUnhandled++;
        if (phase != 1)
            android.util.Log.d("Husk", "input: dispatch phase=" + phase
                + " id=" + id + " x=" + (int) x + " y=" + (int) y
                + " handled=" + handled + " down=" + sInDown + " up=" + sInUp
                + " cancel=" + sInCancel + " move=" + sInMove
                + " handledN=" + sInHandled + " unhandledN=" + sInUnhandled
                + " reject=" + sInReject + " stack=" + sStack.size());
        if (phase >= 2) {
            for (int i = idx; i + 1 < down; i++) { ids[i] = ids[i + 1]; xs[i] = xs[i + 1]; ys[i] = ys[i + 1]; }
            down--;
            if (phase == 3) down = 0;
        }
    }
    static final class ViewRootDispatch { static void key(KeyEvent e) { if (ViewRoot.keyTarget() != null) ViewRoot.dispatchKey(e); else { Activity a = top(); if (a != null) a.dispatchKeyEvent(e); } } }
}
