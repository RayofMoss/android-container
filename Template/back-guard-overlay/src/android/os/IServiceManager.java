package android.os;

/* w71 overlay shadow of framework.jar's IServiceManager
 * (members identical). The framework version was unreachable:
 * Binder.allowBlocking stub returned null, so
 * ServiceManager.getIServiceManager() was null and every
 * getService NPE'd (ShizukuProvider.onCreate). This shadow
 * plus the ServiceManager shadow answer in-process: local
 * registrations, the built-in Shizuku binder when its switch
 * is on, and the C system-service table for the rest. */
public interface IServiceManager extends IInterface {
    String DESCRIPTOR = "android.os.IServiceManager";
    int DUMP_FLAG_PRIORITY_ALL = 15;
    int DUMP_FLAG_PRIORITY_CRITICAL = 1;
    int DUMP_FLAG_PRIORITY_DEFAULT = 8;
    int DUMP_FLAG_PRIORITY_HIGH = 2;
    int DUMP_FLAG_PRIORITY_NORMAL = 4;
    int DUMP_FLAG_PROTO = 16;

    IBinder getService(String name) throws RemoteException;
    IBinder checkService(String name) throws RemoteException;
    void addService(String name, IBinder service,
                    boolean allowIsolated, int dumpPriority)
            throws RemoteException;
    String[] listServices(int dumpPriority) throws RemoteException;
    void registerForNotifications(String name,
                                  IServiceCallback callback)
            throws RemoteException;
    void unregisterForNotifications(String name,
                                    IServiceCallback callback)
            throws RemoteException;
    void tryUnregisterService(String name, IBinder service)
            throws RemoteException;
    ServiceDebugInfo[] getServiceDebugInfo()
            throws RemoteException;
    void registerClientCallback(String name, IBinder service,
                                IClientCallback callback)
            throws RemoteException;
    boolean isDeclared(String name) throws RemoteException;
    String[] getDeclaredInstances(String name)
            throws RemoteException;
    String updatableViaApex(String name) throws RemoteException;
    String[] getUpdatableNames(String apexName)
            throws RemoteException;
    ConnectionInfo getConnectionInfo(String name)
            throws RemoteException;

    abstract class Stub extends Binder implements IServiceManager {
        public static final int TRANSACTION_getService = 1;
        public static final int TRANSACTION_checkService = 2;
        public static final int TRANSACTION_addService = 3;
        public static final int TRANSACTION_listServices = 4;
        public static final int TRANSACTION_registerForNotifications = 5;
        public static final int TRANSACTION_unregisterForNotifications = 6;
        public static final int TRANSACTION_tryUnregisterService = 7;
        public static final int TRANSACTION_getServiceDebugInfo = 8;
        public static final int TRANSACTION_registerClientCallback = 9;
        public static final int TRANSACTION_isDeclared = 10;
        public static final int TRANSACTION_getDeclaredInstances = 11;
        public static final int TRANSACTION_updatableViaApex = 12;
        public static final int TRANSACTION_getUpdatableNames = 13;
        public static final int TRANSACTION_getConnectionInfo = 14;

        public Stub() { attachInterface(this, DESCRIPTOR); }

        public IBinder asBinder() { return this; }

        public static IServiceManager asInterface(IBinder obj) {
            if (obj == null) return null;
            IInterface local = obj.queryLocalInterface(DESCRIPTOR);
            if (local instanceof IServiceManager)
                return (IServiceManager) local;
            return new Proxy(obj);
        }

        public int getMaxTransactionId() { return 14; }

        public String getTransactionName(int code) {
            return getDefaultTransactionName(code);
        }

        public static String getDefaultTransactionName(int code) {
            switch (code) {
                case 1: return "getService";
                case 2: return "checkService";
                case 3: return "addService";
                case 4: return "listServices";
                default: return null;
            }
        }

        /* Same-process answers; the C table is behind
         * ServiceManager, so transact codes 1-4 delegate. */
        public boolean onTransact(int code, Parcel data,
                                  Parcel reply, int flags)
                throws RemoteException {
            switch (code) {
                case INTERFACE_TRANSACTION:
                    reply.writeString(DESCRIPTOR);
                    return true;
                case TRANSACTION_getService:
                case TRANSACTION_checkService: {
                    data.enforceInterface(DESCRIPTOR);
                    IBinder b = code == TRANSACTION_getService
                            ? ServiceManager.getService(
                                    data.readString())
                            : ServiceManager.checkService(
                                    data.readString());
                    reply.writeNoException();
                    reply.writeStrongBinder(b);
                    return true;
                }
                case TRANSACTION_addService: {
                    data.enforceInterface(DESCRIPTOR);
                    String name = data.readString();
                    IBinder service = data.readStrongBinder();
                    boolean allowIsolated = data.readInt() != 0;
                    int dumpPriority = data.readInt();
                    addService(name, service, allowIsolated,
                               dumpPriority);
                    reply.writeNoException();
                    return true;
                }
                case TRANSACTION_listServices: {
                    data.enforceInterface(DESCRIPTOR);
                    String[] names = listServices(data.readInt());
                    reply.writeNoException();
                    reply.writeStringArray(names);
                    return true;
                }
                default:
                    return super.onTransact(code, data, reply, flags);
            }
        }

        private static class Proxy implements IServiceManager {
            private final IBinder mRemote;
            Proxy(IBinder remote) { mRemote = remote; }
            public IBinder asBinder() { return mRemote; }
            /* In-process: the ServiceManager shadow is the
             * authority, whichever binder was handed in. */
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
                                          allowIsolated,
                                          dumpPriority);
            }
            public String[] listServices(int dumpPriority) {
                return ServiceManager.listServices();
            }
            public void registerForNotifications(
                    String name, IServiceCallback callback) {
                ServiceManager.registerForNotifications(name,
                                                        callback);
            }
            public void unregisterForNotifications(
                    String name, IServiceCallback callback) {}
            public void tryUnregisterService(String name,
                                             IBinder service) {}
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
            public String updatableViaApex(String name) {
                return null;
            }
            public String[] getUpdatableNames(String apexName) {
                return new String[0];
            }
            public ConnectionInfo getConnectionInfo(String name) {
                return null;
            }
        }
    }
}
