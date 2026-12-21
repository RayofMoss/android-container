package android.os;
/* w71 overlay: member-identical to framework.jar's interface. */
public interface IClientCallback extends IInterface {
    String DESCRIPTOR = "android.os.IClientCallback";
    void onClients(IBinder binder, boolean clients)
            throws RemoteException;
}
