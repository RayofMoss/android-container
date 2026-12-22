/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * Full.java — guest full-feature bridge (internal w71).
 * Shadows call here; natives forward JSON ops to the template
 * iOS implementations. Event poll thread delivers speech /
 * notification-action / GATT-server / clipboard events.
 * src=overlay-0a894934 in logs proves this dex is loaded.
 */
package husk;

import android.content.ContentValues;
import android.content.Intent;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.Rect;
import android.net.Uri;
import android.os.Bundle;
import android.view.Surface;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

public final class Full {
    private Full() {}

    public static native String call(String op, String json);
    public static native void logProof();

    public static final int CALENDAR_BIT = 1024;
    private static long sCalls, sCalRows, sSpeech, sBio, sMedia;
    private static long sCamFrames, sShare, sDoc, sClip, sNotifAct;
    private static long sBtSrv, sStatus;

    public static JSONObject op(String name, JSONObject arg) {
        sCalls++;
        try {
            String r = call(name, arg == null ? "{}" : arg.toString());
            return new JSONObject(r == null ? "{\"ok\":0}" : r);
        } catch (Throwable t) {
            android.util.Log.w("Husk", "full: op " + name + " failed", t);
            try { return new JSONObject("{\"ok\":0}"); }
            catch (Throwable e) { return new JSONObject(); }
        }
    }
    public static JSONObject op(String name) { return op(name, null); }

    public static void proof(String what) {
        android.util.Log.i("Husk", "full-guest: " + what
            + " calls=" + sCalls + " calRows=" + sCalRows
            + " speech=" + sSpeech + " bio=" + sBio
            + " media=" + sMedia + " camFrames=" + sCamFrames
            + " share=" + sShare + " doc=" + sDoc
            + " clip=" + sClip + " notifAct=" + sNotifAct
            + " btSrv=" + sBtSrv + " status=" + sStatus
            + " mask=" + Permissions.safeMask() + " src=overlay-0a894934");
        try { logProof(); } catch (Throwable ignored) {}
        try { op("proof"); } catch (Throwable ignored) {}
    }

    // ---- status kinds (mirror apkcontainer_perm.h)
    public static int statusKind(int kind) {
        sStatus++;
        try { return op("status", new JSONObject().put("kind", kind))
                .optInt("status", 0); }
        catch (Throwable t) { return 0; }
    }
    public static int requestKind(int kind) {
        sStatus++;
        try { return op("request", new JSONObject().put("kind", kind))
                .optInt("status", 0); }
        catch (Throwable t) { return 0; }
    }
    /** 0 unknown, 1 allowed, 2 denied (local network / tracking). */
    public static int localNetStatus() {
        sStatus++;
        return op("localNetProbe").optInt("status", 0);
    }
    public static int trackingStatus() { return statusKind(13); }

