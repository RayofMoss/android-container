/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * W49 overlay copy (W48 fresh-connection fix kept) of Husk's husk.InputMethods (core dex class
 * shadowed by back-guard-overlay.dex, always loaded).
 *
 * W47 device result: iOS keyboard showed, typing did nothing.
 * Root cause shape: focusChanged() can start() the connection
 * before the app's text session exists (Compose creates its
 * InputConnection only once its text field session starts;
 * an early onCreateInputConnection yields a dead/null-session
 * connection), and show() then reused that stale sConn
 * because v == sFocused, so commitText went into a dead
 * connection while the keyboard looked fine. restart() also
 * no-oped when v != sFocused, which is exactly the order
 * Compose calls restartInput in.
 *
 * Fixes, behaviour otherwise unchanged from upstream:
 *  - show(v) always recreates the InputConnection first.
 *  - restart(v) starts v even when it is not sFocused yet.
 *  - deliverPending retries start(sFocused) once when sConn
 *    is null, and falls back to key events when commitText
 *    returns false, so typed text is never silently dropped.
 *  - ime-guest proof counters (commit/delete/action actually
 *    delivered to the guest field, cumulative) in the log.
 * W49: 'c' items carry iOS marked (pinyin composing) text
 * into setComposingText; empty 'c' clears the region
 * (setComposingText("",1) + finish, never finish alone,
 * which would keep the pinyin). Commits replace the
 * composing region per Android semantics. src=overlay-0a894934
 * in the log proves this shadow class is the loaded one
 * (the string exists only in the overlay dex).
 * W49 re-cut (independent BLOCK B1): show()/restart()
 * mid-composition must clear the composing region BEFORE
 * recreate()'s finishComposingText, else finish keeps the
 * pinyin as body text and the iOS proxy reset (which sends
 * no c"") leaves guest/proxy desynced. focusChanged field
 * switches keep finish semantics (pinyin landing in the
 * old field is normal IME behaviour).
 */
package husk;

import android.view.KeyEvent;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;

