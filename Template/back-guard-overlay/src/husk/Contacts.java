/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * W53: guest contacts bridge. The ContentResolver shadow routes
 * com.android.contacts queries/writes here; natives gate on the
 * contacts switch (mask bit 512, DEFAULT OFF — switch off means
 * empty cursor, no iOS prompt) and forward to the template
 * Contacts hub. Rows are built for Contacts / Data / Phone /
 * Email / Postal / RawContacts / Groups / PhoneLookup tables.
 * src=overlay-0a894934 in logs proves this dex is the loaded one.
 */
package husk;

import android.content.ContentProviderOperation;
import android.content.ContentProviderResult;
import android.content.ContentValues;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

public final class Contacts {
    private Contacts() {}

    public static native String fetch();
    public static native String groups();
    public static native int save(String json);
    public static native int delete(int id);
    public static native void logProof();

    public static final int MASK_BIT = 512;
    private static long sQueries, sRows, sWrites;
    private static JSONArray sCache;
    private static long sCacheAt;

    public static boolean switchOn() {
        return (Permissions.safeMask() & MASK_BIT) != 0;
    }

    public static boolean isContactsUri(Uri uri) {
        if (uri == null) return false;
        String a = uri.getAuthority();
        return "com.android.contacts".equals(a) || "contacts".equals(a);
    }

    private static void proof(String what) {
        android.util.Log.i("Husk", "contacts-guest: " + what
                + " queries=" + sQueries + " rows=" + sRows
                + " writes=" + sWrites + " mask=" + Permissions.safeMask()
                + " src=overlay-0a894934");
        try { logProof(); } catch (Throwable ignored) {}
    }

    /** Permission gate: switch off -> no prompt, no data. Switch
     *  on -> request READ_CONTACTS once (blocking; queries may
     *  run on the guest main thread, the prompt is system UI). */
    private static boolean gate(String perm) {
        if (!switchOn()) {
            proof("switch-off blocked");
            return false;
        }
        if (Permissions.checkSafe(perm) == 0) return true;
        try {
            return Permissions.requestOne(perm) == 0;
        } catch (Throwable t) {
            return false;
        }
    }

    private static synchronized JSONArray load() {
        long now = System.currentTimeMillis();
        if (sCache != null && now - sCacheAt < 5000) return sCache;
        String json = "";
        try { json = fetch(); } catch (Throwable ignored) {}
        JSONArray arr;
        try {
            arr = (json == null || json.isEmpty())
                    ? new JSONArray() : new JSONArray(json);
        } catch (Throwable t) {
            arr = new JSONArray();
        }
        sCache = arr;
        sCacheAt = now;
        return arr;
    }

    private static synchronized void invalidate() {
        sCache = null;
        sCacheAt = 0;
    }

    // MARK: row building

    private static Map<String, Object> row(Object... kv) {
        Map<String, Object> m = new HashMap<>();
        for (int i = 0; i + 1 < kv.length; i += 2) {
            m.put((String) kv[i], kv[i + 1]);
        }
        return m;
    }

    private static String str(JSONObject o, String k) {
        String v = o.optString(k, "");
        return v == null ? "" : v;
    }

    private static List<Map<String, Object>> contactRows(JSONArray all) {
        List<Map<String, Object>> out = new ArrayList<>();
        for (int i = 0; i < all.length(); i++) {
            JSONObject c = all.optJSONObject(i);
            if (c == null) continue;
            int id = c.optInt("id");
            JSONArray phones = c.optJSONArray("phones");
            out.add(row(
                    "_id", id,
                    "lookup", str(c, "lookup"),
                    "display_name", str(c, "name"),
                    "display_name_alt", str(c, "name"),
                    "display_name_source", 40,
                    "phonetic_name", null,
                    "sort_key", str(c, "name"),
                    "sort_key_alt", str(c, "name"),
                    "has_phone_number",
                        phones != null && phones.length() > 0 ? 1 : 0,
                    "starred", 0,
                    "in_visible_group", 1,
                    "times_contacted", 0,
                    "last_time_contacted", null,
                    "custom_ringtone", null,
                    "send_to_voicemail", 0,
                    "photo_id", null,
                    "photo_uri", null,
                    "photo_thumb_uri", null,
                    "photo_file_id", null,
                    "name_raw_contact_id", id,
                    "contact_presence", null,
                    "contact_status", null,
                    "contact_chat_capability", null,
                    "is_user_profile", 0));
        }
        return out;
    }