    // ================= calendar / reminders =================
    public static boolean isCalendarUri(Uri uri) {
        return uri != null && "com.android.calendar".equals(uri.getAuthority());
    }
    private static boolean calendarGate(String perm) {
        if ((Permissions.safeMask() & CALENDAR_BIT) == 0) {
            proof("calendar switch-off blocked");
            return false;
        }
        if (Permissions.checkSafe(perm) == 0) return true;
        try { return Permissions.requestOne(perm) == 0; }
        catch (Throwable t) { return false; }
    }
    private static JSONObject sCalCache;
    private static long sCalCacheAt;
    private static synchronized JSONObject calendarData() {
        long now = System.currentTimeMillis();
        if (sCalCache != null && now - sCalCacheAt < 5000) return sCalCache;
        sCalCache = op("calendarFetch");
        sCalCacheAt = now;
        return sCalCache;
    }
    public static Cursor calendarQuery(Uri uri, String[] proj, String sel,
                                       String[] args, String sort) {
        String path = uri.getPath() == null ? "" : uri.getPath();
        boolean reminders = path.contains("reminder");
        boolean calendars = path.startsWith("/calendars");
        boolean instances = path.startsWith("/instances");
        String[] cols = proj != null ? proj
            : new String[] {"_id", "title", "dtstart", "dtend"};
        MatrixCursor c = new MatrixCursor(cols);
        if (!calendarGate("android.permission.READ_CALENDAR")) return c;
        JSONObject data = calendarData();
        JSONArray rows = calendars ? data.optJSONArray("calendars")
            : reminders ? data.optJSONArray("reminders")
            : data.optJSONArray("events");
        if (rows == null) return c;
        long idSeq = 1;
        for (int i = 0; i < rows.length(); i++) {
            JSONObject r = rows.optJSONObject(i);
            if (r == null) continue;
            Object[] row = new Object[cols.length];
            for (int k = 0; k < cols.length; k++) {
                row[k] = calendarColumn(cols[k], r, idSeq);
            }
            idSeq++;
            c.addRow(row);
        }
        sCalRows += c.getCount();
        proof("calendar query " + path + " rows=" + c.getCount()
            + (instances ? " instances" : ""));
        return c;
    }
    private static Object calendarColumn(String col, JSONObject r, long id) {
        switch (col) {
        case "_id": case "event_id": case "calendar_id":
            return r.has("id") && r.opt("id") instanceof Number
                ? r.optLong("id") : id;
        case "title": case "name": case "calendar_displayName":
            return r.optString("title", r.optString("name", ""));
        case "description": return r.optString("description", "");
        case "eventLocation": case "location":
            return r.optString("location", "");
        case "dtstart": case "begin": case "startDay":
            return r.optLong("dtstart");
        case "dtend": case "end": case "endDay":
            return r.optLong("dtend");
        case "allDay": return r.optInt("allDay");
        case "calendar_display_name": case "account_name":
            return r.optString("calendar", r.optString("account", ""));
        case "account_type": return "com.apple.eventkit";
        case "eventTimezone": return r.optString("timezone", "");
        case "rrule": return r.optString("rrule", "");
        case "visible": return 1;
        case "sync_events": return 1;
        case "canOrganizerRespond": return 0;
        case "completed": return r.optInt("completed");
        case "priority": return r.optInt("priority");
        case "eventStatus": return 1;
        case "hasAlarm": return 0;
        case "isPrimary": return 1;
        default: return null;
        }
    }
    public static Uri calendarInsert(Uri uri, ContentValues v) {
        if (!calendarGate("android.permission.WRITE_CALENDAR")) return null;
        try {
            JSONObject a = valuesToJson(v);
            a.put("reminder", uri.getPath() != null
                && uri.getPath().contains("reminder"));
            JSONObject r = op("calendarSave", a);
            sCalCache = null;
            proof("calendar insert ok=" + r.optInt("ok"));
            if (r.optInt("ok") != 1) return null;
            return Uri.withAppendedPath(uri, r.optString("id", "1"));
        } catch (Throwable t) { return null; }
    }
    public static int calendarUpdate(Uri uri, ContentValues v,
                                     String sel, String[] args) {
        if (!calendarGate("android.permission.WRITE_CALENDAR")) return 0;
        try {
            JSONObject a = valuesToJson(v);
            a.put("reminder", uri.getPath() != null
                && uri.getPath().contains("reminder"));
            String id = lastSegment(uri);
            if (!id.isEmpty() && !a.has("id")) a.put("id", id);
            JSONObject r = op("calendarSave", a);
            sCalCache = null;
            proof("calendar update ok=" + r.optInt("ok"));
            return r.optInt("ok") == 1 ? 1 : 0;
        } catch (Throwable t) { return 0; }
    }
    public static int calendarDelete(Uri uri, String sel, String[] args) {
        if (!calendarGate("android.permission.WRITE_CALENDAR")) return 0;
        try {
            JSONObject r = op("calendarDelete",
                new JSONObject().put("id", lastSegment(uri)));
            sCalCache = null;
            proof("calendar delete ok=" + r.optInt("ok"));
            return r.optInt("ok") == 1 ? 1 : 0;
        } catch (Throwable t) { return 0; }
    }
    private static String lastSegment(Uri uri) {
        List<String> seg = uri.getPathSegments();
        return seg.isEmpty() ? "" : seg.get(seg.size() - 1);
    }
    private static JSONObject valuesToJson(ContentValues v) throws Exception {
        JSONObject a = new JSONObject();
        if (v == null) return a;
        for (String key : v.keySet()) {
            Object val = v.get(key);
            String k = key;
            if (k.equals("eventLocation")) k = "location";
            if (k.equals("allDay")) {
                a.put("allDay", val instanceof Number
                    && ((Number) val).intValue() != 0);
                continue;
            }
            a.put(k, val == null ? "" : val);
        }
        return a;
    }
    /** ACTION_INSERT calendar intent -> EventKit save. */
    public static boolean calendarInsertIntent(Intent i) {
        if (!calendarGate("android.permission.WRITE_CALENDAR")) return false;
        try {
            JSONObject a = new JSONObject();
            a.put("title", i.getStringExtra("title") != null
                ? i.getStringExtra("title") : "");
            a.put("description", i.getStringExtra("description") != null
                ? i.getStringExtra("description") : "");
            a.put("location", i.getStringExtra("eventLocation") != null
                ? i.getStringExtra("eventLocation") : "");
            a.put("dtstart", i.getLongExtra("beginTime",
                System.currentTimeMillis()));
            a.put("dtend", i.getLongExtra("endTime",
                System.currentTimeMillis() + 3600000));
            a.put("allDay", i.getBooleanExtra("allDay", false));
            JSONObject r = op("calendarSave", a);
            sCalCache = null;
            proof("calendar intent insert ok=" + r.optInt("ok"));
            return r.optInt("ok") == 1;
        } catch (Throwable t) { return false; }
    }