public final class InputMethods {
    private static View sFocused;
    private static InputConnection sConn;
    private static EditorInfo sInfo;
    private static boolean sShown;
    /* W49 proof: user-visible delivery into the guest field. */
    private static long sCommit, sDelete, sAction, sTypeKeys,
            sConnNull, sCommitFail, sRecreated;
    private static long sComposing, sCommitChars, sWake;
    private InputMethods() {}
    public static View focused() { return sFocused; }
    public static boolean shown() { return sShown; }
    public static void focusChanged(View old, View now) {
        if (now != null && now.onCheckIsTextEditor()) { start(now); }
        else if (old != null && old == sFocused) { finish(); hide(); }
    }
    private static void start(View v) {
        if (sFocused == v && sConn != null) return;
        recreate(v);
    }
    /* W49: unconditional fresh connection for v. */
    private static void recreate(View v) { recreate(v, false); }
    private static void recreate(View v, boolean clearComposing) {
        if (sConn != null) {
            /* B1: clear BEFORE finish; finish alone keeps the
             * composing pinyin as body text, and a later c""
             * is a no-op once the region is closed. Separate
             * try blocks so a throwing clear still finishes. */
            if (clearComposing) {
                try { sConn.setComposingText("", 1); } catch (Throwable ignored) {}
            }
            try { sConn.finishComposingText(); } catch (Throwable ignored) {}
        }
        sFocused = v;
        sInfo = new EditorInfo();
        sConn = v.onCreateInputConnection(sInfo);
        sRecreated++;
    }
    private static void finish() { if (sConn != null) sConn.finishComposingText(); sConn = null; sFocused = null; }
    public static void restart(View v) {
        if (v == null) return;
        /* W49: Compose restartInput can arrive before
         * focusChanged made v the focused view. B1: clear
         * any composing region first (iOS resets its proxy
         * without sending c""). */
        recreate(v, true);
        if (sShown) Native.showKeyboard(true, sInfo.inputType, sInfo.imeOptions);
    }
    public static boolean show(View v) {
        if (v == null) return false;
        /* W49: never reuse a connection created at focus time;
         * it may predate the app's text session (dead).
         * B1: clear composing first, same as restart(). */
        recreate(v, true);
        if (sConn == null) {
            android.util.Log.i("Husk", "ime-guest: show conn=0 src=overlay-0a894934 focused="
                    + v.getClass().getName() + " recreated=" + sRecreated);
            return false;
        }
        sShown = true;
        Native.showKeyboard(true, sInfo != null ? sInfo.inputType : 1, sInfo != null ? sInfo.imeOptions : 0);
        android.util.Log.i("Husk", "ime-guest: show conn=1 src=overlay-0a894934 focused="
                + v.getClass().getName()
                + " inputType=" + (sInfo != null ? sInfo.inputType : 1)
                + " imeOptions=" + (sInfo != null ? sInfo.imeOptions : 0)
                + " recreated=" + sRecreated);
        return true;
    }
    public static boolean hide() { boolean was = sShown; sShown = false; Native.showKeyboard(false, 0, 0); return was; }
    /** The host has text for us (an event in the input queue said so). */
    public static void deliverPending() {
        String[] items = Native.pollText();
        if (items == null) return;
        boolean any = false;
        for (String it : items) {
            if (it.isEmpty()) continue;
            char k = it.charAt(0);
            if (k == 'h') { sShown = false; continue; }
            if (k == 'f' || k == 'F') { Documents.deliver(it); continue; }
            any = true;
            if (sConn == null && sFocused != null) recreate(sFocused);
            if (k == 'c') {
                /* W49 composing: never typeKeys (that would
                 * commit raw pinyin); no connection = drop. */
                if (sConn == null) { sConnNull++; continue; }
                String comp = it.substring(1);
                try {
                    if (comp.isEmpty()) {
                        sConn.setComposingText("", 1);
                        sConn.finishComposingText();
                    } else sConn.setComposingText(comp, 1);
                    /* Count only delivered composing updates;
                     * a throwing connection must not inflate
                     * the proof counter. */
                    sComposing++;
                } catch (Throwable ignored) {}
                continue;
            }
            if (sConn == null) { sConnNull++; typeKeys(k, it); continue; }
            switch (k) {
            case 't': {
                boolean ok = sConn.commitText(it.substring(1), 1);
                if (ok) { sCommit++; sCommitChars += it.length() - 1; }
                else { sCommitFail++; typeKeys(k, it); }
                break;
            }
            case 'd': {
                sDelete++;
                CharSequence sel = sConn.getSelectedText(0);
                if (sel != null && sel.length() > 0) sConn.commitText("", 1);
                else {
                    /* iOS diff counts deletes in graphemes;
                     * deleteSurroundingText counts UTF-16
                     * units, so delete one whole grapheme
                     * cluster (combining marks / ZWJ emoji
                     * included), not one unit. */
                    CharSequence before = sConn.getTextBeforeCursor(64, 0);
                    if (before == null || before.length() == 0) { long t = android.os.SystemClock.uptimeMillis(); sConn.sendKeyEvent(new KeyEvent(t, t, KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_DEL, 0)); sConn.sendKeyEvent(new KeyEvent(t, t, KeyEvent.ACTION_UP, KeyEvent.KEYCODE_DEL, 0)); }
                    else sConn.deleteSurroundingText(graphemeUnits(before), 0);
                }
                break;
            }
            case 'e': {
                sAction++;
                int action = sInfo != null ? sInfo.imeOptions & EditorInfo.IME_MASK_ACTION : EditorInfo.IME_ACTION_DONE;
                boolean multi = sInfo != null && (sInfo.inputType & android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE) != 0 && (sInfo.imeOptions & EditorInfo.IME_FLAG_NO_ENTER_ACTION) == 0;
                if (multi) sConn.commitText("\n", 1);
                else sConn.performEditorAction(action == EditorInfo.IME_ACTION_UNSPECIFIED ? EditorInfo.IME_ACTION_DONE : action);
                break;
            }
            }
        }
        if (any) {
            /* W49: wake a frame now; idle 2 FPS must not
             * delay typed text becoming visible. */
            sWake++;
            try { if (sFocused != null) sFocused.invalidate(); }
            catch (Throwable ignored) {}
            try { Native.requestRender(); }
            catch (Throwable ignored) {}
            android.util.Log.i("Husk", "ime-guest: commit=" + sCommit
                + " delete=" + sDelete + " action=" + sAction
                + " typeKeys=" + sTypeKeys + " connNull=" + sConnNull
                + " commitFail=" + sCommitFail
                + " composing=" + sComposing
                + " commitChars=" + sCommitChars
                + " wake=" + sWake + " src=overlay-0a894934"
                + " conn=" + (sConn != null ? 1 : 0));
        }
    }
    /* UTF-16 units in the last grapheme cluster of s. */
    private static int graphemeUnits(CharSequence s) {
        int len = s.length();
        try {
            java.text.BreakIterator bi =
                    java.text.BreakIterator.getCharacterInstance();
            bi.setText(s.toString());
            int end = bi.last();
            int prev = bi.previous();
            if (prev >= 0 && prev < end) return end - prev;
        } catch (Throwable ignored) {}
        return len >= 2 && Character.isSurrogatePair(
                s.charAt(len - 2), s.charAt(len - 1)) ? 2 : 1;
    }
    private static void typeKeys(char k, String it) {
        sTypeKeys++;
        long t = android.os.SystemClock.uptimeMillis();
        if (k == 'd' || k == 'e') {
            int code = k == 'd' ? KeyEvent.KEYCODE_DEL : KeyEvent.KEYCODE_ENTER;
            dispatch(new KeyEvent(t, t, KeyEvent.ACTION_DOWN, code, 0));
            dispatch(new KeyEvent(t, t, KeyEvent.ACTION_UP, code, 0));
            return;
        }
        if (k != 't') return;
        android.view.KeyCharacterMap map = android.view.KeyCharacterMap.load(android.view.KeyCharacterMap.VIRTUAL_KEYBOARD);
        String text = it.substring(1);
        /* Count fallback-delivered chars too, so chars
         * parity vs iOS needs no typeKeys exemption. */
        sCommitChars += text.length();
        for (int i = 0; i < text.length(); ) {
            int cp = text.codePointAt(i);
            int n = Character.charCount(cp);
            KeyEvent[] evs = n == 1 ? map.getEvents(new char[] { text.charAt(i) }) : null;
            if (evs != null) for (KeyEvent e : evs) dispatch(e);
            else dispatch(new KeyEvent(t, text.substring(i, i + n), -1, 0));
            i += n;
        }
    }
    private static void dispatch(KeyEvent e) { AppRunner.ViewRootDispatch.key(e); }
    public static boolean key(KeyEvent e) { return false; }
}
