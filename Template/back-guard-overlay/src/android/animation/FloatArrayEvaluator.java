/* Overlay shadow of the generated stub whose evaluate()
 * returned null (a ValueAnimator using it would hand apps a
 * null animated value). Real linear interpolation; members
 * cover the core dex class (huskProps, both ctors). */
package android.animation;

@SuppressWarnings({"unchecked", "rawtypes", "deprecation"})
public class FloatArrayEvaluator implements TypeEvaluator {
    private final java.util.HashMap<String, Object> huskProps =
        new java.util.HashMap<>();
    private float[] mReusable;

    public FloatArrayEvaluator() {}

    public FloatArrayEvaluator(float[] p0) { mReusable = p0; }

    public Object evaluate(float p0, Object p1, Object p2) {
        if (p1 instanceof float[] && p2 instanceof float[]) {
            return evaluate(p0, (float[]) p1, (float[]) p2);
        }
        return p2 instanceof float[]
            ? ((float[]) p2).clone() : new float[0];
    }

    public float[] evaluate(float p0, float[] p1, float[] p2) {
        if (p2 == null) return new float[0];
        float[] out = mReusable != null
                && mReusable.length == p2.length
            ? mReusable : new float[p2.length];
        float f = Float.isNaN(p0) ? 0f : p0;
        for (int i = 0; i < p2.length; i++) {
            float start = p1 != null && i < p1.length ? p1[i] : 0f;
            out[i] = start + f * (p2[i] - start);
        }
        return out;
    }
}