    // ================= media store =================
    public static boolean isMediaUri(Uri uri) {
        return uri != null && "media".equals(uri.getAuthority());
    }
    private static String mediaType(Uri uri) {
        String p = uri.getPath() == null ? "" : uri.getPath();
        if (p.contains("/audio")) return "audio";
        if (p.contains("/video")) return "video";
        return "image";
    }
    private static final Map<String, JSONObject> sMediaRows =
        new HashMap<>();
    public static Cursor mediaQuery(Uri uri, String[] proj, String sel,
                                    String[] args, String sort) {
        String type = mediaType(uri);
        String[] cols = proj != null ? proj
            : new String[] {"_id", "_display_name", "title", "duration"};
        MatrixCursor c = new MatrixCursor(cols);
        try {
            JSONObject data = op("mediaFetch",
                new JSONObject().put("type", type));
            JSONArray rows = data.optJSONArray("rows");
            if (rows == null) return c;
            for (int i = 0; i < rows.length(); i++) {
                JSONObject r = rows.optJSONObject(i);
                if (r == null) continue;
                synchronized (sMediaRows) {
                    sMediaRows.put(type + "/" + r.optLong("id"), r);
                }
                Object[] row = new Object[cols.length];
                for (int k = 0; k < cols.length; k++) {
                    row[k] = mediaColumn(cols[k], r, uri);
                }
                c.addRow(row);
            }
            sMedia += c.getCount();
            proof("media query " + type + " rows=" + c.getCount());
        } catch (Throwable t) {
            android.util.Log.w("Husk", "full: media query failed", t);
        }
        return c;
    }
    private static Object mediaColumn(String col, JSONObject r, Uri uri) {
        switch (col) {
        case "_id": return r.optLong("id");
        case "title": case "_display_name": case "name":
            return r.optString("title", "");
        case "artist": return r.optString("artist", "");
        case "album": return r.optString("album", "");
        case "duration": return r.optLong("duration");
        case "track": return r.optInt("track");
        case "year": return r.optInt("year");
        case "mime_type": return r.optString("mime", "");
        case "_size": case "size": return r.optLong("size");
        case "date_added": case "date_modified":
            return r.optLong("dateAdded");
        case "width": return r.optInt("width");
        case "height": return r.optInt("height");
        case "_data": return r.optString("path", "");
        case "is_music": return 1;
        case "album_id": case "artist_id": return 1L;
        default: return null;
        }
    }
    /** content://media/.../id -> exported file path (or ""). */
    public static String mediaExportPath(Uri uri) {
        String type = mediaType(uri);
        String id = lastSegment(uri);
        JSONObject row;
        synchronized (sMediaRows) { row = sMediaRows.get(type + "/" + id); }
        if (row == null) {
            mediaQuery(uri, new String[] {"_id"}, null, null, null);
            synchronized (sMediaRows) {
                row = sMediaRows.get(type + "/" + id);
            }
        }
        if (row == null) return "";
        if (!row.optString("path", "").isEmpty()
                && new File(row.optString("path")).exists()) {
            return row.optString("path");
        }
        try {
            JSONObject r = op("mediaExport", new JSONObject()
                .put("type", type)
                .put("persistentId", row.optString("persistentId", "")));
            proof("media export ok=" + r.optInt("ok"));
            return r.optString("path", "");
        } catch (Throwable t) { return ""; }
    }

