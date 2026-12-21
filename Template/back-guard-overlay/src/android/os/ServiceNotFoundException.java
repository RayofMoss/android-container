package android.os;
/* w71 overlay: framework.jar type named by ServiceManager. */
public class ServiceNotFoundException
        extends android.util.AndroidException {
    public ServiceNotFoundException() {}
    public ServiceNotFoundException(String name) { super(name); }
}