    private static List<Map<String, Object>> rawRows(JSONArray all) {
        List<Map<String, Object>> out = new ArrayList<>();
        for (int i = 0; i < all.length(); i++) {
            JSONObject c = all.optJSONObject(i);
            if (c == null) continue;
            int id = c.optInt("id");
            out.add(row(
                    "_id", id,
                    "contact_id", id,
                    "lookup", str(c, "lookup"),
                    "display_name", str(c, "name"),
                    "display_name_alt", str(c, "name"),
                    "account_name", null,
                    "account_type", null,
                    "source_id", str(c, "lookup"),
                    "version", 1,
                    "dirty", 0,
                    "deleted", 0,
                    "starred", 0,
                    "times_contacted", 0,
                    "last_time_contacted", null,
                    "custom_ringtone", null,
                    "send_to_voicemail", 0,
                    "aggregation_mode", 0));
        }
        return out;
    }

    private static void addData(List<Map<String, Object>> out, int[] seq,
                                JSONObject c, String mimetype,
                                Map<String, Object> fields) {
        int id = c.optInt("id");
        Map<String, Object> m = row(
                "_id", id * 1000 + (seq[0]++),
                "raw_contact_id", id,
                "contact_id", id,
                "mimetype", mimetype,
                "is_primary", 0,
                "is_super_primary", 0,
                "display_name", str(c, "name"),
                "display_name_alt", str(c, "name"),
                "lookup", str(c, "lookup"),
                "has_phone_number",
                    c.optJSONArray("phones") != null
                            && c.optJSONArray("phones").length() > 0 ? 1 : 0,
                "starred", 0,
                "in_visible_group", 1,
                "photo_id", null,
                "photo_uri", null,
                "photo_thumb_uri", null,
                "times_contacted", 0,
                "last_time_contacted", null);
        m.putAll(fields);
        out.add(m);
    }

    /** kind: null=all data, phone, email, postal, callable */
    private static List<Map<String, Object>> dataRows(JSONArray all,
                                                      String kind) {
        List<Map<String, Object>> out = new ArrayList<>();
        for (int i = 0; i < all.length(); i++) {
            JSONObject c = all.optJSONObject(i);
            if (c == null) continue;
            int[] seq = {0};
            if (kind == null) {
                addData(out, seq, c, "vnd.android.cursor.item/name", row(
                        "data1", str(c, "name"),
                        "data2", str(c, "given"),
                        "data3", str(c, "family"),
                        "data4", str(c, "prefix"),
                        "data5", str(c, "middle"),
                        "data6", str(c, "suffix")));
                if (!str(c, "nickname").isEmpty()) {
                    addData(out, seq, c, "vnd.android.cursor.item/nickname",
                            row("data1", str(c, "nickname")));
                }
                if (!str(c, "org").isEmpty() || !str(c, "title").isEmpty()) {
                    addData(out, seq, c,
                            "vnd.android.cursor.item/organization", row(
                            "data1", str(c, "org"),
                            "data4", str(c, "title"),
                            "data5", str(c, "dept")));
                }
                if (!str(c, "birthday").isEmpty()) {
                    addData(out, seq, c,
                            "vnd.android.cursor.item/contact_event", row(
                            "data1", str(c, "birthday"), "data2", 3));
                }
                JSONArray urls = c.optJSONArray("urls");
                if (urls != null) {
                    for (int k = 0; k < urls.length(); k++) {
                        addData(out, seq, c,
                                "vnd.android.cursor.item/website", row(
                                "data1", urls.optString(k), "data2", 7));
                    }
                }
            }
            if (kind == null || kind.equals("phone")
                    || kind.equals("callable")) {
                JSONArray phones = c.optJSONArray("phones");
                if (phones != null) {
                    for (int k = 0; k < phones.length(); k++) {
                        JSONObject p = phones.optJSONObject(k);
                        if (p == null) continue;
                        String num = str(p, "v");
                        addData(out, seq, c,
                                "vnd.android.cursor.item/phone_v2", row(
                                "data1", num,
                                "data2", p.optInt("type", 7),
                                "data3", str(p, "label"),
                                "data4", num.replaceAll("[^0-9+]", ""),
                                "number", num,
                                "type", p.optInt("type", 7),
                                "label", str(p, "label"),
                                "normalized_number",
                                    num.replaceAll("[^0-9+]", "")));
                    }
                }
            }
            if (kind == null || kind.equals("email")
                    || kind.equals("callable")) {
                JSONArray emails = c.optJSONArray("emails");
                if (emails != null) {
                    for (int k = 0; k < emails.length(); k++) {
                        JSONObject e = emails.optJSONObject(k);
                        if (e == null) continue;
                        addData(out, seq, c,
                                "vnd.android.cursor.item/email_v2", row(
                                "data1", str(e, "v"),
                                "data2", e.optInt("type", 3),
                                "data3", str(e, "label"),
                                "data4", str(c, "name"),
                                "address", str(e, "v"),
                                "type", e.optInt("type", 3),
                                "label", str(e, "label")));
                    }
                }
            }
            if (kind == null || kind.equals("postal")) {
                JSONArray addrs = c.optJSONArray("addrs");
                if (addrs != null) {
                    for (int k = 0; k < addrs.length(); k++) {
                        JSONObject a = addrs.optJSONObject(k);
                        if (a == null) continue;
                        addData(out, seq, c,
                                "vnd.android.cursor.item/postal-address_v2",
                                row("data1", str(a, "formatted"),
                                    "data2", a.optInt("type", 3),
                                    "data3", str(a, "label"),
                                    "data4", str(a, "street"),
                                    "data7", str(a, "city"),
                                    "data8", str(a, "state"),
                                    "data9", str(a, "postal"),
                                    "data10", str(a, "country"),
                                    "formatted_address",
                                        str(a, "formatted"),
                                    "street", str(a, "street"),
                                    "city", str(a, "city"),
                                    "region", str(a, "state"),
                                    "postcode", str(a, "postal"),
                                    "country", str(a, "country"),
                                    "type", a.optInt("type", 3),
                                    "label", str(a, "label")));
                    }
                }
            }
        }
        return out;
    }

