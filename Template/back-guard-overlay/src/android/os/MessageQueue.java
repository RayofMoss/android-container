/* W43 overlay copy of Husk's MessageQueue (core dex class
 * shadowed by back-guard-overlay.dex).
 * W41: main-looper wait cap 8->4ms (input only polled in next()).
 * W42 device (120 on): typical avgInterval 9.6-9.8ms,
 * lateMsAvg 2.1-2.7ms with anim+trav only ~3.7-4.6ms, so
 * wake/input batching latency is on the frame path.
 * W43 (kept in W44 except the wait cap):
 *  - main wait cap 4->2ms was reverted in W44: W43 device
 *    poll rate rose ~36% (562/s vs 413/s) while scroll
 *    interval/late worsened, so the cap is back to the
 *    W42-proven 4ms; barrier-blocked waits also use the cap
 *    instead of spinning at 1ms;
 *  - real sync barriers (postSyncBarrier/removeSyncBarrier):
 *    ViewRoot posts a barrier so traversal (async) jumps ahead
 *    of queued sync work; the stub returned token 0 and never
 *    blocked anything, so sync messages could delay frames;
 *  - real IdleHandlers (were dropped): run once per idle
 *    period when no message is due, as on Android;
 *  - isIdle/isPolling/peekLastMessageForTest/resetForTest and
 *    fd-event listener registration are real/no-crash.
 * W45: enqueue/postSyncBarrier only notifyAll when the new
 * message becomes the head (earlier than everything queued).
 * Every enqueue used to wake the main thread, which then
 * re-ran deliverInput + nativeLooperPoll + sessionEnded and
 * re-waited -- W42 poll rate was 413/s against ~120 frames/s.
 * A later-due message cannot change what next() would pick
 * or when it wakes (wait is already capped at 4ms on main),
 * so skipping its notify cannot delay anything -- except an
 * async message behind a head sync barrier, which CAN be
 * the next runnable thing while the waiter computed its
 * timeout from the barrier alone; that case still notifies
 * (Android's needWake rule). The 4ms cap is the safety net.
 * removeSyncBarrier notifies only when the
 * barrier was the head (only then can blocked sync work
 * become runnable sooner).
 * W46 (stable 120; W45 last session lateMsAvg 1.11-4.96ms
 * with anim+trav only 2.92-6.23ms, so queued main-thread
 * work and idle work are on the frame start path):
 *  - a due asynchronous message (frame/traversal) jumps a
 *    due synchronous head, as vsync delivery does on
 *    Android where the frame is not queued behind sync
 *    work at all; aging bounds starvation: a sync head
 *    already waiting 17ms (two 120Hz slots) runs first.
 *    Barrier semantics are unchanged (async behind a head
 *    barrier already jumped). Jumped/idle-deferred counts
 *    are exposed for the choreo-w47 proof line.
 *  - IdleHandlers no longer run when the next message is
 *    due within 9ms on the main looper: idle work starting
 *    1ms before a frame target overruns it and the slip
 *    cascades. They run at the first longer gap (scroll
 *    stop / 60Hz half-slot), once per idle period as
 *    before.
 *  - next() skips the sessionEnded + nativeLooperPoll JNI
 *    pair when a runnable message is already due (input
 *    delivery still runs first, so touches join the
 *    frame); the pair still runs on every idle wait and
 *    every 32nd call, so session end and ALooper
 *    callbacks are never starved. */
package android.os;

/** Messages by time; next() waits for the first that is due. Also polls Husk's input queue, so touches reach the UI thread. */
public final class MessageQueue {
    private Message head;
    private boolean quitting;
    private int mNextBarrierToken = 1;
    private final java.util.ArrayList<IdleHandler> mIdleHandlers =
            new java.util.ArrayList<>();
    private boolean mIdleHandlersRun;
    private volatile boolean mPolling;
    /* W46 proof counters (choreo-w47 jumped=/idleDef=). */
    private long mJumped, mIdleDeferred, mSyncWaitMaxMs;
    private boolean mIdleDefCounted;
    private int mNextCalls;
    /* w71: main-looper heartbeat for the freeze watchdog. */
    private static volatile long sHeartbeat;
    public static long huskHeartbeat() { return sHeartbeat; }
    public synchronized long huskJumpedCount() { return mJumped; }
    public synchronized long huskIdleDeferredCount() { return mIdleDeferred; }
    public synchronized long huskSyncWaitMaxMs() { return mSyncWaitMaxMs; }
    public interface IdleHandler { boolean queueIdle(); }
    public void addIdleHandler(IdleHandler h) {
        if (h == null) throw new NullPointerException("Can't add a null IdleHandler");
        synchronized (this) { mIdleHandlers.add(h); }
    }
    public void removeIdleHandler(IdleHandler h) {
        synchronized (this) { mIdleHandlers.remove(h); }
    }

