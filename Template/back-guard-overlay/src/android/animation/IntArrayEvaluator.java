/* Overlay shadow of the generated stub whose evaluate()
 * returned null. Real linear interpolation; members cover
 * the core dex class (huskProps, both ctors). */
package android.animation;

@SuppressWarnings({"unchecked", "rawtypes", "deprecation"})
public class IntArrayEvaluator implements TypeEvaluator {
    private final java.util.HashMap<String, Object> huskProps =
        new java.util.HashMap<>();
    private int[] mReusable;

    public IntArrayEvaluator() {}

    public IntArrayEvaluator(int[] p0) { mReusable = p0; }

    public Object evaluate(float p0, Object p1, Object p2) {
        if (p1 instanceof int[] && p2 instanceof int[]) {
            return evaluate(p0, (int[]) p1, (int[]) p2);
        }
        return p2 instanceof int[]
            ? ((int[]) p2).clone() : new int[0];
    }

    public int[] evaluate(float p0, int[] p1, int[] p2) {
        if (p2 == null) return new int[0];
        int[] out = mReusable != null
                && mReusable.length == p2.length
            ? mReusable : new int[p2.length];
        float f = Float.isNaN(p0) ? 0f : p0;
        for (int i = 0; i < p2.length; i++) {
            int start = p1 != null && i < p1.length ? p1[i] : 0;
            out[i] = start + (int) (f * (p2[i] - start));
        }
        return out;
    }
}
