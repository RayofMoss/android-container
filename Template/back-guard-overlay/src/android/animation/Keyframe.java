/* Overlay shadow: core-dex ofObject(fraction) returned
 * null, getType null, setValue no-op. Upstream plus real
 * members. Nested class names cover the core dex. */
package android.animation;

@SuppressWarnings({"unchecked", "rawtypes", "deprecation"})
public abstract class Keyframe implements Cloneable {
    float mFraction;
    TimeInterpolator mInterpolator;
    boolean mHasValue = true;

    public static Keyframe ofFloat(float f, float v) {
        FloatKeyframe k = new FloatKeyframe();
        k.mFraction = f; k.v = v; return k;
    }
    public static Keyframe ofFloat(float f) { return ofFloat(f, 0); }
    public static Keyframe ofInt(float f, int v) {
        IntKeyframe k = new IntKeyframe();
        k.mFraction = f; k.v = v; return k;
    }
    public static Keyframe ofInt(float f) { return ofInt(f, 0); }
    public static Keyframe ofObject(float f, Object v) {
        ObjectKeyframe k = new ObjectKeyframe();
        k.mFraction = f; k.v = v; return k;
    }
    public static Keyframe ofObject(float f) {
        ObjectKeyframe k = new ObjectKeyframe();
        k.mFraction = f; k.mHasValue = false; return k;
    }
    public abstract Object getValue();
    public void setValue(Object v) {
        mHasValue = true;
        if (this instanceof FloatKeyframe) {
            ((FloatKeyframe) this).v = v instanceof Number
                ? ((Number) v).floatValue() : 0f;
        } else if (this instanceof IntKeyframe) {
            ((IntKeyframe) this).v = v instanceof Number
                ? ((Number) v).intValue() : 0;
        } else if (this instanceof ObjectKeyframe) {
            ((ObjectKeyframe) this).v = v;
        }
    }
    public Class getType() {
        if (this instanceof FloatKeyframe) return float.class;
        if (this instanceof IntKeyframe) return int.class;
        Object v = getValue();
        return v != null ? v.getClass() : Object.class;
    }
    public float getFraction() { return mFraction; }
    public void setFraction(float f) { mFraction = f; }
    public TimeInterpolator getInterpolator() { return mInterpolator; }
    public void setInterpolator(TimeInterpolator i) {
        mInterpolator = i;
    }
    public boolean hasValue() { return mHasValue; }

    static class FloatKeyframe extends Keyframe {
        float v;
        public Object getValue() { return v; }
    }
    static class IntKeyframe extends Keyframe {
        int v;
        public Object getValue() { return v; }
    }
    static class ObjectKeyframe extends Keyframe {
        Object v;
        public Object getValue() { return v; }
    }

    @Override public Keyframe clone() {
        try { return (Keyframe) super.clone(); }
        catch (CloneNotSupportedException e) {
            throw new AssertionError();
        }
    }
}
