/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * W53: guest BLE bridge. Shadow classes (BluetoothAdapter /
 * Device / Gatt / Manager, le Scanner / Advertiser, ScanResult /
 * Record) call here; natives gate on the bluetooth switch
 * (mask bit 256) and forward to the template CoreBluetooth hub.
 * Events are polled on a daemon thread and delivered to the
 * app's ScanCallback / BluetoothGattCallback / broadcasts.
 * Classic Bluetooth (SPP/RFCOMM/A2DP) has no public iOS API:
 * those entry points log once and fail honestly.
 * src=overlay-0e04bc77 in logs proves this dex is the loaded one.
 */
package husk;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCallback;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattService;
import android.bluetooth.le.AdvertiseCallback;
import android.bluetooth.le.AdvertiseData;
import android.bluetooth.le.AdvertiseSettings;
import android.bluetooth.le.ScanCallback;
import android.bluetooth.le.ScanFilter;
import android.bluetooth.le.ScanRecord;
import android.bluetooth.le.ScanResult;
import android.bluetooth.le.ScanSettings;
import android.content.Intent;
import android.os.ParcelUuid;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;

public final class Bluetooth {
    private Bluetooth() {}

    public static native int state();
    public static native int ensure();
    public static native int startScan(String serviceCsv, int allowDuplicates);
    public static native int stopScan();
    public static native String poll();
    public static native int connect(String addr, int autoConnect);
    public static native int disconnect(String addr);
    public static native int discover(String addr);
    public static native int readChar(String addr, String svc, String chr);
    public static native int writeChar(String addr, String svc, String chr,
                                       String hex, int writeType);
    public static native int setNotify(String addr, String svc, String chr,
                                       int enable);
    public static native int readDesc(String addr, String svc, String chr,
                                      String desc);
    public static native int writeDesc(String addr, String svc, String chr,
                                       String desc, String hex);
    public static native int readRssi(String addr);
    public static native int mtu(String addr);
    public static native int connected(String addr);
    public static native String bonded();
    public static native String adapterName();
    public static native int advertise(String name, String serviceCsv);
    public static native int stopAdvertise();
    public static native void logProof();

    public static final int MASK_BIT = 256;
    private static final Object LOCK = new Object();
    private static final Map<String, BluetoothDevice> sDevices = new HashMap<>();
    private static final Map<ScanCallback, List<ScanFilter>> sScanCbs =
            new HashMap<>();
    private static final Set<BluetoothAdapter.LeScanCallback> sLeScanCbs =
            new HashSet<>();
    private static final Map<String, BluetoothGatt> sGatts = new HashMap<>();
    private static boolean sDiscovery;
    private static AdvertiseCallback sAdvCb;
    private static AdvertiseSettings sAdvSettings;
    private static Thread sPoller;
    private static final Set<String> sClassicLogged = new HashSet<>();
    private static long sFound, sConn, sGattOps;
    private static final Set<String> sFoundAddrs = new HashSet<>();

    // MARK: helpers

    public static boolean switchOn() {
        return (Permissions.safeMask() & MASK_BIT) != 0;
    }

    /** CB state: 5 poweredOn, 6 not created yet (assume on so the
     *  app proceeds to scan, which triggers the iOS prompt). */
    public static boolean isEnabled() {
        if (!switchOn()) return false;
        try {
            int st = state();
            return st == 5 || st == 6 || st == 0 || st == 1;
        } catch (Throwable t) {
            return false;
        }
    }

    public static int adapterState() {
        if (!switchOn()) return BluetoothAdapter.STATE_OFF;
        try {
            int st = state();
            if (st == 5 || st == 6) return BluetoothAdapter.STATE_ON;
            if (st == 0 || st == 1) return BluetoothAdapter.STATE_TURNING_ON;
            return BluetoothAdapter.STATE_OFF;
        } catch (Throwable t) {
            return BluetoothAdapter.STATE_OFF;
        }
    }

    public static void classicUnsupported(String what) {
        synchronized (LOCK) {
            if (!sClassicLogged.add(what)) return;
        }
        android.util.Log.w("Husk", "bt: " + what
                + " 经典蓝牙 iOS 无公开 API，未接入 src=overlay-0e04bc77");
    }

    public static BluetoothDevice device(String addr, String name) {
        if (addr == null) return null;
        String key = addr.toUpperCase();
        synchronized (LOCK) {
            BluetoothDevice d = sDevices.get(key);
            if (d == null) {
                d = BluetoothDevice.huskCreate();
                d.huskInit(key, name);
                sDevices.put(key, d);
            } else if (name != null && !name.isEmpty()) {
                d.huskSetName(name);
            }
            return d;
        }
    }

