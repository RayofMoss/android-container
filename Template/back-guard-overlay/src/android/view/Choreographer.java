package android.view;

import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;

/* W42 overlay copy of Husk's Choreographer (core dex class shadowed
 * by back-guard-overlay.dex, always loaded). W41 wired the frame
 * interval to the 120 experiment (device: vsync120=1
 * frameNs=8333333, scroll peak 90, presentRate 65.4, directFrames
 * 1920/1920, hashChanges 125, no grey). Native render was ~1.3ms
 * of the ~15.3ms frame, so the remaining cost is Java frame
 * production; W42 cuts framework overhead inside it:
 *  - callback queues are parallel arrays (no Object[3] + Long
 *    boxing allocation per callback per frame, no ArrayList
 *    remove-shifting of boxed entries);
 *  - pacing anchors to a vsync grid (previous target + FRAME_NS)
 *    instead of the actual start, so Handler ms-rounding
 *    alternates 8/9ms averaging 8.33ms instead of a fixed 8ms
 *    period that over-produces into the latest-wins present
 *    queue (W41 drop=59); behind by a full frame the grid
 *    resets to now, never burst catch-up;
 *  - a zero-delay callback posted during doFrame for a later
 *    type (traversal posted by input/animation) is due at the
 *    frame start and runs in the same frame, as on Android;
 *    W41 stamped it after the frame start, so it always waited
 *    a whole extra frame;
 *  - frameTimeNanos is the grid target when doFrame starts
 *    within one interval of it (stable animation timestamps);
 * W43 added floor+parkNanos scheduling, async frame message
 * and real deadline values. W43 device regressed (peak 91 vs
 * W42 112; scroll avgInterval 12-15ms vs 9.6-9.8ms, late
 * 3.0-4.0ms vs 2.1-2.7ms, parkMs 0.22-0.37ms blocking the
 * main thread and delaying input while late did not fall).
 * W44 reverts scheduling to the W42-proven shape (round to
 * Handler ms, no park, grid target kept when less than one
 * frame behind so a slipped frame catches up to the grid
 * instead of re-anchoring it at frame end) and keeps the
 * W43 async frame message + real deadline values.
 * W45: the frame message is posted at the absolute uptime
 * floor(target ms) instead of a rounded relative delay, so
 * it is due 0-1ms BEFORE the grid target instead of up to
 * ~1ms after it (relative delay also double-quantizes:
 * floor(now ms) + round(delay ms)). W42 lateMsAvg was
 * 2.1-2.7ms against anim+trav of only 3.7-4.6ms; ms
 * rounding plus MessageQueue wait wake latency is the
 * controllable part of that late). No park/spin: W43 park
 * blocked the main thread and late rose. frameTime stays
 * the grid target when doFrame starts within one interval
 * on EITHER side of it, so an early start cannot pull the
 * grid phase earlier frame after frame (that would shrink
 * the period below FRAME_NS and over-produce into the
 * latest-wins present queue). Proof gains earlyMsAvg so
 * the device log shows the bias actually landed.
 *  - proof: choreo-w45 line every 240 frames with per-type
 *    callback counts and ms (input/animation/traversal/commit),
 *    so the next round judges Java frame cost by measurement.
 * W46 (stable 120, W45 device last session JIT+120: peaks
 * 115/111/101/96, scroll windows avgInterval 9.07-14.12ms,
 * lateMsAvg 1.11-4.96ms, earlyMsAvg only 0.04-0.11ms,
 * anim+trav 2.92-6.23ms): the frame starts late and the
 * slip cascades (late+work crosses the 8.33ms slot, the
 * next frame starts late again), so stability needs an
 * earlier start and jitter proof, not a higher peak:
 *  - with the 120 experiment on, the frame message is due
 *    floor(target ms)-1 (1-2ms before the grid target
 *    instead of 0-1ms), absorbing wait wake latency and
 *    breaking the late cascade; frameTime stays pinned to
 *    the grid, so animation phase and period do not shrink
 *    and nothing over-produces. 60Hz due is unchanged
 *    (non-JIT ~100fps at 120-on rides the same path and
 *    must not regress; 120-off behaviour is untouched).
 *  - proof gains lateMaxMs / miss (intervals over 1.5 slots)
 *    / workMaxMs (worst anim+trav+input+commit frame) /
 *    jumped+idleDef deltas from MessageQueue, so stability
 *    is judged by distribution, not averages alone.
 * Tag choreo-@.
 * Interval still follows the 120 toggle via huskVsync120()
 * (native missing/throwing falls back to 60Hz, never kills the
 * main thread); 120 remains an experiment, not a promise. */