    private static List<Map<String, Object>> groupRows() {
        List<Map<String, Object>> out = new ArrayList<>();
        String json = "[]";
        try { json = groups(); } catch (Throwable ignored) {}
        try {
            JSONArray arr = new JSONArray(json);
            for (int i = 0; i < arr.length(); i++) {
                JSONObject g = arr.optJSONObject(i);
                if (g == null) continue;
                out.add(row(
                        "_id", g.optInt("id"),
                        "title", str(g, "title"),
                        "notes", null,
                        "system_id", null,
                        "account_name", null,
                        "account_type", null,
                        "source_id", null,
                        "version", 1,
                        "dirty", 0,
                        "group_visible", 1,
                        "deleted", 0,
                        "favorites", 0,
                        "auto_add", 0,
                        "should_sync", 0));
            }
        } catch (Throwable ignored) {}
        return out;
    }

    // MARK: selection / sort / projection

    private static boolean matches(Map<String, Object> r, String selection,
                                   String[] args) {
        if (selection == null || selection.trim().isEmpty()) return true;
        String[] parts = selection.split("(?i)\\s+AND\\s+");
        int argIdx = 0;
        for (String part : parts) {
            String p = part.trim().replaceAll("^\\(|\\)$", "").trim();
            java.util.regex.Matcher m = java.util.regex.Pattern.compile(
                    "^(?:[\\w]+\\.)?([\\w]+)\\s*(=|!=|<>|LIKE|IN|IS NOT NULL|IS NULL|>|<|>=|<=)\\s*(.*)$",
                    java.util.regex.Pattern.CASE_INSENSITIVE).matcher(p);
            if (!m.matches()) continue; // unknown clause: do not filter out
            String col = m.group(1);
            String op = m.group(2).toUpperCase();
            String rhs = m.group(3).trim();
            Object val = r.get(col);
            if (op.equals("IS NULL")) {
                if (val != null) return false;
                continue;
            }
            if (op.equals("IS NOT NULL")) {
                if (val == null) return false;
                continue;
            }
            List<String> wanted = new ArrayList<>();
            if (op.equals("IN")) {
                String inner = rhs.replaceAll("^\\(|\\)$", "");
                for (String tok : inner.split(",")) {
                    tok = tok.trim();
                    if (tok.equals("?")) {
                        if (args != null && argIdx < args.length) {
                            wanted.add(args[argIdx++]);
                        }
                    } else {
                        wanted.add(tok.replaceAll("^'|'$", ""));
                    }
                }
            } else if (rhs.equals("?")) {
                if (args != null && argIdx < args.length) {
                    wanted.add(args[argIdx++]);
                }
            } else {
                wanted.add(rhs.replaceAll("^'|'$", ""));
            }
            String have = val == null ? null : val.toString();
            boolean ok = false;
            for (String w : wanted) {
                if (have == null) continue;
                if (op.equals("LIKE")) {
                    String pat = w.replace("%", ".*").replace("_", ".");
                    if (have.matches("(?is)" + pat)) ok = true;
                } else if (op.equals("!=") || op.equals("<>")) {
                    if (!have.equals(w)) ok = true;
                } else if (op.equals(">") || op.equals("<")
                        || op.equals(">=") || op.equals("<=")) {
                    try {
                        double a = Double.parseDouble(have);
                        double b = Double.parseDouble(w);
                        ok = op.equals(">") ? a > b : op.equals("<") ? a < b
                                : op.equals(">=") ? a >= b : a <= b;
                    } catch (NumberFormatException e) {
                        ok = true;
                    }
                } else if (have.equals(w)) {
                    ok = true;
                }
            }
            if (!ok) return false;
        }
        return true;
    }

