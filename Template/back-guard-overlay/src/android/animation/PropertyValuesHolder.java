/* Overlay shadow: core-dex ofMulti and ofObject(converter,
 * path) returned null (apps chaining on it NPE). This is
 * the upstream implementation plus real multi/converter/
 * path holders. Members cover the core dex class. */
package android.animation;

import android.graphics.Path;
import android.graphics.PathMeasure;
import android.graphics.PointF;
import android.util.Property;
import java.lang.reflect.Method;

@SuppressWarnings({"unchecked", "rawtypes", "deprecation"})
public class PropertyValuesHolder implements Cloneable {
    String mName;
    Property mProperty;
    Object[] mValues;
    Class<?> mType;
    TypeEvaluator mEvaluator;
    Object mAnimated;
    private Method mSetter, mGetter;
    private Class<?> mBoundClass;
    private TypeConverter mConverter;
    private boolean mMultiArg;

    private PropertyValuesHolder(String name) { mName = name; }
    private PropertyValuesHolder(Property p) {
        mProperty = p;
        if (p != null) mName = p.getName();
    }
    public static PropertyValuesHolder ofFloat(String name, float... v) {
        PropertyValuesHolder h = new PropertyValuesHolder(name);
        h.setFloatValues(v); return h;
    }
    public static PropertyValuesHolder ofFloat(Property<?, Float> p, float... v) {
        PropertyValuesHolder h = new PropertyValuesHolder(p);
        h.setFloatValues(v); return h;
    }
    public static PropertyValuesHolder ofInt(String name, int... v) {
        PropertyValuesHolder h = new PropertyValuesHolder(name);
        h.setIntValues(v); return h;
    }
    public static PropertyValuesHolder ofInt(Property<?, Integer> p, int... v) {
        PropertyValuesHolder h = new PropertyValuesHolder(p);
        h.setIntValues(v); return h;
    }
    public static PropertyValuesHolder ofObject(String name, TypeEvaluator e, Object... v) {
        PropertyValuesHolder h = new PropertyValuesHolder(name);
        h.setObjectValues(v); h.mEvaluator = e; return h;
    }
    public static <V> PropertyValuesHolder ofObject(Property p, TypeEvaluator<V> e, V... v) {
        PropertyValuesHolder h = new PropertyValuesHolder(p);
        h.setObjectValues(v); h.mEvaluator = e; return h;
    }
    public static PropertyValuesHolder ofKeyframe(String name, Keyframe... k) {
        PropertyValuesHolder h = new PropertyValuesHolder(name);
        h.setKeyframes(k);
        return h;
    }
    public static PropertyValuesHolder ofKeyframe(Property p, Keyframe... k) {
        PropertyValuesHolder h = ofKeyframe(p.getName(), k);
        h.mProperty = p; return h;
    }

    private static Object convert(TypeConverter c, Object v) {
        if (c == null || v == null) return v;
        try { return c.convert(v); } catch (Throwable t) { return v; }
    }
    private static Object[] converted(TypeConverter c, Object[] v) {
        if (v == null) return new Object[0];
        Object[] out = new Object[v.length];
        for (int i = 0; i < v.length; i++) out[i] = convert(c, v[i]);
        return out;
    }
    private static float[][] samplePath(Path path) {
        float[][] pts = new float[33][2];
        try {
            PathMeasure pm = new PathMeasure(path, false);
            float len = pm.getLength();
            float[] pos = new float[2];
            for (int i = 0; i < pts.length; i++) {
                pm.getPosTan(len * i / (pts.length - 1), pos, null);
                pts[i][0] = pos[0]; pts[i][1] = pos[1];
            }
        } catch (Throwable ignored) {}
        return pts;
    }