    // ================= share / files =================
    public static String resolvePath(Uri uri) {
        if (uri == null) return "";
        String scheme = uri.getScheme();
        if ("file".equals(scheme) || scheme == null) {
            return uri.getPath() == null ? "" : uri.getPath();
        }
        if (isMediaUri(uri)) return mediaExportPath(uri);
        if ("husk.documents".equals(uri.getAuthority())) {
            String enc = uri.getEncodedPath();
            if (enc != null && enc.startsWith("/document/")) {
                return Uri.decode(enc.substring("/document/".length()));
            }
        }
        // App FileProvider / other content: try _data column.
        try {
            Cursor c = ContextImpl.app().getContentResolver().query(uri,
                new String[] {"_data"}, null, null, null);
            if (c != null && c.moveToFirst()) {
                String p = c.getString(0);
                c.close();
                if (p != null && new File(p).exists()) return p;
            }
        } catch (Throwable ignored) {}
        // Copy stream to cache as last resort.
        try (java.io.InputStream in =
                 ContextImpl.app().getContentResolver().openInputStream(uri)) {
            File out = new File(cacheDir(),
                "share-" + System.currentTimeMillis());
            try (java.io.OutputStream os =
                     new java.io.FileOutputStream(out)) {
                byte[] buf = new byte[65536];
                int n;
                while ((n = in.read(buf)) > 0) os.write(buf, 0, n);
            }
            return out.getAbsolutePath();
        } catch (Throwable t) { return ""; }
    }
    public static File cacheDir() {
        try {
            File d = ContextImpl.app().getCacheDir();
            if (d != null) { d.mkdirs(); return d; }
        } catch (Throwable ignored) {}
        return new File("/tmp");
    }
    /** ACTION_SEND / SEND_MULTIPLE -> iOS share sheet (blocking). */
    public static void shareIntent(final Intent i) {
        new Thread(() -> {
            try {
                JSONObject a = new JSONObject();
                String text = i.getStringExtra(Intent.EXTRA_TEXT);
                String subject = i.getStringExtra(Intent.EXTRA_SUBJECT);
                StringBuilder sb = new StringBuilder();
                if (subject != null) sb.append(subject);
                if (text != null) {
                    if (sb.length() > 0) sb.append("\n");
                    sb.append(text);
                }
                a.put("text", sb.toString());
                JSONArray paths = new JSONArray();
                Uri stream = null;
                try { stream = i.getParcelableExtra(Intent.EXTRA_STREAM); }
                catch (Throwable ignored) {}
                if (stream != null) {
                    String p = resolvePath(stream);
                    if (!p.isEmpty()) paths.put(p);
                }
                try {
                    ArrayList<Uri> list =
                        i.getParcelableArrayListExtra(Intent.EXTRA_STREAM);
                    if (list != null) for (Uri u : list) {
                        String p = resolvePath(u);
                        if (!p.isEmpty()) paths.put(p);
                    }
                } catch (Throwable ignored) {}
                a.put("paths", paths);
                JSONObject r = op("share", a);
                sShare++;
                proof("share done=" + r.optInt("completed")
                    + " files=" + paths.length());
            } catch (Throwable t) {
                android.util.Log.w("Husk", "full: share failed", t);
            }
        }, "apkcontainer-share").start();
    }
    public static String mediaMimeType(Uri uri) {
        String t = mediaType(uri);
        if ("audio".equals(t)) return "audio/*";
        if ("video".equals(t)) return "video/*";
        if ("image".equals(t)) return "image/*";
        return "*/*";
    }
    public static Uri createDocument(Intent i) {
        String name = i.getStringExtra(Intent.EXTRA_TITLE);
        String path = createDocument(name, i.getType());
        return path == null || path.isEmpty() ? null
            : Uri.fromFile(new File(path));
    }
    /** CREATE_DOCUMENT -> export picker, returns writable path. */
    public static String createDocument(String name, String mime) {
        try {
            JSONObject r = op("createDoc", new JSONObject()
                .put("name", name == null ? "file" : name)
                .put("mime", mime == null ? "" : mime));
            sDoc++;
            proof("createDoc ok=" + r.optInt("ok"));
            return r.optString("path", "");
        } catch (Throwable t) { return ""; }
    }