    private static String[] defaultColumns(String table) {
        switch (table) {
        case "data":
            return new String[]{"_id", "raw_contact_id", "contact_id",
                    "mimetype", "data1", "data2", "data3", "data4",
                    "display_name"};
        case "groups":
            return new String[]{"_id", "title"};
        case "raw_contacts":
            return new String[]{"_id", "contact_id", "display_name",
                    "account_name", "account_type"};
        default:
            return new String[]{"_id", "lookup", "display_name",
                    "has_phone_number", "photo_uri", "photo_thumb_uri",
                    "starred", "in_visible_group"};
        }
    }

    private static Cursor cursor(List<Map<String, Object>> rows,
                                 String[] projection, String table,
                                 String selection, String[] args,
                                 String sortOrder) {
        List<Map<String, Object>> filtered = new ArrayList<>();
        for (Map<String, Object> r : rows) {
            if (matches(r, selection, args)) filtered.add(r);
        }
        if (sortOrder != null && !sortOrder.trim().isEmpty()) {
            String[] bits = sortOrder.trim().split("\\s+");
            String col = bits[0].replaceAll(".*\\.", "");
            boolean desc = bits.length > 1
                    && bits[1].equalsIgnoreCase("DESC");
            Collections.sort(filtered, new Comparator<Map<String, Object>>() {
                public int compare(Map<String, Object> a,
                                   Map<String, Object> b) {
                    Object va = a.get(col), vb = b.get(col);
                    String sa = va == null ? "" : va.toString();
                    String sb = vb == null ? "" : vb.toString();
                    int c = sa.compareToIgnoreCase(sb);
                    return desc ? -c : c;
                }
            });
        }
        String[] cols = projection != null && projection.length > 0
                ? projection : defaultColumns(table);
        String[] names = new String[cols.length];
        String[] keys = new String[cols.length];
        for (int i = 0; i < cols.length; i++) {
            String c = cols[i].trim();
            String alias = null;
            java.util.regex.Matcher m = java.util.regex.Pattern.compile(
                    "(?i)\\s+AS\\s+(\\w+)$").matcher(c);
            if (m.find()) {
                alias = m.group(1);
                c = c.substring(0, m.start()).trim();
            }
            keys[i] = c.replaceAll(".*\\.", "");
            names[i] = alias != null ? alias : keys[i];
        }
        MatrixCursor cur = new MatrixCursor(names);
        for (Map<String, Object> r : filtered) {
            Object[] vals = new Object[keys.length];
            for (int i = 0; i < keys.length; i++) vals[i] = r.get(keys[i]);
            cur.addRow(vals);
        }
        sRows += filtered.size();
        return cur;
    }

    // MARK: query

