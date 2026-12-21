package android.os;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.Map;

/* w71 overlay shadow of framework.jar's ServiceManager.
 * Why: the framework version's getIServiceManager() went
 * through Binder.allowBlocking (generated stub: return null),
 * so sServiceManager stayed null and getService NPE'd —
 * ShizukuProvider.onCreate crashed on every Komi launch.
 * This shadow never returns a null manager and never throws
 * for an unknown service: unknown names answer null, as
 * Android does. Sources, in order: in-process registrations
 * (addService), the built-in Shizuku binder when its switch
 * is on (absent when off, w56 behaviour), then the C
 * system-service table (activity/package/window/...). */
public final class ServiceManager {
    private static final String TAG = "ServiceManager";
    private static final int GET_SERVICE_LOG_EVERY_CALLS_CORE = 0;
    private static final int GET_SERVICE_LOG_EVERY_CALLS_NON_CORE = 0;
    private static final long GET_SERVICE_SLOW_THRESHOLD_US_CORE = 0;
    private static final long GET_SERVICE_SLOW_THRESHOLD_US_NON_CORE = 0;
    private static final int SLOW_LOG_INTERVAL_MS = 0;
    private static final int STATS_LOG_INTERVAL_MS = 0;
    private static final Object sLock = new Object();
    private static Map<String, IBinder> sCache = new HashMap<>();
    private static final Map<String, IBinder> sLocal =
            new HashMap<>();
    private static final Map<String, IServiceCallback> sCallbacks =
            new HashMap<>();
    private static IServiceManager sServiceManager;
    private static int sGetServiceAccumulatedCallCount;
    private static long sGetServiceAccumulatedUs;
    private static long sLastSlowLogActualTime;
    private static long sLastSlowLogUptime;
    private static long sLastStatsLogUptime;

    private ServiceManager() {}

    private static IServiceManager getIServiceManager() {
        synchronized (sLock) {
            if (sServiceManager == null)
                sServiceManager = new LocalServiceManager();
            return sServiceManager;
        }
    }

    private static IBinder rawGetService(String name) {
        if (name == null) return null;
        synchronized (sLock) {
            IBinder local = sLocal.get(name);
            if (local != null) return local;
        }
        if ("shizuku".equals(name) || "sui".equals(name)) {
            IBinder b = husk.Privilege.shizukuBinder();
            if (b != null) return b;
            if ("shizuku".equals(name)) return null;
        }
        try {
            return husk.Privilege.systemService(name);
        } catch (Throwable t) {
            return null;
        }
    }

    public static IBinder getService(String name) {
        IBinder cached;
        synchronized (sLock) { cached = sCache.get(name); }
        if (cached != null) return cached;
        IBinder binder = rawGetService(name);
        if (binder != null) {
            synchronized (sLock) { sCache.put(name, binder); }
        }
        return Binder.allowBlocking(binder);
    }

    public static IBinder checkService(String name) {
        IBinder cached;
        synchronized (sLock) { cached = sCache.get(name); }
        if (cached != null) return cached;
        IBinder binder = rawGetService(name);
        return Binder.allowBlocking(binder);
    }

    public static IBinder getServiceOrThrow(String name)
            throws ServiceNotFoundException {
        IBinder binder = getService(name);
        if (binder == null)
            throw new ServiceNotFoundException(
                    "No service published for: " + name);
        return binder;
    }