    synchronized boolean enqueue(Message m, long when) {
        if (quitting) return false;
        m.when = when;
        if (head == null || when < head.when) {
            m.next = head; head = m;
            notifyAll(); /* W45: only a new head can wake sooner */
        } else {
            Message p = head; while (p.next != null && p.next.when <= when) p = p.next; m.next = p.next; p.next = m;
            /* W45: async behind a head barrier can run next */
            if (head.target == null && m.isAsynchronous())
                notifyAll();
        }
        return true;
    }
    /* W43 sync barrier: a target-less message; while it heads
     * the queue only asynchronous messages behind it may run. */
    public int postSyncBarrier() { return postSyncBarrier(SystemClock.uptimeMillis()); }
    private int postSyncBarrier(long when) {
        synchronized (this) {
            int token = mNextBarrierToken++;
            Message m = Message.obtain();
            m.when = when;
            m.arg1 = token;
            if (head == null || when < head.when) {
                m.next = head; head = m;
                notifyAll(); /* W45: new head only */
            } else { Message p = head; while (p.next != null && p.next.when <= when) p = p.next; m.next = p.next; p.next = m; }
            return token;
        }
    }
    public void removeSyncBarrier(int token) {
        synchronized (this) {
            Message prev = null, p = head;
            while (p != null) {
                if (p.target == null && p.arg1 == token) {
                    if (prev == null) head = p.next; else prev.next = p.next;
                    p.next = null;
                    p.recycle();
                    /* W45: only a head barrier blocks runnable work */
                    if (prev == null) notifyAll();
                    return;
                }
                prev = p; p = p.next;
            }
        }
    }
    synchronized void remove(Handler h, Runnable r, int what, boolean byWhat, Object token) {
        Message prev = null, p = head;
        while (p != null) {
            boolean hit = p.target != null && p.target == h && (byWhat ? p.what == what && (token == null || p.obj == token) : (r == null || p.callback == r) && (token == null || p.obj == token));
            if (byWhat == false && r == null && token == null) hit = p.target == h;
            if (hit) { if (prev == null) head = p.next; else prev.next = p.next; p = p.next; }
            else { prev = p; p = p.next; }
        }
    }
    synchronized boolean has(Handler h, int what) { for (Message p = head; p != null; p = p.next) if (p.target == h && p.what == what) return true; return false; }
    synchronized boolean has(Handler h, int what, Object obj, boolean equal) {
        for (Message p = head; p != null; p = p.next)
            if (p.target == h && p.what == what && (obj == null || (equal ? obj.equals(p.obj) : p.obj == obj))) return true;
        return false;
    }
    synchronized boolean hasCallback(Handler h, Runnable r) { for (Message p = head; p != null; p = p.next) if (p.target == h && p.callback == r && r != null) return true; return false; }
    synchronized boolean hasAny(Handler h) { for (Message p = head; p != null; p = p.next) if (p.target == h) return true; return false; }
    synchronized void quit() { quitting = true; notifyAll(); }
    public boolean isIdle() {
        synchronized (this) {
            return head == null || head.when > SystemClock.uptimeMillis();
        }
    }
    public boolean isPolling() { return mPolling; }
    public android.os.Message peekLastMessageForTest() {
        synchronized (this) {
            Message p = head;
            if (p == null) return null;
            while (p.next != null) p = p.next;
            return p;
        }
    }
    public void resetForTest() {
        synchronized (this) { head = null; quitting = false; notifyAll(); }
    }
    /* Fd events have no native poller here; registration is
     * accepted (never fires) instead of crashing callers. */
    public void addOnFileDescriptorEventListener(java.io.FileDescriptor fd, int events,
            OnFileDescriptorEventListener listener) {}
    public void removeOnFileDescriptorEventListener(java.io.FileDescriptor fd) {}