    // ================= biometric =================
    /** Blocking Face ID / passcode. Returns {ok,error,biometry}. */
    public static JSONObject biometric(String title, boolean allowPasscode) {
        try {
            JSONObject r = op("biometric", new JSONObject()
                .put("title", title == null ? "" : title)
                .put("allowPasscode", allowPasscode));
            sBio++;
            proof("biometric ok=" + r.optInt("ok"));
            return r;
        } catch (Throwable t) { return new JSONObject(); }
    }

    // ================= speech =================
    public interface SpeechCallback {
        void onEvent(String event, Bundle results, int error);
    }
    private static SpeechCallback sSpeechCb;
    public static boolean speechStart(String locale, boolean onDevice,
                                      SpeechCallback cb) {
        sSpeechCb = cb;
        ensureEventThread();
        try {
            JSONObject r = op("speechStart", new JSONObject()
                .put("locale", locale == null ? "" : locale)
                .put("onDevice", onDevice));
            sSpeech++;
            proof("speech start ok=" + r.optInt("ok"));
            return r.optInt("ok") == 1;
        } catch (Throwable t) { return false; }
    }
    public static void speechStop() { op("speechStop"); }
    public static void speechCancel() { op("speechCancel"); }

    // ================= text to speech =================
    public interface TtsCallback {
        void onDone(String utteranceId, boolean error);
    }
    private static TtsCallback sTtsCb;
    private static long sTtsSpeak, sTtsDone;
    public static boolean ttsSpeak(String text, String utteranceId,
                                   boolean flush, float rate,
                                   float pitch, String lang,
                                   TtsCallback cb) {
        sTtsCb = cb;
        ensureEventThread();
        try {
            JSONObject r = op("ttsSpeak", new JSONObject()
                .put("text", text == null ? "" : text)
                .put("utteranceId",
                     utteranceId == null ? "" : utteranceId)
                .put("flush", flush)
                .put("rate", rate)
                .put("pitch", pitch)
                .put("lang", lang == null ? "" : lang));
            boolean ok = r.optInt("ok") == 1;
            if (ok) sTtsSpeak++;
            android.util.Log.i("Husk",
                "tts: speak count=" + sTtsSpeak
                + " done=" + sTtsDone
                + " result=" + (ok ? "ok" : "error")
                + " src=overlay-0a894934");
            return ok;
        } catch (Throwable t) { return false; }
    }
    public static void ttsStop() { op("ttsStop"); }