    public static PropertyValuesHolder ofMultiFloat(String name, float[][] v) {
        PropertyValuesHolder h = new PropertyValuesHolder(name);
        h.mType = float[].class; h.mMultiArg = true;
        h.mEvaluator = new FloatArrayEvaluator();
        h.mValues = v == null ? new Object[0] : v.clone();
        return h;
    }
    public static PropertyValuesHolder ofMultiInt(String name, int[][] v) {
        PropertyValuesHolder h = new PropertyValuesHolder(name);
        h.mType = int[].class; h.mMultiArg = true;
        h.mEvaluator = new IntArrayEvaluator();
        h.mValues = v == null ? new Object[0] : v.clone();
        return h;
    }
    public static PropertyValuesHolder ofMultiFloat(
            String name, TypeConverter c, TypeEvaluator e, Object[] v) {
        PropertyValuesHolder h = new PropertyValuesHolder(name);
        h.mConverter = c; h.mEvaluator = e; h.mMultiArg = true;
        h.mValues = converted(c, v);
        h.mType = h.mValues.length > 0 && h.mValues[0] != null
            ? h.mValues[0].getClass() : float[].class;
        if (h.mEvaluator == null) h.mEvaluator = new FloatArrayEvaluator();
        return h;
    }
    public static PropertyValuesHolder ofMultiInt(
            String name, TypeConverter c, TypeEvaluator e, Object[] v) {
        PropertyValuesHolder h = ofMultiFloat(name, c, e, v);
        if (e == null) h.mEvaluator = new IntArrayEvaluator();
        return h;
    }
    public static PropertyValuesHolder ofMultiFloat(
            String name, TypeConverter c, TypeEvaluator e, Keyframe[] k) {
        Object[] v = new Object[k == null ? 0 : k.length];
        for (int i = 0; i < v.length; i++) v[i] = k[i].getValue();
        return ofMultiFloat(name, c, e, v);
    }
    public static PropertyValuesHolder ofMultiInt(
            String name, TypeConverter c, TypeEvaluator e, Keyframe[] k) {
        Object[] v = new Object[k == null ? 0 : k.length];
        for (int i = 0; i < v.length; i++) v[i] = k[i].getValue();
        return ofMultiInt(name, c, e, v);
    }
    public static PropertyValuesHolder ofMultiFloat(String name, Path path) {
        return ofMultiFloat(name, samplePath(path));
    }
    public static PropertyValuesHolder ofMultiInt(String name, Path path) {
        float[][] f = samplePath(path);
        int[][] v = new int[f.length][2];
        for (int i = 0; i < f.length; i++) {
            v[i][0] = Math.round(f[i][0]);
            v[i][1] = Math.round(f[i][1]);
        }
        return ofMultiInt(name, v);
    }
    public static PropertyValuesHolder ofObject(
            Property p, TypeConverter c, TypeEvaluator e, Object[] v) {
        PropertyValuesHolder h = new PropertyValuesHolder(p);
        h.mConverter = c; h.mEvaluator = e;
        h.mValues = converted(c, v);
        h.mType = h.mValues.length > 0 && h.mValues[0] != null
            ? h.mValues[0].getClass() : Object.class;
        return h;
    }
    public static PropertyValuesHolder ofObject(
            String name, TypeConverter c, Path path) {
        float[][] f = samplePath(path);
        Object[] v = new Object[f.length];
        for (int i = 0; i < f.length; i++) {
            v[i] = convert(c, new PointF(f[i][0], f[i][1]));
        }
        PropertyValuesHolder h = new PropertyValuesHolder(name);
        h.mConverter = c; h.mValues = v;
        h.mType = v.length > 0 && v[0] != null
            ? v[0].getClass() : PointF.class;
        h.mEvaluator = new PointFEvaluator();
        return h;
    }
    public static PropertyValuesHolder ofObject(
            Property p, TypeConverter c, Path path) {
        PropertyValuesHolder h = ofObject(p.getName(), c, path);
        h.mProperty = p;
        return h;
    }

    public void setFloatValues(float... v) {
        mType = float.class; mValues = new Object[v.length];
        for (int i = 0; i < v.length; i++) mValues[i] = v[i];
    }
    public void setIntValues(int... v) {
        mType = int.class; mValues = new Object[v.length];
        for (int i = 0; i < v.length; i++) mValues[i] = v[i];
    }
    public void setObjectValues(Object... v) {
        mType = v.length > 0 && v[0] != null
            ? v[0].getClass() : Object.class;
        mValues = v;
    }
    public void setKeyframes(Keyframe... k) {
        Object[] v = new Object[k == null ? 0 : k.length];
        for (int i = 0; i < v.length; i++) v[i] = k[i].getValue();
        mValues = v;
        mType = v.length > 0 && v[0] instanceof Integer
            ? int.class : float.class;
    }
    public void setEvaluator(TypeEvaluator e) { mEvaluator = e; }
    public void setConverter(TypeConverter c) {
        mConverter = c;
        if (c != null && mValues != null) {
            mValues = converted(c, mValues);
            if (mValues.length > 0 && mValues[0] != null) {
                mType = mValues[0].getClass();
            }
        }
    }
    public void setPropertyName(String n) { mName = n; }
    public String getPropertyName() { return mName; }
    public void setProperty(Property p) { mProperty = p; }
    public Object getAnimatedValue() { return mAnimated; }
    public Class getValueType() { return mType; }
    public void getPropertyValues(PropertyValues out) {
        if (out == null) return;
        out.propertyName = mName;
        out.type = mType;
        out.startValue = mValues != null && mValues.length > 0
            ? mValues[0] : null;
        out.endValue = mValues != null && mValues.length > 0
            ? mValues[mValues.length - 1] : null;
        out.dataSource = new PropertyValues.DataSource() {
            public Object getValueAtFraction(float f) {
                calculate(f);
                return mAnimated;
            }
        };
    }

