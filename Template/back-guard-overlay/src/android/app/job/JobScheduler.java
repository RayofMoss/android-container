package android.app.job;
/* W36 overlay copy of the Husk framework JobScheduler with one
 * change: schedule() throttling. Upstream Impl.schedule() runs
 * the job immediately on the main Looper; WorkManager reschedules
 * itself on completion, forming a tight loop that flooded the
 * main thread and the log (14k Scheduling lines in one session,
 * starving input/render). Same job id runs at most once per
 * second and at most 30 jobs run per second overall. w71: the
 * device freeze showed that is still far too hot under the
 * interpreter (WorkManager self-reschedule saturated the main
 * thread, frames stopped while input still flowed). Now the
 * first run of an id is immediate, repeats of the same id are
 * at least 15s apart, and at most 2 jobs run per second
 * overall. JobInfo periodic/minLatency getters are stubs in
 * this framework, so repeats are throttled by id instead.
 * A throttled
 * schedule is NOT dropped: it is stored and re-run via
 * Handler.postDelayed once its throttle window opens (one pending
 * retry per job id, latest JobInfo wins, cancel cancels the
 * retry), so a one-shot job that lands inside a window still
 * runs -- delayed, never lost. schedule() reports success,
 * matching Android semantics where it never runs work
 * synchronously. */