    // ================= camera preview / record =================
    private static volatile boolean sCamRunning;
    private static Thread sCamThread;
    private static final List<Surface> sCamSurfaces = new ArrayList<>();
    private static long sCamDelivered;
    /** Start iOS capture; frames drawn into every target surface. */
    public static synchronized boolean cameraStart(String facing,
                                                   List<Surface> targets) {
        sCamSurfaces.clear();
        if (targets != null) sCamSurfaces.addAll(targets);
        try {
            JSONObject r = op("camStart", new JSONObject()
                .put("facing", facing == null ? "back" : facing));
            if (r.optInt("ok") != 1) return false;
        } catch (Throwable t) { return false; }
        if (sCamRunning) return true;
        sCamRunning = true;
        sCamThread = new Thread(() -> {
            File frame = new File(cacheDir(), "camframe.jpg");
            while (sCamRunning) {
                try {
                    JSONObject r = op("camFrame", new JSONObject()
                        .put("path", frame.getAbsolutePath()));
                    if (r.optInt("ok") == 1) {
                        Bitmap bmp = BitmapFactory.decodeFile(
                            frame.getAbsolutePath());
                        if (bmp != null) {
                            List<Surface> targetsCopy;
                            synchronized (Full.class) {
                                targetsCopy = new ArrayList<>(sCamSurfaces);
                            }
                            for (Surface s : targetsCopy) {
                                drawToSurface(s, bmp);
                            }
                            sCamDelivered++;
                            sCamFrames = sCamDelivered;
                            if (sCamDelivered % 30 == 1) {
                                proof("camera frames=" + sCamDelivered);
                            }
                        }
                    }
                    Thread.sleep(33);
                } catch (Throwable t) {
                    try { Thread.sleep(100); } catch (Throwable ignored) {}
                }
            }
        }, "apkcontainer-camera");
        sCamThread.start();
        return true;
    }
    public static synchronized void cameraAddSurface(Surface s) {
        if (s != null && !sCamSurfaces.contains(s)) sCamSurfaces.add(s);
    }
    public static synchronized void cameraStop() {
        sCamRunning = false;
        sCamSurfaces.clear();
        op("camStop");
        proof("camera stop frames=" + sCamDelivered);
    }
    public static boolean cameraRunning() { return sCamRunning; }
    public static long cameraFrames() { return sCamDelivered; }
    private static void drawToSurface(Surface s, Bitmap bmp) {
        Canvas c = null;
        try {
            c = s.lockCanvas(null);
            if (c == null) return;
            c.drawBitmap(bmp, null,
                new Rect(0, 0, c.getWidth(), c.getHeight()), null);
        } catch (Throwable ignored) {
        } finally {
            if (c != null) {
                try { s.unlockCanvasAndPost(c); } catch (Throwable ignored) {}
            }
        }
    }
    public static String cameraPhoto(String path) {
        try {
            JSONObject r = op("camPhoto", new JSONObject()
                .put("path", path == null ? "" : path));
            proof("camera photo ok=" + r.optInt("ok"));
            return r.optString("path", "");
        } catch (Throwable t) { return ""; }
    }
    public static String recordStart(String path) {
        try {
            JSONObject r = op("recordStart", new JSONObject()
                .put("path", path == null ? "" : path));
            proof("record start ok=" + r.optInt("ok"));
            return r.optString("path", "");
        } catch (Throwable t) { return ""; }
    }
    public static JSONObject recordStop() {
        JSONObject r = op("recordStop");
        proof("record stop ok=" + r.optInt("ok")
            + " dur=" + r.optLong("durationMs"));
        return r;
    }
    public static String videoCapture(String path) {
        try {
            JSONObject r = op("videoCapture", new JSONObject()
                .put("path", path == null ? "" : path));
            proof("videoCapture ok=" + r.optInt("ok"));
            return r.optString("path", "");
        } catch (Throwable t) { return ""; }
    }

    // ================= clipboard =================
    public static int clipboardCount() {
        return op("clipboardCount").optInt("count", 0);
    }
    public static String clipboardGetImage() {
        String p = op("clipboardGetImage").optString("path", "");
        if (!p.isEmpty()) { sClip++; proof("clipboard getImage"); }
        return p;
    }
    public static boolean clipboardSetImage(String path) {
        try {
            JSONObject r = op("clipboardSetImage",
                new JSONObject().put("path", path));
            if (r.optInt("ok") == 1) { sClip++; proof("clipboard setImage"); }
            return r.optInt("ok") == 1;
        } catch (Throwable t) { return false; }
    }

