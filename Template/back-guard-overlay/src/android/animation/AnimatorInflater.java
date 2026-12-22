/* Overlay shadow of Husk's AnimatorInflater: the generated
 * Resources overloads returned null, so apps chaining
 * setTarget()/start() on the result NPE exactly like the
 * circular-reveal crash. They now try the real resource
 * inflate and fall back to a harmless real animator.
 * Members cover the core dex class. */
package android.animation;

public class AnimatorInflater {
    public static Animator loadAnimator(
            android.content.Context c, int id) {
        Animator a = null;
        try {
            a = c.getResources().huskLoadAnimator(id);
        } catch (Throwable ignored) {
        }
        return a != null ? a : ValueAnimator.ofFloat(0f, 1f);
    }

    public static StateListAnimator loadStateListAnimator(
            android.content.Context c, int id) {
        return new StateListAnimator();
    }

    public static Animator loadAnimator(
            android.content.res.Resources p0,
            android.content.res.Resources.Theme p1, int p2) {
        Animator a = null;
        try {
            if (p0 != null) a = p0.huskLoadAnimator(p2);
        } catch (Throwable ignored) {
        }
        return a != null ? a : ValueAnimator.ofFloat(0f, 1f);
    }

    public static Animator loadAnimator(
            android.content.res.Resources p0,
            android.content.res.Resources.Theme p1, int p2,
            float p3) {
        return loadAnimator(p0, p1, p2);
    }
}