public abstract class JobScheduler {
    public static final int RESULT_FAILURE = 0, RESULT_SUCCESS = 1;
    public abstract int schedule(JobInfo job); public abstract int enqueue(JobInfo job, JobWorkItem w); public abstract void cancel(int id); public abstract void cancelAll();
    public abstract java.util.List<JobInfo> getAllPendingJobs(); public abstract JobInfo getPendingJob(int id);
    /** Jobs are kept but not run: Husk runs one app in the foreground. */
    public static final class Impl extends JobScheduler {
        private final java.util.HashMap<Integer, JobInfo> mJobs = new java.util.HashMap<>();
        private final java.util.HashMap<Integer, Long> mLastRun = new java.util.HashMap<>();
        /* One pending delayed retry per job id; value is the retry
         * token so a retry posted before cancel()/reschedule can
         * tell it is stale and do nothing. */
        private final java.util.HashMap<Integer, Object> mRetry = new java.util.HashMap<>();
        private long mWindowStart = 0;
        private int mWindowRuns = 0;
        public synchronized int schedule(JobInfo j) {
            mJobs.put(j.getId(), j);
            long now = System.currentTimeMillis();
            long delay = 0;
            Long last = mLastRun.get(j.getId());
            if (last != null && now - last < 15000)
                delay = Math.max(delay, last + 15000 - now);
            if (now - mWindowStart >= 1000) { mWindowStart = now; mWindowRuns = 0; }
            if (mWindowRuns >= 2)
                delay = Math.max(delay, mWindowStart + 1000 - now);
            if (delay > 0) {
                if (delay > 5000)
                    android.util.Log.i("Husk", "jobsched: id=" + j.getId()
                        + " delayMs=" + delay + " src=overlay-0a894934");
                postRetry(j.getId(), delay + 10);
                return RESULT_SUCCESS;
            }
            mLastRun.put(j.getId(), now);
            mWindowRuns++;
            husk.Services.runJob(j);
            return RESULT_SUCCESS;
        }
        /* Delayed re-run of a throttled schedule. Coalesced per id:
         * repeated throttled schedules while a retry is pending
         * only update mJobs (latest JobInfo), the pending retry
         * picks it up. If the retry fires and is throttled again
         * (window still busy), schedule() posts a fresh retry --
         * the job is delayed until it runs, never dropped. */
        private void postRetry(final int id, long delayMs) {
            if (mRetry.containsKey(id)) return;
            android.os.Looper looper = android.os.Looper.getMainLooper();
            if (looper == null) {
                /* No main Looper yet: cannot delay, run now rather
                 * than lose the job. */
                JobInfo j = mJobs.get(id);
                if (j != null) {
                    mLastRun.put(id, System.currentTimeMillis());
                    husk.Services.runJob(j);
                }
                return;
            }
            final Object token = new Object();
            mRetry.put(id, token);
            new android.os.Handler(looper).postDelayed(new Runnable() {
                public void run() {
                    synchronized (Impl.this) {
                        if (mRetry.get(id) != token) return; /* cancelled/superseded */
                        mRetry.remove(id);
                        JobInfo j = mJobs.get(id);
                        if (j != null) schedule(j);
                    }
                }
            }, delayMs);
        }
        public int enqueue(JobInfo j, JobWorkItem w) { return schedule(j); }
        public synchronized void cancel(int id) { mJobs.remove(id); mRetry.remove(id); }
        public synchronized void cancelAll() { mJobs.clear(); mRetry.clear(); }
        public java.util.List<JobInfo> getAllPendingJobs() { return new java.util.ArrayList<>(mJobs.values()); }
        public JobInfo getPendingJob(int id) { return mJobs.get(id); }
    }
    /** One scheduler serves every namespace here. */
    public JobScheduler forNamespace(String namespace) { return this; }
    public String getNamespace() { return null; }
    // ---- generated by tools/compat/fillmembers.py: the platform's members this class does not write (signatures only)
    public static final int PENDING_JOB_REASON_APP = 1;
    public static final int PENDING_JOB_REASON_APP_STANDBY = 2;
    public static final int PENDING_JOB_REASON_BACKGROUND_RESTRICTION = 3;
    public static final int PENDING_JOB_REASON_CONSTRAINT_BATTERY_NOT_LOW = 4;
    public static final int PENDING_JOB_REASON_CONSTRAINT_CHARGING = 5;
    public static final int PENDING_JOB_REASON_CONSTRAINT_CONNECTIVITY = 6;
    public static final int PENDING_JOB_REASON_CONSTRAINT_CONTENT_TRIGGER = 7;
    public static final int PENDING_JOB_REASON_CONSTRAINT_DEADLINE = 16;
    public static final int PENDING_JOB_REASON_CONSTRAINT_DEVICE_IDLE = 8;
    public static final int PENDING_JOB_REASON_CONSTRAINT_MINIMUM_LATENCY = 9;
    public static final int PENDING_JOB_REASON_CONSTRAINT_PREFETCH = 10;
    public static final int PENDING_JOB_REASON_CONSTRAINT_STORAGE_NOT_LOW = 11;
    public static final int PENDING_JOB_REASON_DEVICE_STATE = 12;
    public static final int PENDING_JOB_REASON_EXECUTING = -1;
    public static final int PENDING_JOB_REASON_INVALID_JOB_ID = -2;
    public static final int PENDING_JOB_REASON_JOB_SCHEDULER_OPTIMIZATION = 13;
    public static final int PENDING_JOB_REASON_QUOTA = 14;
    public static final int PENDING_JOB_REASON_UNDEFINED = 0;
    public static final int PENDING_JOB_REASON_USER = 15;
    public static final long THROW_ON_INVALID_DATA_TRANSFER_IMPLEMENTATION = 255371817L;
    public static java.lang.String sanitizeNamespace(java.lang.String p0) { return null; }
    public boolean canRunUserInitiatedJobs() { return true; }
    public void cancelInAllNamespaces() {}
    public java.util.List getAllJobSnapshots() { return new java.util.ArrayList(); }
    public int getPendingJobReason(int p0) { return 0; }
    public int[] getPendingJobReasons(int p0) { return null; }
    public java.util.List getPendingJobReasonsHistory(int p0) { return new java.util.ArrayList(); }
    public java.util.Map getPendingJobsInAllNamespaces() { return new java.util.HashMap(); }
    public java.util.List getStartedJobs() { return new java.util.ArrayList(); }
    public boolean hasRunUserInitiatedJobsPermission(java.lang.String p0, int p1) { return false; }
    public void notePendingUserRequestedAppStop(java.lang.String p0, int p1, java.lang.String p2) {}
    public int scheduleAsPackage(android.app.job.JobInfo p0, java.lang.String p1, int p2, java.lang.String p3) { return schedule(p0); }
    // ---- end of generated members
}