    // ================= notification actions =================
    private static final Map<String, android.app.PendingIntent[]>
        sNotifActions = new HashMap<>();
    private static final Map<String, android.app.PendingIntent>
        sNotifContent = new HashMap<>();
    public static boolean notifyWithActions(String ident, String title,
            String body, android.app.Notification n) {
        ensureEventThread();
        try {
            JSONArray acts = new JSONArray();
            List<android.app.PendingIntent> pis = new ArrayList<>();
            if (n != null && n.actions != null) {
                for (int i = 0; i < n.actions.length && i < 4; i++) {
                    android.app.Notification.Action a = n.actions[i];
                    if (a == null || a.title == null) continue;
                    boolean reply = a.getRemoteInputs() != null
                        && a.getRemoteInputs().length > 0;
                    acts.put(new JSONObject()
                        .put("id", "a" + i)
                        .put("title", a.title.toString())
                        .put("reply", reply)
                        .put("foreground", a.actionIntent != null));
                    pis.add(a.actionIntent);
                }
            }
            synchronized (sNotifActions) {
                sNotifActions.put(ident,
                    pis.toArray(new android.app.PendingIntent[0]));
                if (n != null && n.contentIntent != null) {
                    sNotifContent.put(ident, n.contentIntent);
                }
            }
            JSONObject r = op("notifyActions", new JSONObject()
                .put("ident", ident).put("title", title)
                .put("body", body).put("actions", acts));
            sNotifAct++;
            proof("notifyActions posted actions=" + acts.length());
            return r.optInt("ok") == 1;
        } catch (Throwable t) { return false; }
    }

    // ================= GATT server =================
    public interface BtServerCallback {
        void onEvent(JSONObject e);
    }
    private static BtServerCallback sBtCb;
    public static boolean btServerStart(JSONArray services,
                                        BtServerCallback cb) {
        sBtCb = cb;
        ensureEventThread();
        try {
            JSONObject r = op("btServerStart",
                new JSONObject().put("services", services));
            sBtSrv++;
            proof("btServer start ok=" + r.optInt("ok"));
            return r.optInt("ok") == 1;
        } catch (Throwable t) { return false; }
    }
    public static void btServerStop() { op("btServerStop"); }
    public static boolean btServerNotify(String chr, byte[] value) {
        try {
            JSONObject r = op("btServerNotify", new JSONObject()
                .put("chr", chr).put("valueHex", hex(value)));
            if (r.optInt("ok") == 1) { sBtSrv++; proof("btServer notify"); }
            return r.optInt("ok") == 1;
        } catch (Throwable t) { return false; }
    }
    public static void btServerSetValue(String chr, byte[] value) {
        try {
            op("btServerSetValue", new JSONObject()
                .put("chr", chr).put("valueHex", hex(value)));
        } catch (Throwable ignored) {}
    }
    public static String hex(byte[] b) {
        if (b == null) return "";
        StringBuilder sb = new StringBuilder();
        for (byte v : b) sb.append(String.format("%02x", v));
        return sb.toString();
    }
    public static byte[] unhex(String s) {
        if (s == null) return new byte[0];
        byte[] out = new byte[s.length() / 2];
        for (int i = 0; i < out.length; i++) {
            out[i] = (byte) Integer.parseInt(
                s.substring(i * 2, i * 2 + 2), 16);
        }
        return out;
    }
    public static void advDropped(int count) {
        try {
            op("advDropped", new JSONObject().put("count", count));
            proof("adv manufacturer/service data dropped=" + count);
        } catch (Throwable ignored) {}
    }