    void calculate(float f) {
        if (mValues == null || mValues.length == 0) return;
        if (mValues.length == 1) { mAnimated = mValues[0]; return; }
        float scaled = f * (mValues.length - 1);
        int i = Math.max(0, Math.min(mValues.length - 2,
            (int) Math.floor(scaled)));
        float local = scaled - i;
        Object a = mValues[i], b = mValues[i + 1];
        if (mEvaluator != null) {
            mAnimated = mEvaluator.evaluate(local, a, b);
        } else if (a instanceof Float && b instanceof Float) {
            mAnimated = (Float) a + local * ((Float) b - (Float) a);
        } else if (a instanceof Integer && b instanceof Integer) {
            mAnimated = (int) ((Integer) a
                + local * ((Integer) b - (Integer) a));
        } else {
            mAnimated = local < 1 ? a : b;
        }
    }
    private static String setterName(String prefix, String n) {
        return prefix + Character.toUpperCase(n.charAt(0))
            + n.substring(1);
    }
    private Method find(Class<?> c, String name, Class<?>... args) {
        for (Class<?> k = c; k != null; k = k.getSuperclass()) {
            try {
                Method m = k.getDeclaredMethod(name, args);
                m.setAccessible(true); return m;
            } catch (NoSuchMethodException e) {}
        }
        try { return c.getMethod(name, args); }
        catch (NoSuchMethodException e) { return null; }
    }
    private void bind(Object target) {
        if (mBoundClass == target.getClass()
                || mProperty != null || mName == null) return;
        mBoundClass = target.getClass();
        Class<?> t = mType == Float.class ? float.class
            : mType == Integer.class ? int.class : mType;
        mSetter = t == null ? null
            : find(mBoundClass, setterName("set", mName), t);
        if (mSetter == null && t == float.class) {
            mSetter = find(mBoundClass, setterName("set", mName),
                Float.class);
        }
        if (mSetter == null && t == int.class) {
            mSetter = find(mBoundClass, setterName("set", mName),
                Integer.class);
        }
        if (mSetter == null && mMultiArg
                && mAnimated instanceof float[]) {
            mSetter = find(mBoundClass, setterName("set", mName),
                float.class, float.class);
        }
        if (mSetter == null && mMultiArg
                && mAnimated instanceof int[]) {
            mSetter = find(mBoundClass, setterName("set", mName),
                int.class, int.class);
        }
        if (mSetter == null) {
            mSetter = find(mBoundClass, setterName("set", mName),
                Object.class);
        }
        mGetter = find(mBoundClass, setterName("get", mName));
    }
    void setupStart(Object target) {
        if (target == null || mValues == null
                || mValues.length != 1) return;
        Object start = null;
        try {
            if (mProperty != null) start = mProperty.get(target);
            else {
                bind(target);
                if (mGetter != null) start = mGetter.invoke(target);
            }
        } catch (Exception e) {}
        if (start != null) mValues = new Object[] { start, mValues[0] };
    }
    void apply(Object target) {
        if (target == null || mAnimated == null) return;
        try {
            if (mProperty != null) {
                mProperty.set(target, mAnimated);
            } else {
                bind(target);
                if (mSetter == null) return;
                Class<?>[] pt = mSetter.getParameterTypes();
                if (pt.length == 2 && mAnimated instanceof float[]) {
                    float[] a = (float[]) mAnimated;
                    mSetter.invoke(target,
                        a.length > 0 ? a[0] : 0f,
                        a.length > 1 ? a[1] : 0f);
                } else if (pt.length == 2
                        && mAnimated instanceof int[]) {
                    int[] a = (int[]) mAnimated;
                    mSetter.invoke(target,
                        a.length > 0 ? a[0] : 0,
                        a.length > 1 ? a[1] : 0);
                } else {
                    mSetter.invoke(target, mAnimated);
                }
            }
        } catch (Exception e) {
            android.util.Log.w("PropertyValuesHolder",
                "cannot set " + mName + " on "
                + target.getClass().getName(), e);
        }
    }
    @Override public PropertyValuesHolder clone() {
        try {
            PropertyValuesHolder h =
                (PropertyValuesHolder) super.clone();
            h.mValues = mValues == null ? null : mValues.clone();
            return h;
        } catch (CloneNotSupportedException e) {
            throw new AssertionError();
        }
    }

    public static class PropertyValues {
        private final java.util.HashMap<String, Object> huskProps =
            new java.util.HashMap<>();
        public DataSource dataSource;
        public Object endValue;
        public String propertyName;
        public Object startValue;
        public Class type;
        public PropertyValues() {}
        public interface DataSource {
            Object getValueAtFraction(float p0);
        }
    }
}