    public static void logProofLine() {
        android.util.Log.i("Husk", "bt-guest: found=" + sFound
                + " conn=" + sConn + " gatt=" + sGattOps
                + " mask=" + Permissions.safeMask()
                + " src=overlay-0e04bc77");
        try { logProof(); } catch (Throwable ignored) {}
    }

    private static void ensurePoller() {
        synchronized (LOCK) {
            if (sPoller != null && sPoller.isAlive()) return;
            sPoller = new Thread(() -> {
                while (true) {
                    String ev = "";
                    try { ev = poll(); } catch (Throwable ignored) {}
                    if (ev == null || ev.isEmpty()) {
                        try { Thread.sleep(50); }
                        catch (InterruptedException e) { return; }
                    } else {
                        try { dispatch(ev); } catch (Throwable t) {
                            android.util.Log.w("Husk",
                                    "bt: dispatch " + ev + " " + t);
                        }
                    }
                }
            }, "apkcontainer-bluetooth");
            sPoller.setDaemon(true);
            sPoller.start();
        }
    }

    /** Prompt once (blocking); call off the guest main thread. */
    private static boolean requestPermission(String perm) {
        if (!switchOn()) return false;
        if (Permissions.checkSafe(perm) == 0) return true;
        try {
            return Permissions.requestOne(perm) == 0;
        } catch (Throwable t) {
            return false;
        }
    }

    // MARK: scan

    public static void startScan(List<ScanFilter> filters,
                                 ScanSettings settings,
                                 ScanCallback cb) {
        if (cb == null) return;
        synchronized (LOCK) { sScanCbs.put(cb, filters); }
        ensurePoller();
        new Thread(() -> {
            if (!requestPermission("android.permission.BLUETOOTH_SCAN")) {
                try { cb.onScanFailed(ScanCallback.SCAN_FAILED_INTERNAL_ERROR); }
                catch (Throwable ignored) {}
                return;
            }
            String csv = serviceCsv(filters);
            int dup = 1;
            try { startScan(csv, dup); } catch (Throwable ignored) {}
            logProofLine();
        }, "apkcontainer-bt-scan").start();
    }

    public static void stopScan(ScanCallback cb) {
        boolean empty;
        synchronized (LOCK) {
            sScanCbs.remove(cb);
            empty = sScanCbs.isEmpty() && sLeScanCbs.isEmpty() && !sDiscovery;
        }
        if (empty) {
            try { stopScan(); } catch (Throwable ignored) {}
        }
    }

    public static boolean startLeScan(UUID[] services,
                                      BluetoothAdapter.LeScanCallback cb) {
        if (cb == null || !switchOn()) return false;
        synchronized (LOCK) { sLeScanCbs.add(cb); }
        ensurePoller();
        new Thread(() -> {
            if (!requestPermission("android.permission.BLUETOOTH_SCAN")) return;
            StringBuilder csv = new StringBuilder();
            if (services != null) {
                for (UUID u : services) {
                    if (csv.length() > 0) csv.append(',');
                    csv.append(u.toString());
                }
            }
            try { startScan(csv.toString(), 1); } catch (Throwable ignored) {}
        }, "apkcontainer-bt-lescan").start();
        return true;
    }

    public static void stopLeScan(BluetoothAdapter.LeScanCallback cb) {
        boolean empty;
        synchronized (LOCK) {
            sLeScanCbs.remove(cb);
            empty = sScanCbs.isEmpty() && sLeScanCbs.isEmpty() && !sDiscovery;
        }
        if (empty) {
            try { stopScan(); } catch (Throwable ignored) {}
        }
    }

    public static boolean startDiscovery() {
        if (!switchOn()) return false;
        synchronized (LOCK) { sDiscovery = true; }
        ensurePoller();
        broadcast(new Intent(BluetoothAdapter.ACTION_DISCOVERY_STARTED));
        new Thread(() -> {
            if (!requestPermission("android.permission.BLUETOOTH_SCAN")) return;
            try { startScan("", 0); } catch (Throwable ignored) {}
        }, "apkcontainer-bt-discovery").start();
        return true;
    }