    public static Cursor query(Uri uri, String[] projection,
                               String selection, String[] args,
                               String sortOrder) {
        sQueries++;
        List<String> seg = uri.getPathSegments();
        String table = seg.isEmpty() ? "" : seg.get(0);
        if (!gate("android.permission.READ_CONTACTS")) {
            proof("query blocked table=" + table);
            return cursor(new ArrayList<>(), projection, table,
                    null, null, null);
        }
        JSONArray all = load();
        List<Map<String, Object>> rows;
        String sel = selection;
        String[] selArgs = args;
        switch (table) {
        case "contacts": {
            if (seg.size() >= 2 && seg.get(1).equals("filter")) {
                String q = seg.size() >= 3 ? seg.get(2) : "";
                rows = new ArrayList<>();
                for (Map<String, Object> r : contactRows(all)) {
                    String name = String.valueOf(r.get("display_name"));
                    if (name.toLowerCase().contains(q.toLowerCase())) {
                        rows.add(r);
                    }
                }
            } else if (seg.size() >= 3 && seg.get(1).equals("lookup")) {
                String key = seg.get(2);
                rows = new ArrayList<>();
                for (Map<String, Object> r : contactRows(all)) {
                    if (key.equals(r.get("lookup"))
                            || (seg.size() >= 4
                                && seg.get(3).equals(
                                    String.valueOf(r.get("_id"))))) {
                        rows.add(r);
                    }
                }
            } else if (seg.size() >= 3 && seg.get(2).equals("data")) {
                rows = new ArrayList<>();
                for (Map<String, Object> r : dataRows(all, null)) {
                    if (seg.get(1).equals(
                            String.valueOf(r.get("contact_id")))) {
                        rows.add(r);
                    }
                }
                table = "data";
            } else if (seg.size() >= 2) {
                rows = new ArrayList<>();
                for (Map<String, Object> r : contactRows(all)) {
                    if (seg.get(1).equals(String.valueOf(r.get("_id")))) {
                        rows.add(r);
                    }
                }
            } else {
                rows = contactRows(all);
            }
            break;
        }
        case "data": {
            String kind = null;
            if (seg.size() >= 2) {
                if (seg.get(1).equals("phones")) kind = "phone";
                else if (seg.get(1).equals("emails")) kind = "email";
                else if (seg.get(1).equals("postals")) kind = "postal";
                else if (seg.get(1).equals("callables")) kind = "callable";
            }
            rows = dataRows(all, kind);
            if (seg.size() >= 2 && kind == null) {
                String id = seg.get(1);
                List<Map<String, Object>> one = new ArrayList<>();
                for (Map<String, Object> r : rows) {
                    if (id.equals(String.valueOf(r.get("_id")))) one.add(r);
                }
                rows = one;
            }
            break;
        }
        case "raw_contacts": {
            rows = rawRows(all);
            if (seg.size() >= 2) {
                List<Map<String, Object>> one = new ArrayList<>();
                for (Map<String, Object> r : rows) {
                    if (seg.get(1).equals(String.valueOf(r.get("_id")))) {
                        one.add(r);
                    }
                }
                rows = one;
            }
            break;
        }
        case "groups":
            rows = groupRows();
            break;
        case "phone_lookup": {
            String number = seg.size() >= 2 ? seg.get(1) : "";
            String digits = number.replaceAll("[^0-9]", "");
            rows = new ArrayList<>();
            for (int i = 0; i < all.length(); i++) {
                JSONObject c = all.optJSONObject(i);
                if (c == null) continue;
                JSONArray phones = c.optJSONArray("phones");
                boolean hit = false;
                if (phones != null) {
                    for (int k = 0; k < phones.length(); k++) {
                        String num = str(phones.optJSONObject(k), "v")
                                .replaceAll("[^0-9]", "");
                        if (!digits.isEmpty()
                                && (num.endsWith(digits)
                                    || digits.endsWith(num))) {
                            hit = true;
                        }
                    }
                }
                if (hit) {
                    int id = c.optInt("id");
                    rows.add(row(
                            "_id", id, "lookup", str(c, "lookup"),
                            "display_name", str(c, "name"),
                            "number", number,
                            "type", 2, "label", "",
                            "normalized_number", number,
                            "has_phone_number", 1, "starred", 0,
                            "in_visible_group", 1,
                            "photo_id", null, "photo_uri", null,
                            "photo_thumb_uri", null,
                            "times_contacted", 0,
                            "last_time_contacted", null,
                            "custom_ringtone", null,
                            "send_to_voicemail", 0));
                }
            }
            break;
        }
        default:
            android.util.Log.w("Husk", "contacts-guest: 未接表 " + table
                    + " uri=" + uri + " src=overlay-0a894934");
            rows = new ArrayList<>();
            break;
        }
        Cursor cur = cursor(rows, projection, table, sel, selArgs, sortOrder);
        proof("query table=" + table + " count=" + cur.getCount());
        return cur;
    }

