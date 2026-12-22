/* Overlay shadow of the generated core-dex stub, whose
 * createCircularReveal returned null: EhViewer chained
 * setDuration() on it and died with an uncaught NPE on the
 * main thread (device log, GalleryDetailScene:894). This
 * returns a real ValueAnimator that clips the view to a
 * square around the centre while it runs and clears the
 * clip on end/cancel. Members cover the core dex class
 * (public final, huskProps, protected ctor, the one static
 * method); src=overlay-0a894934 in logs proves this dex. */
package android.view;

import android.animation.Animator;
import android.animation.AnimatorListenerAdapter;
import android.animation.ValueAnimator;
import android.graphics.Rect;

@SuppressWarnings({"unchecked", "rawtypes", "deprecation"})
public final class ViewAnimationUtils {
    private final java.util.HashMap<String, Object> huskProps =
        new java.util.HashMap<>();

    protected ViewAnimationUtils() {}

    private static float safeRadius(float r) {
        if (Float.isNaN(r) || r < 0f) return 0f;
        if (Float.isInfinite(r)) return 1_000_000f;
        return r;
    }

    public static Animator createCircularReveal(
            final View view, final int centerX, final int centerY,
            float startRadius, float endRadius) {
        float from = safeRadius(startRadius);
        float to = safeRadius(endRadius);
        ValueAnimator animator = ValueAnimator.ofFloat(from, to);
        if (view != null) {
            animator.addUpdateListener(
                new ValueAnimator.AnimatorUpdateListener() {
                    @Override public void onAnimationUpdate(
                            ValueAnimator a) {
                        Object v = a.getAnimatedValue();
                        float r = v instanceof Number
                            ? safeRadius(((Number) v).floatValue())
                            : 0f;
                        int rad = (int) Math.ceil(r);
                        try {
                            view.setClipBounds(new Rect(
                                centerX - rad, centerY - rad,
                                centerX + rad, centerY + rad));
                        } catch (Throwable ignored) {
                        }
                    }
                });
            animator.addListener(new AnimatorListenerAdapter() {
                @Override public void onAnimationEnd(Animator a) {
                    clear();
                }
                @Override public void onAnimationCancel(Animator a) {
                    clear();
                }
                private void clear() {
                    try {
                        view.setClipBounds(null);
                    } catch (Throwable ignored) {
                    }
                }
            });
        }
        android.util.Log.i("Husk",
            "anim: circular-reveal created src=overlay-0a894934");
        return animator;
    }
}