    public static boolean cancelDiscovery() {
        boolean was;
        synchronized (LOCK) { was = sDiscovery; sDiscovery = false; }
        if (was) {
            boolean empty;
            synchronized (LOCK) {
                empty = sScanCbs.isEmpty() && sLeScanCbs.isEmpty();
            }
            if (empty) {
                try { stopScan(); } catch (Throwable ignored) {}
            }
            broadcast(new Intent(BluetoothAdapter.ACTION_DISCOVERY_FINISHED));
        }
        return was;
    }

    public static boolean isDiscovering() {
        synchronized (LOCK) { return sDiscovery; }
    }

    private static String serviceCsv(List<ScanFilter> filters) {
        if (filters == null) return "";
        StringBuilder csv = new StringBuilder();
        for (ScanFilter f : filters) {
            if (f == null) continue;
            ParcelUuid pu = f.getServiceUuid();
            if (pu != null && pu.getUuid() != null) {
                if (csv.length() > 0) csv.append(',');
                csv.append(pu.getUuid().toString());
            }
        }
        return csv.toString();
    }

    private static boolean filterMatches(List<ScanFilter> filters,
                                         ScanResult result) {
        if (filters == null || filters.isEmpty()) return true;
        for (ScanFilter f : filters) {
            if (f == null) return true;
            if (f.matches(result)) return true;
        }
        return false;
    }

    // MARK: connect / gatt

    public static BluetoothGatt connectGatt(BluetoothDevice device,
                                            boolean autoConnect,
                                            BluetoothGattCallback cb) {
        if (device == null || device.getAddress() == null) return null;
        BluetoothGatt gatt = BluetoothGatt.huskCreate();
        gatt.huskInit(device, cb);
        synchronized (LOCK) { sGatts.put(device.getAddress(), gatt); }
        ensurePoller();
        final String addr = device.getAddress();
        new Thread(() -> {
            if (!requestPermission("android.permission.BLUETOOTH_CONNECT")) {
                if (cb != null) {
                    try {
                        cb.onConnectionStateChange(gatt, 257, 0);
                    } catch (Throwable ignored) {}
                }
                return;
            }
            try { connect(addr, autoConnect ? 1 : 0); }
            catch (Throwable ignored) {}
            logProofLine();
        }, "apkcontainer-bt-connect").start();
        return gatt;
    }

    public static void unregisterGatt(BluetoothGatt gatt) {
        synchronized (LOCK) {
            sGatts.values().remove(gatt);
        }
    }

    public static boolean createBond(BluetoothDevice device) {
        // iOS pairs when an encrypted characteristic is accessed;
        // connecting is the honest trigger available.
        if (device == null || !switchOn()) return false;
        ensurePoller();
        new Thread(() -> {
            if (!requestPermission("android.permission.BLUETOOTH_CONNECT")) return;
            try { connect(device.getAddress(), 0); }
            catch (Throwable ignored) {}
        }, "apkcontainer-bt-bond").start();
        return true;
    }

    public static List<BluetoothDevice> connectedDevices() {
        List<BluetoothDevice> out = new ArrayList<>();
        String csv = "";
        try { csv = bonded(); } catch (Throwable ignored) {}
        if (csv != null && !csv.isEmpty()) {
            for (String line : csv.split("\n")) {
                String[] parts = line.split("\t", -1);
                if (parts.length >= 1 && !parts[0].isEmpty()) {
                    out.add(device(parts[0],
                            parts.length > 1 ? unb64(parts[1]) : ""));
                }
            }
        }
        return out;
    }

    public static int connectionState(BluetoothDevice device) {
        if (device == null) return 0;
        try {
            return connected(device.getAddress()) != 0 ? 2 : 0;
        } catch (Throwable t) {
            return 0;
        }
    }

    // MARK: advertise

