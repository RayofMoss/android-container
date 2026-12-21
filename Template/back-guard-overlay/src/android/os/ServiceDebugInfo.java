package android.os;
/* w71 overlay: member-identical to framework.jar's class. */
public class ServiceDebugInfo implements Parcelable {
    public String name;
    public int debugPid;
    public ServiceDebugInfo() {}
    public int describeContents() { return 0; }
    public void readFromParcel(Parcel in) {
        name = in.readString();
        debugPid = in.readInt();
    }
    public void writeToParcel(Parcel dest, int flags) {
        dest.writeString(name);
        dest.writeInt(debugPid);
    }
    public static final Creator<ServiceDebugInfo> CREATOR =
            new Creator<ServiceDebugInfo>() {
        public ServiceDebugInfo createFromParcel(Parcel in) {
            ServiceDebugInfo c = new ServiceDebugInfo();
            c.readFromParcel(in);
            return c;
        }
        public ServiceDebugInfo[] newArray(int size) {
            return new ServiceDebugInfo[size];
        }
    };
}