/** Frames on the main looper: input is already in, then animations, then the window's traversal (ViewRoot). */
public final class Choreographer {
    public interface FrameCallback { void doFrame(long frameTimeNanos); }
    public static final int CALLBACK_INPUT = 0, CALLBACK_ANIMATION = 1, CALLBACK_INSETS_ANIMATION = 2, CALLBACK_TRAVERSAL = 3, CALLBACK_COMMIT = 4;
    /* W41: queried once, at class load (the toggle takes effect on
     * next launch, same as the native side). */
    private static native boolean huskVsync120();
    private static native int huskFrameCap();
    private static final boolean VSYNC120 = queryVsync120();
    private static final int FRAME_CAP = queryFrameCap();
    private static final long FRAME_NS = FRAME_CAP > 0 ? 1_000_000_000L / FRAME_CAP : (VSYNC120 ? 8_333_333L : 16_666_667L);
    private static int queryFrameCap() { try { int c = huskFrameCap(); android.util.Log.i("Husk", "choreo-0a894934: frameCap=" + c); return c; } catch (Throwable t) { return 0; } }
    public static int huskFrameCapValue() { return FRAME_CAP; }
    private static boolean queryVsync120() {
        boolean on = false;
        try { on = huskVsync120(); } catch (Throwable t) { on = false; }
        try {
            android.util.Log.i("Husk", "choreo-0a894934: vsync120=" + (on ? 1 : 0)
                    + " frameNs=" + (on ? 8_333_333L : 16_666_667L));
        } catch (Throwable ignored) {}
        return on;
    }
    /** W41: Display overlay reads the same toggle result. */
    public static boolean huskVsync120Enabled() { return VSYNC120; }
    private static final ThreadLocal<Choreographer> sThread = new ThreadLocal<>();
    private static Choreographer sMain;
    private final Handler mHandler;
    private final Looper mLooper;
    /* W42: per-type callback queue as parallel arrays; entries
     * [0,size) are live, growth doubles, removal shifts with
     * arraycopy. No allocation per add after warm-up. */
    private static final class Queue {
        Object[] cb = new Object[8];
        Object[] token = new Object[8];
        long[] due = new long[8];
        int size;
        void add(Object c, Object t, long d) {
            if (size == cb.length) {
                int n = cb.length * 2;
                Object[] nc = new Object[n]; System.arraycopy(cb, 0, nc, 0, size); cb = nc;
                Object[] nt = new Object[n]; System.arraycopy(token, 0, nt, 0, size); token = nt;
                long[] nd = new long[n]; System.arraycopy(due, 0, nd, 0, size); due = nd;
            }
            cb[size] = c; token[size] = t; due[size] = d; size++;
        }
        void removeAt(int i) {
            int tail = size - i - 1;
            if (tail > 0) {
                System.arraycopy(cb, i + 1, cb, i, tail);
                System.arraycopy(token, i + 1, token, i, tail);
                System.arraycopy(due, i + 1, due, i, tail);
            }
            size--; cb[size] = null; token[size] = null;
        }
    }
    private final Queue[] mQueues = new Queue[5];
    /* W42: run snapshot per type (reused, main thread only). */
    private final Queue[] mRun = new Queue[5];
    private boolean mScheduled;
    private long mScheduledTargetNanos;
    private long mLastFrameTimeNanos;
    private boolean mInFrame;
    private long mFrameStartNanos;
    private final Runnable mDoFrame = this::doFrame;
    /* W42 proof window (reset after each choreo-w42 line). */
    private int mProofFrames;
    private long mProofIntervalNs, mProofLateNs, mProofEarlyNs;
    private long mProofLateMaxNs, mProofWorkMaxNs;
    private long mProofTravMaxNs;
    private int mProofMiss;
    private long mProofJumped0, mProofIdleDef0;
    private final long[] mProofTypeNs = new long[5];
    private final int[] mProofTypeCb = new int[5];

