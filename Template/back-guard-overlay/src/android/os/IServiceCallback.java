package android.os;
/* w71 overlay: member-identical to framework.jar's interface so
 * the ServiceManager shadow can name it. */
public interface IServiceCallback extends IInterface {
    String DESCRIPTOR = "android.os.IServiceCallback";
    void onRegistration(String name, IBinder binder)
            throws RemoteException;
}