    public static String getType(Uri uri) {
        List<String> seg = uri.getPathSegments();
        if (!seg.isEmpty() && seg.get(0).equals("contacts")) {
            return seg.size() >= 2
                    ? "vnd.android.cursor.item/contact"
                    : "vnd.android.cursor.dir/contact";
        }
        if (!seg.isEmpty() && seg.get(0).equals("data")) {
            return "vnd.android.cursor.dir/data";
        }
        return "vnd.android.cursor.dir/contact";
    }

    // MARK: write

    private static JSONObject pendingSave(int id, ContentValues values,
                                          JSONObject base) throws Exception {
        JSONObject obj = base != null ? base : new JSONObject();
        if (id > 0) obj.put("id", id);
        String name = values.getAsString("display_name");
        if (name == null) name = values.getAsString("data1");
        String mimetype = values.getAsString("mimetype");
        if (mimetype == null) {
            if (name != null) obj.put("name", name);
        } else if (mimetype.endsWith("/name")) {
            if (values.getAsString("data1") != null) {
                obj.put("name", values.getAsString("data1"));
            }
            if (values.getAsString("data2") != null) {
                obj.put("given", values.getAsString("data2"));
            }
            if (values.getAsString("data3") != null) {
                obj.put("family", values.getAsString("data3"));
            }
        } else if (mimetype.endsWith("/phone_v2")) {
            JSONArray phones = obj.optJSONArray("phones");
            if (phones == null) phones = new JSONArray();
            String num = values.getAsString("data1");
            if (num == null) num = values.getAsString("number");
            if (num != null) phones.put(num);
            obj.put("phones", phones);
        } else if (mimetype.endsWith("/email_v2")) {
            JSONArray emails = obj.optJSONArray("emails");
            if (emails == null) emails = new JSONArray();
            String addr = values.getAsString("data1");
            if (addr == null) addr = values.getAsString("address");
            if (addr != null) emails.put(addr);
            obj.put("emails", emails);
        } else if (mimetype.endsWith("/organization")) {
            if (values.getAsString("data1") != null) {
                obj.put("org", values.getAsString("data1"));
            }
            if (values.getAsString("data4") != null) {
                obj.put("title", values.getAsString("data4"));
            }
        }
        // Direct columns on contacts/raw_contacts inserts.
        if (values.getAsString("number") != null && mimetype == null) {
            JSONArray phones = new JSONArray();
            phones.put(values.getAsString("number"));
            obj.put("phones", phones);
        }
        return obj;
    }

    public static Uri insert(Uri uri, ContentValues values) {
        if (!gate("android.permission.WRITE_CONTACTS")) return null;
        List<String> seg = uri.getPathSegments();
        String table = seg.isEmpty() ? "" : seg.get(0);
        try {
            if (table.equals("data")) {
                Integer rawId = values.getAsInteger("raw_contact_id");
                if (rawId == null) rawId = values.getAsInteger("contact_id");
                if (rawId == null) return null;
                JSONObject obj = pendingSave(rawId, values, null);
                // Merge with existing contact fields on update-style
                // data insert: save() replaces phones/emails only
                // when present in JSON.
                int id = save(obj.toString());
                if (id < 0) return null;
                sWrites++;
                invalidate();
                proof("insert data id=" + id);
                return Uri.parse("content://com.android.contacts/data/"
                        + (id * 1000));
            }
            JSONObject obj = pendingSave(0, values, null);
            int id = save(obj.toString());
            if (id < 0) return null;
            sWrites++;
            invalidate();
            proof("insert table=" + table + " id=" + id);
            return Uri.parse("content://com.android.contacts/"
                    + (table.isEmpty() ? "contacts" : table) + "/" + id);
        } catch (Throwable t) {
            android.util.Log.w("Husk", "contacts-guest: insert " + t);
            return null;
        }
    }