    private Choreographer(Looper l) {
        mLooper = l;
        mHandler = Handler.createAsync(l); /* async frame msg */
        for (int i = 0; i < 5; i++) { mQueues[i] = new Queue(); mRun[i] = new Queue(); }
    }
    public static Choreographer getInstance() {
        /* W45: main-thread fast path (most posts are main-thread;
         * ThreadLocal lookup per postFrameCallback is frame cost). */
        Choreographer main = sMain;
        if (main != null
                && Thread.currentThread() == main.mLooper.getThread())
            return main;
        Choreographer c = sThread.get();
        if (c == null) {
            Looper l = Looper.myLooper() != null ? Looper.myLooper() : Looper.getMainLooper();
            if (l == Looper.getMainLooper() && sMain != null) c = sMain;
            else { c = new Choreographer(l); if (l == Looper.getMainLooper()) sMain = c; }
            sThread.set(c);
        }
        return c;
    }
    public static Choreographer getMainThreadInstance() { if (sMain == null) sMain = new Choreographer(Looper.getMainLooper()); return sMain; }
    public static long getFrameDelay() { return VSYNC120 ? 8 : 16; }
    public static void setFrameDelay(long d) {}
    public long getFrameTime() { return mLastFrameTimeNanos / 1_000_000L; }
    /* w71: freeze watchdog frame clock (main instance). */
    public static long huskLastFrameMs() {
        Choreographer c = sMain;
        return c == null ? 0 : c.mLastFrameTimeNanos / 1_000_000L;
    }
    public static boolean huskScheduled() {
        Choreographer c = sMain;
        return c != null && c.mScheduled;
    }
    public long getFrameTimeNanos() { return mLastFrameTimeNanos; }
    public long getFrameIntervalNanos() { return FRAME_NS; }

    private synchronized void add(int type, Object cb, Object token, long delayMs) {
        long due;
        if (delayMs <= 0 && mInFrame) due = mFrameStartNanos; /* W42 same-frame later type */
        else due = System.nanoTime() + delayMs * 1_000_000L;
        mQueues[type].add(cb, token, due);
        schedule();
    }
    /* Caller holds this lock (add / doFrame tail). */
    private void schedule() {
        if (mScheduled) {
            /* w71 heal: frame message lost/stuck (target >500ms
             * overdue) -- re-post instead of staying frozen. */
            long overdue = System.nanoTime() - mScheduledTargetNanos;
            if (overdue > 500_000_000L) {
                android.util.Log.i("Husk", "choreo-heal: overdueMs="
                    + (overdue / 1_000_000) + " src=overlay-0a894934");
                mScheduled = false;
            } else return;
        }
        mScheduled = true;
        long now = System.nanoTime();
        long target = mLastFrameTimeNanos + FRAME_NS;
        /* Behind by a full frame: reset grid, no burst. Less
         * than one frame behind: keep the grid target (delay
         * 0, run now, catch up) -- re-anchoring at frame end
         * (W43) added the slip to every following period. */
        if (target < now - FRAME_NS) target = now;
        mScheduledTargetNanos = target;
        /* W45: post at absolute floor(target ms) (due 0-1ms
         * before the grid target, absorbing wait wake
         * latency) with NO park/spin -- W43's park was the
         * poison. nanoTime and uptimeMillis are the same
         * CLOCK_MONOTONIC in this runtime (System_nanoTime /
         * N_uptimeNanos), so the absolute post is exact; a
         * target already past is due immediately. frameTime
         * pinning in doFrame keeps the grid phase.
         * W46: at 120Hz due one ms earlier still (1-2ms
         * before target): W45 earlyMsAvg was 0.04-0.11ms
         * against lateMsAvg 1.11-4.96ms, so the start was
         * still losing to wake latency + queued work and
         * the slip cascaded across slots. Input sampled
         * 1ms earlier is inside one 8.33ms slot; the grid
         * pin keeps period/phase exact. */
        /* Due 1-2ms before the grid target at 120Hz (W46
         * shape, peak 108-115 on device). The 2026-12-21
         * round moved it to 2-3ms; the next device log
         * showed peak 114 / presented ~102 with no
         * early/late improvement on record, so it is
         * reverted to the proven -1ms due. frameTime stays
         * pinned to the grid either way. */
        mHandler.postAtTime(mDoFrame,
                target / 1_000_000L - (VSYNC120 ? 1 : 0));
    }
    public void postCallback(int type, Runnable r, Object token) { add(type, r, token, 0); }
    public void postCallbackDelayed(int type, Runnable r, Object token, long delayMs) { add(type, r, token, delayMs); }
    public void removeCallbacks(int type, Runnable r, Object token) { remove(type, r, token); }
    public void postFrameCallback(FrameCallback cb) { add(CALLBACK_ANIMATION, cb, null, 0); }
    public void postFrameCallbackDelayed(FrameCallback cb, long delayMs) { add(CALLBACK_ANIMATION, cb, null, delayMs); }
    public void removeFrameCallback(FrameCallback cb) { remove(CALLBACK_ANIMATION, cb, null); }
    private synchronized void remove(int type, Object cb, Object token) {
        Queue q = mQueues[type];
        for (int i = q.size - 1; i >= 0; i--) {
            if ((cb == null || q.cb[i] == cb) && (token == null || q.token[i] == token)) q.removeAt(i);
        }
    }