    public static IBinder waitForService(String name) {
        for (int i = 0; i < 50; i++) {
            IBinder binder = checkService(name);
            if (binder != null) return binder;
            try { Thread.sleep(100); }
            catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                break;
            }
        }
        return checkService(name);
    }

    public static IBinder waitForDeclaredService(String name) {
        return waitForService(name);
    }

    public static void addService(String name, IBinder service) {
        addService(name, service, false,
                   IServiceManager.DUMP_FLAG_PRIORITY_DEFAULT);
    }

    public static void addService(String name, IBinder service,
                                  boolean allowIsolated) {
        addService(name, service, allowIsolated,
                   IServiceManager.DUMP_FLAG_PRIORITY_DEFAULT);
    }

    public static void addService(String name, IBinder service,
                                  boolean allowIsolated,
                                  int dumpPriority) {
        if (name == null || service == null) return;
        IServiceCallback callback;
        synchronized (sLock) {
            sLocal.put(name, service);
            sCache.put(name, service);
            callback = sCallbacks.get(name);
        }
        if (callback != null) {
            try { callback.onRegistration(name, service); }
            catch (Throwable ignored) {}
        }
    }

    public static String[] listServices() {
        ArrayList<String> names = new ArrayList<>();
        try {
            String list = husk.Privilege.serviceList();
            if (list != null) {
                for (String n : list.split("\n"))
                    if (!n.isEmpty() && !names.contains(n))
                        names.add(n);
            }
        } catch (Throwable ignored) {}
        synchronized (sLock) {
            for (String n : sLocal.keySet())
                if (!names.contains(n)) names.add(n);
        }
        if (husk.Privilege.shizukuOn()
                && !names.contains("shizuku"))
            names.add("shizuku");
        return names.toArray(new String[0]);
    }

    public static boolean isDeclared(String name) {
        return checkService(name) != null;
    }

    public static String[] getDeclaredInstances(String name) {
        return isDeclared(name)
                ? new String[] {"default"} : new String[0];
    }

    public static ServiceDebugInfo[] getServiceDebugInfo() {
        String[] names = listServices();
        ServiceDebugInfo[] out = new ServiceDebugInfo[names.length];
        for (int i = 0; i < names.length; i++) {
            out[i] = new ServiceDebugInfo();
            out[i].name = names[i];
            out[i].debugPid = Process.myPid();
        }
        return out;
    }

    public static void registerForNotifications(
            String name, IServiceCallback callback) {
        if (name == null || callback == null) return;
        synchronized (sLock) { sCallbacks.put(name, callback); }
        IBinder binder = checkService(name);
        if (binder != null) {
            try { callback.onRegistration(name, binder); }
            catch (Throwable ignored) {}
        }
    }

    public static void initServiceCache(Map<String, IBinder> cache) {
        if (cache == null) return;
        synchronized (sLock) { sCache = cache; }
    }

    /* The IServiceManager behind getIServiceManager(): same
     * answers as the static methods, never null. */
    private static class LocalServiceManager
            extends IServiceManager.Stub {
        public IBinder getService(String name) {
            return ServiceManager.getService(name);
        }
        public IBinder checkService(String name) {
            return ServiceManager.checkService(name);
        }
        public void addService(String name, IBinder service,
                               boolean allowIsolated,
                               int dumpPriority) {
            ServiceManager.addService(name, service,
                                      allowIsolated, dumpPriority);
        }
        public String[] listServices(int dumpPriority) {
            return ServiceManager.listServices();
        }
        public void registerForNotifications(
                String name, IServiceCallback callback) {
            ServiceManager.registerForNotifications(name, callback);
        }
        public void unregisterForNotifications(
                String name, IServiceCallback callback) {
            synchronized (sLock) { sCallbacks.remove(name); }
        }
        public void tryUnregisterService(String name,
                                         IBinder service) {
            synchronized (sLock) {
                if (sLocal.get(name) == service) {
                    sLocal.remove(name);
                    sCache.remove(name);
                }
            }
        }
        public ServiceDebugInfo[] getServiceDebugInfo() {
            return ServiceManager.getServiceDebugInfo();
        }
        public void registerClientCallback(
                String name, IBinder service,
                IClientCallback callback) {}
        public boolean isDeclared(String name) {
            return ServiceManager.isDeclared(name);
        }
        public String[] getDeclaredInstances(String name) {
            return ServiceManager.getDeclaredInstances(name);
        }
        public String updatableViaApex(String name) { return null; }
        public String[] getUpdatableNames(String apexName) {
            return new String[0];
        }
        public ConnectionInfo getConnectionInfo(String name) {
            return null;
        }
    }
}