    // ================= event poll thread =================
    private static volatile boolean sEventThread;
    private static int sLastClipCount = -1;
    private static final List<Runnable> sClipListeners = new ArrayList<>();
    public static void addClipboardListener(Runnable r) {
        synchronized (sClipListeners) { sClipListeners.add(r); }
        ensureEventThread();
    }
    public static void removeClipboardListener(Runnable r) {
        synchronized (sClipListeners) { sClipListeners.remove(r); }
    }
    public static synchronized void ensureEventThread() {
        if (sEventThread) return;
        sEventThread = true;
        Thread t = new Thread(() -> {
            while (true) {
                try {
                    JSONObject r = op("poll");
                    JSONArray evs = r.optJSONArray("events");
                    if (evs != null) {
                        for (int i = 0; i < evs.length(); i++) {
                            JSONObject e = evs.optJSONObject(i);
                            if (e != null) dispatchEvent(e);
                        }
                    }
                    // Clipboard change watch (UIPasteboard count).
                    List<Runnable> listeners;
                    synchronized (sClipListeners) {
                        listeners = new ArrayList<>(sClipListeners);
                    }
                    if (!listeners.isEmpty()) {
                        int count = clipboardCount();
                        if (sLastClipCount >= 0 && count != sLastClipCount) {
                            sClip++;
                            proof("clipboard changed count=" + count);
                            for (Runnable r2 : listeners) {
                                try { r2.run(); } catch (Throwable ignored) {}
                            }
                        }
                        sLastClipCount = count;
                    }
                    Thread.sleep(400);
                } catch (Throwable t2) {
                    try { Thread.sleep(1000); } catch (Throwable ignored) {}
                }
            }
        }, "apkcontainer-full-events");
        t.setDaemon(true);
        t.start();
    }
    private static void dispatchEvent(JSONObject e) {
        String type = e.optString("type", "");
        if ("speech".equals(type)) {
            SpeechCallback cb = sSpeechCb;
            if (cb == null) return;
            String event = e.optString("event", "");
            Bundle b = new Bundle();
            ArrayList<String> alts = new ArrayList<>();
            JSONArray arr = e.optJSONArray("alts");
            if (arr != null) for (int i = 0; i < arr.length(); i++) {
                alts.add(arr.optString(i));
            }
            if (alts.isEmpty() && !e.optString("text", "").isEmpty()) {
                alts.add(e.optString("text"));
            }
            b.putStringArrayList(
                android.speech.SpeechRecognizer.RESULTS_RECOGNITION, alts);
            sSpeech++;
            proof("speech event=" + event);
            cb.onEvent(event, b, e.optInt("error", 0));
        } else if ("tts".equals(type)) {
            sTtsDone++;
            android.util.Log.i("Husk",
                "tts: done count=" + sTtsDone
                + " speak=" + sTtsSpeak
                + " src=overlay-0a894934");
            TtsCallback cb = sTtsCb;
            if (cb != null) cb.onDone(
                e.optString("utteranceId", ""),
                e.optInt("error", 0) != 0);
        } else if ("notifAction".equals(type)) {
            String ident = e.optString("ident", "");
            String action = e.optString("action", "");
            String reply = e.optString("reply", "");
            sNotifAct++;
            proof("notif action=" + action + " replyLen=" + reply.length());
            android.app.PendingIntent pi = null;
            synchronized (sNotifActions) {
                if (action.startsWith("a")) {
                    try {
                        int idx = Integer.parseInt(action.substring(1));
                        android.app.PendingIntent[] arr =
                            sNotifActions.get(ident);
                        if (arr != null && idx < arr.length) pi = arr[idx];
                    } catch (Throwable ignored) {}
                }
                if (pi == null) pi = sNotifContent.get(ident);
            }
            if (pi != null) {
                try {
                    Intent fill = new Intent();
                    if (!reply.isEmpty()) {
                        Bundle results = new Bundle();
                        results.putString("reply", reply);
                        results.putString(
                            android.app.RemoteInput.RESULTS_CLIP_LABEL,
                            reply);
                        // RemoteInput.addResultsToIntent shape:
                        fill.putExtra("android.remoteinput.resultsData",
                            results);
                        fill.putExtra("reply", reply);
                    }
                    pi.send(ContextImpl.app(), 0, fill);
                } catch (Throwable t) {
                    android.util.Log.w("Husk",
                        "full: notif action send failed", t);
                }
            }
        } else if ("btServer".equals(type)) {
            sBtSrv++;
            proof("btServer event=" + e.optString("event", ""));
            BtServerCallback cb = sBtCb;
            if (cb != null) cb.onEvent(e);
        }
    }
}