    public static void startAdvertising(AdvertiseSettings settings,
                                        AdvertiseData data,
                                        AdvertiseCallback cb) {
        synchronized (LOCK) { sAdvCb = cb; sAdvSettings = settings; }
        ensurePoller();
        new Thread(() -> {
            if (!requestPermission("android.permission.BLUETOOTH_ADVERTISE")) {
                if (cb != null) {
                    try { cb.onStartFailure(
                            AdvertiseCallback.ADVERTISE_FAILED_INTERNAL_ERROR); }
                    catch (Throwable ignored) {}
                }
                return;
            }
            String name = "";
            StringBuilder csv = new StringBuilder();
            if (data != null) {
                if (data.getIncludeDeviceName()) {
                    try { name = adapterName(); } catch (Throwable ignored) {}
                    if (name == null) name = "";
                }
                List uuids = data.getServiceUuids();
                if (uuids != null) {
                    for (Object o : uuids) {
                        if (o instanceof ParcelUuid
                                && ((ParcelUuid) o).getUuid() != null) {
                            if (csv.length() > 0) csv.append(',');
                            csv.append(((ParcelUuid) o).getUuid().toString());
                        }
                    }
                }
            }
            // iOS peripheral advertising carries only local name
            // + service UUIDs; manufacturer/service data cannot
            // be broadcast. Count it honestly instead of faking.
            try {
                int dropped = 0;
                if (data != null) {
                    android.util.SparseArray mfr =
                        data.getManufacturerSpecificData();
                    if (mfr != null) dropped += mfr.size();
                    java.util.Map svc = data.getServiceData();
                    if (svc != null) dropped += svc.size();
                }
                if (dropped > 0) husk.Full.advDropped(dropped);
            } catch (Throwable ignored) {}
            try { advertise(name, csv.toString()); }
            catch (Throwable ignored) {}
        }, "apkcontainer-bt-adv").start();
    }

    public static void stopAdvertising(AdvertiseCallback cb) {
        synchronized (LOCK) {
            if (sAdvCb == cb) { sAdvCb = null; sAdvSettings = null; }
        }
        try { stopAdvertise(); } catch (Throwable ignored) {}
    }

    // MARK: event dispatch

    private static void broadcast(Intent intent) {
        try {
            Broadcasts.send(ContextImpl.app(), intent, true);
        } catch (Throwable ignored) {}
    }

    private static String unb64(String s) {
        if (s == null || s.isEmpty()) return "";
        try {
            return new String(android.util.Base64.decode(s, 0), "UTF-8");
        } catch (Throwable t) {
            return "";
        }
    }

    public static byte[] unhex(String hex) {
        if (hex == null || hex.isEmpty()) return new byte[0];
        byte[] out = new byte[hex.length() / 2];
        for (int i = 0; i < out.length; i++) {
            out[i] = (byte) Integer.parseInt(
                    hex.substring(i * 2, i * 2 + 2), 16);
        }
        return out;
    }

    public static String hex(byte[] data) {
        if (data == null) return "";
        StringBuilder sb = new StringBuilder(data.length * 2);
        for (byte b : data) sb.append(String.format("%02x", b & 0xff));
        return sb.toString();
    }

    private static BluetoothGatt gattFor(String addr) {
        synchronized (LOCK) { return sGatts.get(addr); }
    }

    private static BluetoothGattCharacteristic findChar(
            BluetoothGatt gatt, String svc, String chr) {
        if (gatt == null) return null;
        BluetoothGattService s = gatt.getService(UUID.fromString(svc));
        return s != null ? s.getCharacteristic(UUID.fromString(chr)) : null;
    }