    private boolean mNativeLooper;
    /* W46: is a runnable message already due? (barrier head
     * counts only when an async message behind it is due) */
    private synchronized boolean huskDueExists() {
        long now = SystemClock.uptimeMillis();
        Message msg = head;
        if (msg != null && msg.target == null) {
            do { msg = msg.next; }
            while (msg != null && !msg.isAsynchronous());
        }
        return msg != null && msg.when <= now;
    }
    private long mLastDiagMs;
    /* w71: periodic queue-state proof line (the freeze log had
     * no queue state at all; poll rate had to be reverse-read). */
    private void maybeDiag() {
        long now = SystemClock.uptimeMillis();
        if (now - mLastDiagMs < 10000) return;
        mLastDiagMs = now;
        int depth = 0, asyncDue = 0, syncDue = 0;
        boolean barrierHead = false;
        synchronized (this) {
            barrierHead = head != null && head.target == null;
            for (Message m = head; m != null; m = m.next) {
                depth++;
                if (m.when <= now) {
                    if (m.isAsynchronous()) asyncDue++; else syncDue++;
                }
            }
        }
        android.util.Log.i("Husk", "mq-diag: polls=" + sHeartbeat
            + " depth=" + depth + " barrierHead=" + (barrierHead ? 1 : 0)
            + " asyncDue=" + asyncDue + " syncDue=" + syncDue
            + " jumped=" + mJumped + " src=overlay-0a894934");
    }
    Message next(boolean main) {
        for (;;) {
            if (main) { sHeartbeat++; maybeDiag(); }
            /* W46 fast path: due work waiting -> deliver input
             * and dispatch, skip the ended/poll JNI pair except
             * every 32nd call (never starved, see header). */
            if (!huskDueExists() || (++mNextCalls & 31) == 0) {
                if (husk.Native.sessionEnded()) { synchronized (this) { quitting = true; } return null; }
                mNativeLooper = husk.Native.nativeLooperPoll();
            }
            if (main) Looper.deliverInput();
            IdleHandler[] idleToRun = null;
            synchronized (this) {
                if (quitting) return null;
                long now = SystemClock.uptimeMillis();
                /* Pick the first due runnable message: a sync
                 * barrier at the head lets only async messages
                 * behind it through (Android semantics). */
                Message prev = null, msg = head;
                if (msg != null && msg.target == null) {
                    do {
                        prev = msg;
                        msg = msg.next;
                    } while (msg != null && !msg.isAsynchronous());
                } else if (main && msg != null && !msg.isAsynchronous()
                        && msg.when <= now && now - msg.when < 17) {
                    /* W46: due async (frame/traversal) jumps a
                     * due sync head; a sync head waiting 17ms+
                     * runs first (aging, no starvation). */
                    Message p = msg, a = msg.next;
                    while (a != null && !(a.isAsynchronous()
                            && a.when <= now)) { p = a; a = a.next; }
                    if (a != null) {
                        prev = p; msg = a; mJumped++;
                        long waitMs = now - head.when;
                        if (waitMs > mSyncWaitMaxMs)
                            mSyncWaitMaxMs = waitMs;
                    }
                }
                if (msg != null && msg.when <= now) {
                    if (prev == null) head = msg.next; else prev.next = msg.next;
                    msg.next = null;
                    mIdleHandlersRun = false;
                    mIdleDefCounted = false; /* W46 */
                    mPolling = false;
                    return msg;
                }
                long nextWhen = msg != null ? msg.when
                        : (head != null ? head.when : Long.MAX_VALUE);
                if (!mIdleHandlersRun && !mIdleHandlers.isEmpty()
                        && nextWhen > now
                        && !(main && nextWhen - now <= 9)) {
                    /* W46: main-looper idle work waits for a
                     * gap over 9ms so it cannot overrun a
                     * frame target 1-9ms away. */
                    idleToRun = mIdleHandlers.toArray(
                            new IdleHandler[mIdleHandlers.size()]);
                    mIdleHandlersRun = true;
                    mIdleDefCounted = false;
                } else {
                    if (main && !mIdleHandlersRun
                            && !mIdleHandlers.isEmpty()
                            && nextWhen > now && nextWhen - now <= 9
                            && !mIdleDefCounted) {
                        mIdleDeferred++;
                        mIdleDefCounted = true;
                    }
                    /* Blocked-by-barrier (nextWhen<=now, nothing
                     * runnable) still wakes every 4ms to poll
                     * input; never wait() unbounded on main. */
                    long wait = nextWhen == Long.MAX_VALUE ? 4
                            : nextWhen <= now ? 4
                            : Math.min(4, Math.max(1, nextWhen - now));
                    if (!main) wait = nextWhen == Long.MAX_VALUE
                            ? (mNativeLooper ? 8 : 0)
                            : Math.max(1, mNativeLooper
                                    ? Math.min(8, nextWhen - now)
                                    : nextWhen - now);
                    mPolling = true;
                    try { if (wait <= 0) wait(); else wait(wait); }
                    catch (InterruptedException e) { mPolling = false; return null; }
                    mPolling = false;
                }
            }
            if (idleToRun != null) {
                for (IdleHandler h : idleToRun) {
                    boolean keep;
                    try { keep = h.queueIdle(); }
                    catch (Throwable t) { keep = false; }
                    if (!keep) removeIdleHandler(h);
                }
            }
        }
    }
    // ---- generated by tools/compat/fillmembers.py: the platform's members this class does not write (signatures only)
    // ---- end of generated members
    // ---- generated by tools/compat/genstubs.py: the platform's nested classes this class does not write
    public interface OnFileDescriptorEventListener {
        int EVENT_ERROR = 4;
        int EVENT_INPUT = 1;
        int EVENT_OUTPUT = 2;
        int onFileDescriptorEvents(java.io.FileDescriptor p0, int p1);
    }
    // ---- end of generated nested classes
}
