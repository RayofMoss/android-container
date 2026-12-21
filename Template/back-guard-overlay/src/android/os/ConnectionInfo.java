package android.os;
/* w71 overlay: member-identical to framework.jar's class. */
public class ConnectionInfo implements Parcelable {
    public String ipAddress;
    public int port;
    public ConnectionInfo() {}
    public int describeContents() { return 0; }
    public void readFromParcel(Parcel in) {
        ipAddress = in.readString();
        port = in.readInt();
    }
    public void writeToParcel(Parcel dest, int flags) {
        dest.writeString(ipAddress);
        dest.writeInt(port);
    }
    public static final Creator<ConnectionInfo> CREATOR =
            new Creator<ConnectionInfo>() {
        public ConnectionInfo createFromParcel(Parcel in) {
            ConnectionInfo c = new ConnectionInfo();
            c.readFromParcel(in);
            return c;
        }
        public ConnectionInfo[] newArray(int size) {
            return new ConnectionInfo[size];
        }
    };
}
