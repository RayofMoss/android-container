/* Overlay shadow of Husk's AnimationUtils: the generated
 * loadInterpolator(Resources,...) and
 * makeInChildBottomAnimation returned null, so chaining
 * setDuration()/setInterpolator() on the result can NPE
 * like the circular-reveal crash. Both now return real
 * objects; every other member is the upstream body. */
package android.view.animation;

public class AnimationUtils {
    public static long currentAnimationTimeMillis() {
        return android.os.SystemClock.uptimeMillis();
    }

    public static Animation loadAnimation(
            android.content.Context c, int id) {
        Animation a = null;
        try {
            a = c.getResources().huskLoadAnimation(id);
        } catch (Throwable ignored) {
        }
        if (a != null) return a;
        Animation fallback = new AlphaAnimation(1f, 1f);
        fallback.setDuration(0);
        return fallback;
    }

    public static Interpolator loadInterpolator(
            android.content.Context c, int id) {
        Interpolator i = null;
        try {
            i = c.getResources().huskLoadInterpolator(id);
        } catch (Throwable ignored) {
        }
        return i != null
            ? i : new AccelerateDecelerateInterpolator();
    }

    public static LayoutAnimationController loadLayoutAnimation(
            android.content.Context c, int id) {
        return new LayoutAnimationController(loadAnimation(c, id));
    }

    public static Animation makeInAnimation(
            android.content.Context c, boolean fromLeft) {
        Animation a = new TranslateAnimation(
            Animation.RELATIVE_TO_SELF, fromLeft ? -1 : 1,
            Animation.RELATIVE_TO_SELF, 0, 0, 0, 0, 0);
        a.setDuration(300);
        return a;
    }

    public static Animation makeOutAnimation(
            android.content.Context c, boolean toRight) {
        Animation a = new TranslateAnimation(
            Animation.RELATIVE_TO_SELF, 0,
            Animation.RELATIVE_TO_SELF, toRight ? 1 : -1,
            0, 0, 0, 0);
        a.setDuration(300);
        return a;
    }

    public static long getExpectedPresentationTimeMillis() {
        return 0L;
    }

    public static long getExpectedPresentationTimeNanos() {
        return 0L;
    }

    public static Interpolator loadInterpolator(
            android.content.res.Resources p0,
            android.content.res.Resources.Theme p1, int p2) {
        Interpolator i = null;
        try {
            if (p0 != null) i = p0.huskLoadInterpolator(p2);
        } catch (Throwable ignored) {
        }
        return i != null
            ? i : new AccelerateDecelerateInterpolator();
    }

    public static void lockAnimationClock(long p0) {}

    public static void lockAnimationClock(long p0, long p1) {}

    public static Animation makeInChildBottomAnimation(
            android.content.Context p0) {
        Animation a = new TranslateAnimation(
            Animation.RELATIVE_TO_SELF, 0,
            Animation.RELATIVE_TO_SELF, 0,
            Animation.RELATIVE_TO_SELF, 1,
            Animation.RELATIVE_TO_SELF, 0);
        a.setDuration(300);
        return a;
    }

    public static void unlockAnimationClock() {}
}