    private static void dispatch(String ev) {
        String[] f = ev.split("\\|", -1);
        if (f.length == 0) return;
        switch (f[0]) {
        case "scan": {
            // scan|addr|rssi|nameB64|advHex|connectable|svcCsv
            String addr = f[1];
            int rssi = Integer.parseInt(f[2]);
            String name = unb64(f[3]);
            byte[] adv = unhex(f[4]);
            BluetoothDevice dev = device(addr, name);
            if (f.length > 6 && !f[6].isEmpty()) {
                String[] uuids = f[6].split(",");
                ParcelUuid[] pu = new ParcelUuid[uuids.length];
                for (int i = 0; i < uuids.length; i++) {
                    pu[i] = new ParcelUuid(UUID.fromString(uuids[i]));
                }
                dev.huskSetUuids(pu);
            }
            synchronized (LOCK) {
                if (sFoundAddrs.add(addr)) {
                    sFound++;
                    android.util.Log.i("Husk", "bt-guest: found=" + sFound
                            + " addr=" + addr + " name=" + name
                            + " rssi=" + rssi + " src=overlay-0e04bc77");
                }
            }
            ScanRecord record = ScanRecord.parseFromBytes(adv);
            ScanResult result = new ScanResult(dev, record, rssi,
                    System.nanoTime());
            result.huskSetConnectable(!"0".equals(f[5]));
            Map<ScanCallback, List<ScanFilter>> cbs;
            Set<BluetoothAdapter.LeScanCallback> leCbs;
            boolean discovery;
            synchronized (LOCK) {
                cbs = new HashMap<>(sScanCbs);
                leCbs = new HashSet<>(sLeScanCbs);
                discovery = sDiscovery;
            }
            for (Map.Entry<ScanCallback, List<ScanFilter>> e : cbs.entrySet()) {
                if (!filterMatches(e.getValue(), result)) continue;
                try {
                    e.getKey().onScanResult(
                            ScanSettings.CALLBACK_TYPE_ALL_MATCHES, result);
                } catch (Throwable ignored) {}
            }
            for (BluetoothAdapter.LeScanCallback cb : leCbs) {
                try { cb.onLeScan(dev, rssi, adv); }
                catch (Throwable ignored) {}
            }
            if (discovery) {
                Intent i = new Intent(BluetoothDevice.ACTION_FOUND);
                i.putExtra(BluetoothDevice.EXTRA_DEVICE, dev);
                i.putExtra(BluetoothDevice.EXTRA_RSSI, (short) rssi);
                i.putExtra(BluetoothDevice.EXTRA_NAME, name);
                broadcast(i);
            }
            break;
        }
        case "scanFailed": {
            int code = f.length > 1 ? Integer.parseInt(f[1]) : 2;
            Map<ScanCallback, List<ScanFilter>> cbs;
            synchronized (LOCK) { cbs = new HashMap<>(sScanCbs); }
            for (ScanCallback cb : cbs.keySet()) {
                try { cb.onScanFailed(code); } catch (Throwable ignored) {}
            }
            break;
        }
        case "state": {
            int cbState = Integer.parseInt(f[1]);
            Intent i = new Intent(BluetoothAdapter.ACTION_STATE_CHANGED);
            i.putExtra(BluetoothAdapter.EXTRA_STATE, adapterState());
            i.putExtra(BluetoothAdapter.EXTRA_PREVIOUS_STATE,
                    cbState == 5 ? BluetoothAdapter.STATE_OFF
                                 : BluetoothAdapter.STATE_ON);
            broadcast(i);
            break;
        }
        case "conn": {
            String addr = f[1];
            int newState = Integer.parseInt(f[2]);
            int status = Integer.parseInt(f[3]);
            BluetoothGatt gatt = gattFor(addr);
            BluetoothDevice dev = device(addr, "");
            if (newState == 2) {
                synchronized (LOCK) { sConn++; }
                android.util.Log.i("Husk", "bt-guest: conn=" + sConn
                        + " addr=" + addr + " src=overlay-0e04bc77");
                broadcast(new Intent(BluetoothDevice.ACTION_ACL_CONNECTED)
                        .putExtra(BluetoothDevice.EXTRA_DEVICE, dev));
            } else if (newState == 0) {
                broadcast(new Intent(BluetoothDevice.ACTION_ACL_DISCONNECTED)
                        .putExtra(BluetoothDevice.EXTRA_DEVICE, dev));
            }
            if (gatt != null && gatt.huskCallback() != null) {
                try {
                    gatt.huskCallback().onConnectionStateChange(
                            gatt, status, newState);
                } catch (Throwable ignored) {}
            }
            logProofLine();
            break;
        }
        case "services": {
            String addr = f[1];
            int status = Integer.parseInt(f[2]);
            BluetoothGatt gatt = gattFor(addr);
            if (gatt == null) break;
            List<BluetoothGattService> services = new ArrayList<>();
            Map<String, BluetoothGattService> byUuid = new HashMap<>();
            if (f.length > 3 && !f[3].isEmpty()) {
                for (String entry : f[3].split(";")) {
                    String[] p = entry.split(",", -1);
                    if (p.length < 3) continue;
                    BluetoothGattService svc = byUuid.get(p[0]);
                    if (svc == null) {
                        svc = new BluetoothGattService(
                                UUID.fromString(p[0]),
                                BluetoothGattService.SERVICE_TYPE_PRIMARY);
                        byUuid.put(p[0], svc);
                        services.add(svc);
                    }
                    int props = Integer.parseInt(p[2]);
                    BluetoothGattCharacteristic chr =
                            new BluetoothGattCharacteristic(
                                    UUID.fromString(p[1]), props, 0x11);
                    if (p.length > 3 && !p[3].isEmpty()) {
                        for (String d : p[3].split("\\+")) {
                            chr.addDescriptor(new BluetoothGattDescriptor(
                                    UUID.fromString(d), 0x11));
                        }
                    }
                    svc.addCharacteristic(chr);
                }
            }
            gatt.huskSetServices(services);
            synchronized (LOCK) { sGattOps++; }
            android.util.Log.i("Husk", "bt-guest: services addr=" + addr
                    + " count=" + services.size() + " gatt=" + sGattOps
                    + " src=overlay-0e04bc77");
            if (gatt.huskCallback() != null) {
                try {
                    gatt.huskCallback().onServicesDiscovered(gatt, status);
                } catch (Throwable ignored) {}
            }
            logProofLine();
            break;
        }
        case "charRead": {
            BluetoothGatt gatt = gattFor(f[1]);
            BluetoothGattCharacteristic chr = findChar(gatt, f[2], f[3]);
            if (gatt == null || chr == null) break;
            int status = Integer.parseInt(f[4]);
            byte[] value = unhex(f.length > 5 ? f[5] : "");
            chr.setValue(value);
            synchronized (LOCK) { sGattOps++; }
            if (gatt.huskCallback() != null) {
                try {
                    gatt.huskCallback().onCharacteristicRead(
                            gatt, chr, value, status);
                } catch (Throwable ignored) {}
            }
            break;
        }
        case "charChanged": {
            BluetoothGatt gatt = gattFor(f[1]);
            BluetoothGattCharacteristic chr = findChar(gatt, f[2], f[3]);
            if (gatt == null || chr == null) break;
            byte[] value = unhex(f.length > 4 ? f[4] : "");
            chr.setValue(value);
            synchronized (LOCK) { sGattOps++; }
            if (gatt.huskCallback() != null) {
                try {
                    gatt.huskCallback().onCharacteristicChanged(
                            gatt, chr, value);
                } catch (Throwable ignored) {}
            }
            break;
        }
        case "charWrite": {
            BluetoothGatt gatt = gattFor(f[1]);
            BluetoothGattCharacteristic chr = findChar(gatt, f[2], f[3]);
            if (gatt == null || chr == null) break;
            int status = Integer.parseInt(f[4]);
            synchronized (LOCK) { sGattOps++; }
            if (gatt.huskCallback() != null) {
                try {
                    gatt.huskCallback().onCharacteristicWrite(
                            gatt, chr, status);
                } catch (Throwable ignored) {}
            }
            break;
        }
        case "descRead": {
            BluetoothGatt gatt = gattFor(f[1]);
            BluetoothGattCharacteristic chr = findChar(gatt, f[2], f[3]);
            if (gatt == null || chr == null) break;
            BluetoothGattDescriptor desc =
                    chr.getDescriptor(UUID.fromString(f[4]));
            if (desc == null) break;
            int status = Integer.parseInt(f[5]);
            byte[] value = unhex(f.length > 6 ? f[6] : "");
            desc.setValue(value);
            synchronized (LOCK) { sGattOps++; }
            if (gatt.huskCallback() != null) {
                try {
                    gatt.huskCallback().onDescriptorRead(
                            gatt, desc, status, value);
                } catch (Throwable ignored) {}
            }
            break;
        }
        case "descWrite": {
            BluetoothGatt gatt = gattFor(f[1]);
            BluetoothGattCharacteristic chr = findChar(gatt, f[2], f[3]);
            if (gatt == null || chr == null) break;
            BluetoothGattDescriptor desc =
                    chr.getDescriptor(UUID.fromString(f[4]));
            if (desc == null) break;
            int status = Integer.parseInt(f[5]);
            synchronized (LOCK) { sGattOps++; }
            if (gatt.huskCallback() != null) {
                try {
                    gatt.huskCallback().onDescriptorWrite(gatt, desc, status);
                } catch (Throwable ignored) {}
            }
            break;
        }
        case "notify": {
            synchronized (LOCK) { sGattOps++; }
            android.util.Log.i("Husk", "bt-guest: notify addr=" + f[1]
                    + " status=" + f[4] + " on=" + f[5]
                    + " gatt=" + sGattOps + " src=overlay-0e04bc77");
            break;
        }
        case "rssi": {
            BluetoothGatt gatt = gattFor(f[1]);
            if (gatt == null || gatt.huskCallback() == null) break;
            try {
                gatt.huskCallback().onReadRemoteRssi(
                        gatt, Integer.parseInt(f[3]),
                        Integer.parseInt(f[2]));
            } catch (Throwable ignored) {}
            break;
        }
        case "adv": {
            int code = Integer.parseInt(f[1]);
            AdvertiseCallback cb;
            AdvertiseSettings settings;
            synchronized (LOCK) { cb = sAdvCb; settings = sAdvSettings; }
            if (cb != null) {
                try {
                    if (code == 0) cb.onStartSuccess(settings);
                    else cb.onStartFailure(code);
                } catch (Throwable ignored) {}
            }
            break;
        }
        default:
            break;
        }
    }
}