    private void doFrame() {
        long target;
        synchronized (this) {
            mScheduled = false;
            target = mScheduledTargetNanos;
        }
        long now = System.nanoTime();
        synchronized (this) {
            mInFrame = true;
            mFrameStartNanos = now;
        }
        long prevFrame = mLastFrameTimeNanos;
        /* Frame time = grid target when we start within one
         * interval of it on either side (W45 early start);
         * a long stall reports actual now. */
        long frameTime = (target != 0 && now - target < FRAME_NS
                && target - now < FRAME_NS) ? target : now;
        mLastFrameTimeNanos = frameTime;
        if (prevFrame != 0 && frameTime > prevFrame) {
            long interval = frameTime - prevFrame;
            mProofIntervalNs += interval;
            if (interval > FRAME_NS * 3 / 2) mProofMiss++; /* W46 */
        }
        if (target != 0 && now > target) {
            long late = now - target;
            mProofLateNs += late;
            if (late > mProofLateMaxNs) mProofLateMaxNs = late; /* W46 */
        }
        if (target != 0 && now < target) mProofEarlyNs += target - now;
        boolean later = false;
        long frameWorkNs = 0; /* W46 worst-frame proof */
        for (int type = 0; type < 5; type++) {
            Queue run = mRun[type];
            run.size = 0;
            synchronized (this) {
                Queue q = mQueues[type];
                for (int i = 0; i < q.size; ) {
                    if (q.due[i] <= now) {
                        run.add(q.cb[i], q.token[i], q.due[i]);
                        q.removeAt(i);
                    } else { i++; later = true; }
                }
            }
            if (run.size == 0) continue;
            long t0 = System.nanoTime();
            for (int i = 0; i < run.size; i++) {
                Object cb = run.cb[i];
                run.cb[i] = null; run.token[i] = null;
                if (cb instanceof FrameCallback) ((FrameCallback) cb).doFrame(frameTime);
                else ((Runnable) cb).run();
            }
            long typeNs = System.nanoTime() - t0;
            if (type == CALLBACK_TRAVERSAL
                    && typeNs > mProofTravMaxNs)
                mProofTravMaxNs = typeNs;
            frameWorkNs += typeNs;
            mProofTypeNs[type] += typeNs;
            mProofTypeCb[type] += run.size;
            run.size = 0;
        }
        if (frameWorkNs > mProofWorkMaxNs) mProofWorkMaxNs = frameWorkNs;
        synchronized (this) {
            mInFrame = false;
            boolean any = later;
            for (Queue q : mQueues) any |= q.size > 0;
            if (any) schedule();
        }
        if (++mProofFrames >= 240) proofLog();
    }
    private void proofLog() {
        int n = mProofFrames;
        try {
            long jumped = 0, idleDef = 0;
            try {
                android.os.MessageQueue q = mLooper.getQueue();
                jumped = q.huskJumpedCount() - mProofJumped0;
                idleDef = q.huskIdleDeferredCount() - mProofIdleDef0;
                mProofJumped0 = q.huskJumpedCount();
                mProofIdleDef0 = q.huskIdleDeferredCount();
            } catch (Throwable ignored) {}
            android.util.Log.i("Husk", "choreo-0a894934: frames=" + n
                    + " avgIntervalMs=" + (mProofIntervalNs / 1000 / Math.max(1, n - 1) / 1000.0)
                    + " lateMsAvg=" + (mProofLateNs / 1000 / n / 1000.0)
                    + " earlyMsAvg=" + (mProofEarlyNs / 1000 / n / 1000.0)
                    + " inputMs=" + (mProofTypeNs[0] / 1000 / n / 1000.0) + "/" + mProofTypeCb[0]
                    + " animMs=" + (mProofTypeNs[1] / 1000 / n / 1000.0) + "/" + mProofTypeCb[1]
                    + " insetsMs=" + (mProofTypeNs[2] / 1000 / n / 1000.0) + "/" + mProofTypeCb[2]
                    + " travMs=" + (mProofTypeNs[3] / 1000 / n / 1000.0) + "/" + mProofTypeCb[3]
                    + " travAvgMs=" + (mProofTypeCb[3] > 0 ? mProofTypeNs[3] / 1000 / mProofTypeCb[3] / 1000.0 : 0)
                    + " travMaxMs=" + (mProofTravMaxNs / 1000 / 1000.0)
                    + " commitMs=" + (mProofTypeNs[4] / 1000 / n / 1000.0) + "/" + mProofTypeCb[4]
                    + " lateMaxMs=" + (mProofLateMaxNs / 1000 / 1000.0)
                    + " miss=" + mProofMiss
                    + " workMaxMs=" + (mProofWorkMaxNs / 1000 / 1000.0)
                    + " jumped=" + jumped + " idleDef=" + idleDef);
        } catch (Throwable ignored) {}
        mProofFrames = 0;
        mProofIntervalNs = 0;
        mProofLateNs = 0;
        mProofEarlyNs = 0;
        mProofLateMaxNs = 0;
        mProofWorkMaxNs = 0;
        mProofTravMaxNs = 0;
        mProofMiss = 0;
        for (int i = 0; i < 5; i++) { mProofTypeNs[i] = 0; mProofTypeCb[i] = 0; }
    }
    // ---- generated by tools/compat/fillmembers.py: the platform's members this class does not write (signatures only)
    public static android.view.Choreographer getSfInstance() { return null; }
    public static void releaseInstance() {}
    public static long subtractFrameDelay(long p0) { long d = p0 - getFrameDelay(); return d > 0 ? d : 0L; }
    public long getExpectedPresentationTimeMillis() { return (mLastFrameTimeNanos + FRAME_NS) / 1_000_000L; }
    public long getFrameDeadline() { return mLastFrameTimeNanos + FRAME_NS; }
    public long getLastFrameTimeNanos() { return mLastFrameTimeNanos; }
    public long getLatestExpectedPresentTimeNanos() { return mLastFrameTimeNanos + FRAME_NS; }
    public android.os.Looper getLooper() { return mLooper; }
    public void onWaitForBufferRelease(long p0) {}
    public void postVsyncCallback(android.view.Choreographer.VsyncCallback p0) {}
    public void removeVsyncCallback(android.view.Choreographer.VsyncCallback p0) {}
    // ---- end of generated members
    // ---- generated by tools/compat/genstubs.py: the platform's nested classes this class does not write
    public static class FrameData {
        private final java.util.HashMap<String, Object> huskProps = new java.util.HashMap<>();
        public long getFrameTimeNanos() { return (huskProps.get("FrameTimeNanos") instanceof Long ? (Long) huskProps.get("FrameTimeNanos") : 0L); }
        public android.view.Choreographer.FrameTimeline[] getFrameTimelines() { return (android.view.Choreographer.FrameTimeline[]) huskProps.get("FrameTimelines"); }
        public android.view.Choreographer.FrameTimeline getPreferredFrameTimeline() { return (android.view.Choreographer.FrameTimeline) huskProps.get("PreferredFrameTimeline"); }
        protected FrameData() {}
    }
    public static class FrameTimeline {
        private final java.util.HashMap<String, Object> huskProps = new java.util.HashMap<>();
        public long getDeadlineNanos() { return (huskProps.get("DeadlineNanos") instanceof Long ? (Long) huskProps.get("DeadlineNanos") : 0L); }
        public long getExpectedPresentationTimeNanos() { return (huskProps.get("ExpectedPresentationTimeNanos") instanceof Long ? (Long) huskProps.get("ExpectedPresentationTimeNanos") : 0L); }
        public long getVsyncId() { return (huskProps.get("VsyncId") instanceof Long ? (Long) huskProps.get("VsyncId") : 0L); }
        protected FrameTimeline() {}
    }
    public interface VsyncCallback {
        void onVsync(android.view.Choreographer.FrameData p0);
    }
    // ---- end of generated nested classes
}