    public static int update(Uri uri, ContentValues values,
                             String selection, String[] args) {
        if (!gate("android.permission.WRITE_CONTACTS")) return 0;
        List<String> seg = uri.getPathSegments();
        int id = -1;
        if (seg.size() >= 2) {
            try { id = Integer.parseInt(seg.get(seg.size() - 1)); }
            catch (NumberFormatException ignored) {}
        }
        if (id < 0 && selection != null && args != null
                && args.length > 0) {
            try { id = Integer.parseInt(args[0]); }
            catch (NumberFormatException ignored) {}
        }
        Integer rawId = values.getAsInteger("raw_contact_id");
        if (rawId != null) id = rawId;
        if (id < 0) return 0;
        try {
            JSONObject obj = pendingSave(id, values, null);
            int saved = save(obj.toString());
            if (saved < 0) return 0;
            sWrites++;
            invalidate();
            proof("update id=" + id);
            return 1;
        } catch (Throwable t) {
            return 0;
        }
    }

    public static int delete(Uri uri, String selection, String[] args) {
        if (!gate("android.permission.WRITE_CONTACTS")) return 0;
        List<String> seg = uri.getPathSegments();
        int id = -1;
        if (seg.size() >= 2) {
            try { id = Integer.parseInt(seg.get(seg.size() - 1)); }
            catch (NumberFormatException ignored) {}
        }
        if (id < 0 && args != null && args.length > 0) {
            try { id = Integer.parseInt(args[0]); }
            catch (NumberFormatException ignored) {}
        }
        if (id < 0) return 0;
        int ok = 0;
        try { ok = delete(id); } catch (Throwable ignored) {}
        if (ok != 0) {
            sWrites++;
            invalidate();
            proof("delete id=" + id);
        }
        return ok;
    }

    /** applyBatch: raw_contacts insert first, then data rows with
     *  back-reference to it — accumulate into one save. */
    public static ContentProviderResult[] applyBatch(
            ArrayList<ContentProviderOperation> ops) {
        ContentProviderResult[] results =
                new ContentProviderResult[ops.size()];
        JSONObject pending = null;
        int pendingId = -1;
        for (int i = 0; i < ops.size(); i++) {
            ContentProviderOperation op = ops.get(i);
            Uri uri = op.getUri();
            ContentValues values = op.huskValues(results);
            List<String> seg = uri != null
                    ? uri.getPathSegments() : new ArrayList<>();
            String table = seg.isEmpty() ? "" : seg.get(0);
            try {
                if (op.isInsert() && table.equals("raw_contacts")) {
                    pending = pendingSave(0, values, null);
                    // Save now to get a real id for back-references;
                    // later data rows update the same contact.
                    pendingId = gate("android.permission.WRITE_CONTACTS")
                            ? save(pending.toString()) : -1;
                    if (pendingId > 0) {
                        sWrites++;
                        pending.put("id", pendingId);
                    }
                    results[i] = new ContentProviderResult(Uri.parse(
                            "content://com.android.contacts/raw_contacts/"
                                    + pendingId));
                } else if (op.isInsert() && table.equals("data")) {
                    Integer rawId = values.getAsInteger("raw_contact_id");
                    int target = rawId != null ? rawId : pendingId;
                    JSONObject obj = pendingSave(target, values, null);
                    int id = gate("android.permission.WRITE_CONTACTS")
                            ? save(obj.toString()) : -1;
                    if (id > 0) sWrites++;
                    results[i] = new ContentProviderResult(Uri.parse(
                            "content://com.android.contacts/data/"
                                    + (Math.max(id, 0) * 1000)));
                } else if (op.isInsert()) {
                    Uri u = insert(uri, values);
                    results[i] = new ContentProviderResult(u);
                } else if (op.isUpdate()) {
                    int n = update(uri, values,
                            op.huskSelection(results),
                            op.huskSelectionArgs(results));
                    results[i] = new ContentProviderResult(n);
                } else if (op.isDelete()) {
                    int n = delete(uri,
                            op.huskSelection(results),
                            op.huskSelectionArgs(results));
                    results[i] = new ContentProviderResult(n);
                } else {
                    results[i] = new ContentProviderResult(0);
                }
            } catch (Throwable t) {
                results[i] = new ContentProviderResult(t);
            }
        }
        invalidate();
        proof("applyBatch ops=" + ops.size());
        return results;
    }
}
