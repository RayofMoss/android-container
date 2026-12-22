/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * Java apps on Husk's Dalvik runtime: the natives of Husk's Java framework (husk.Native, android.opengl.GLES20), the GL thread a
 * GLSurfaceView's renderer runs on, the touch queue, and the driver that starts an app (husk.AppRunner).
 *
 * The framework itself is Java (src/java-framework): Activity, View, Handler and the rest are classes run by the interpreter. What
 * they cannot do in Java is here.
 */
#define _DARWIN_C_SOURCE
#include "husk-tl-dvm-javaapp.h"
#include "husk-tl-dvm-gl.h"
#include "husk-tl-aosp.h"
#include "husk-tl-dvm.h"

#include <CoreFoundation/CoreFoundation.h>
#include <fcntl.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "husk-tl-bionic.h"
#include "husk-tl-egl.h"
#include "husk-tl-internal.h"
#include "husk-tl-ld.h"
#include "skia-bridge-weak.h" /* W34 tl_gl_diag（弱符号头，含 include guard） */

void tl_nwindow_configure(int w, int h, void *layer);
void *tl_nwindow_get(void);

static struct {
    tl_javaapp_config cfg;
    char apk[1024], data[512], ext[512], pkg[200], activity[260], application[260], frame_dir[512], angle_egl[600], angle_gles[600];
    pthread_mutex_t q_lock;
    int32_t q[4096]; int qn;                    /* packed input events: phase, id, x bits, y bits */
    /* W32 input diagnostics (atomic, no extra lock on touch path) */
    atomic_ulong in_enq, in_drop, in_poll, in_drained;
    atomic_ulong in_down, in_up, in_cancel, in_move, in_back;
    atomic_ulong in_coalesced; /* W40 backlog move coalescing */
    atomic_long in_last_poll_ms, in_last_enq_ms;
    atomic_int in_qmax;
    atomic_ulong in_session; /* B4: monotonic, retained; counters reset */
    atomic_ulong frames;
    atomic_bool ended, paused, render_requested;
    jobj *gl_view, *gl_renderer;
    int gl_version;
    pthread_t gl_thread, app_thread;
    bool gl_started, app_started, gl_thread_started;   /* gl_started: the app's GLSurfaceView renderer was handed over (N_startGL) */
    jobj *content;
    char fwres[1024];
    tl_zip fwres_zip; bool fwres_tried, fwres_ok;
    pthread_mutex_t t_lock;
    char **text; int ntext, ctext;              /* typed text waiting for Native.pollText: "t<text>", "d", "e", "h" */
    int insets[5];                              /* left, top, right, bottom, keyboard */
} A = { .q_lock = PTHREAD_MUTEX_INITIALIZER, .t_lock = PTHREAD_MUTEX_INITIALIZER };

/* W9：显示尺寸（CAMetalLayer drawable 全尺寸），GL 视口按它开；<=0 时等于
 * 渲染尺寸（3.1.9 行为）。恢复 3.1.10 的契约（4.0.0 重写时丢了）：
 * 渲染尺寸只缩 Java 位图与纹理上传，放大走 GL 全屏四边形。 */
/* w72: display size is hot-updatable. The guest surface used to
 * be frozen at the launch window size: launched in the host
 * floating window (or restored from PiP/minimize to fullscreen)
 * the drawable/viewport stayed at the small size and content
 * sat in the bottom-left with the rest black (CAMetalLayer does
 * not stretch a small drawable). The template now syncs
 * drawableSize to the live window bounds and calls
 * tl_javaapp_set_display_size; every present path reads
 * disp_w()/disp_h() per frame, so the GL quad stretches the
 * render-size texture to the full window. Java render size and
 * density stay at launch values (no guest relayout). */
static atomic_int g_disp_w, g_disp_h;
static int disp_w(void) { int v = atomic_load(&g_disp_w); return v > 0 ? v : (A.cfg.display_width > 0 ? A.cfg.display_width : A.cfg.width); }
static int disp_h(void) { int v = atomic_load(&g_disp_h); return v > 0 ? v : (A.cfg.display_height > 0 ? A.cfg.display_height : A.cfg.height); }
void tl_javaapp_set_display_size(int w, int h)
{
    if (w <= 0 || h <= 0) return;
    int ow = disp_w(), oh = disp_h();
    atomic_store(&g_disp_w, w);
    atomic_store(&g_disp_h, h);
    atomic_store(&A.render_requested, true);
    if (ow != w || oh != h)
        tl_log_line("surface-gl: display %dx%d -> %dx%d render %dx%d src=0a894934",
                    ow, oh, w, h, A.cfg.width, A.cfg.height);
}

static jvalue L(void *p) { jvalue v; v.j = 0; v.l = p; return v; }
static jvalue I(int32_t i) { jvalue v; v.j = (uint32_t)i; return v; }
static jvalue J(int64_t j) { jvalue v; v.j = j; return v; }
static jvalue F(float f) { jvalue v; v.j = 0; v.f = f; return v; }

/* ================================================================== GL helpers for the generated natives */

void *gl_fn(const char *name) { return tl_egl_resolve(name); }

const char *gl_str(jobj *s) { return s ? tl_jni_string(s) : NULL; }

void *gl_array(jobj *arr, int32_t offset)
{
    if (!arr) return NULL;
    if (arr->kind == TL_K_PRIM_ARRAY) return (uint8_t *)arr->arr.data + (size_t)offset * arr->arr.esz;
    return NULL;
}

/* A java.nio buffer's address: a direct one's memory, or a heap one's backing array, from its position. */
void *gl_buffer(jobj *b)
{
    if (!b) return NULL;
    static dvm_field *f_addr, *f_pos, *f_shift;
    dvm_class *bc = dvm_class_of(dvm_class_named("java/nio/Buffer"));
    if (!f_addr && bc) { f_addr = dvm_find_field(bc, "address", false); f_pos = dvm_find_field(bc, "position", false); f_shift = dvm_find_field(bc, "_elementSizeShift", false); }
    if (!f_addr) return NULL;
    jvalue *s = dvm_slots(b);
    int64_t addr = s[f_addr->slot].j;
    int32_t pos = f_pos ? s[f_pos->slot].i : 0, shift = f_shift ? s[f_shift->slot].i : 0;
    if (addr) return (void *)(uintptr_t)(addr + ((int64_t)pos << shift));
    /* a heap buffer: hb (its array) and offset, on the concrete class */
    dvm_class *c = dvm_class_of(dvm_object_class(b));
    dvm_field *hb = c ? dvm_find_field(c, "hb", false) : NULL, *off = c ? dvm_find_field(c, "offset", false) : NULL;
    if (!hb) return NULL;
    jobj *arr = s[hb->slot].l;
    if (!arr || arr->kind != TL_K_PRIM_ARRAY) return NULL;
    int32_t o = off ? s[off->slot].i : 0;
    return (uint8_t *)arr->arr.data + ((int64_t)(o + pos) << shift);
}

/* ---- the GLES20 calls that hand back strings, written by hand */

static jobj *jstr(const char *s) { return dvm_new_string_utf8(s ? s : ""); }
#define NAT(fn) static bool fn(jobj *self, const jvalue *a, jvalue *ret)

NAT(G_glGetString)
{
    (void)self;
    const unsigned char *(*f)(uint32_t) = gl_fn("glGetString");
    const unsigned char *s = f ? f((uint32_t)a[0].i) : NULL;
    *ret = L(s ? jstr((const char *)s) : NULL);
    return true;
}
static jobj *info_log(const char *getiv, const char *getlog, int32_t obj)
{
    void (*iv)(uint32_t, uint32_t, int32_t *) = gl_fn(getiv);
    void (*lg)(uint32_t, int32_t, int32_t *, char *) = gl_fn(getlog);
    int32_t len = 0;
    if (iv) iv((uint32_t)obj, 0x8B84 /* GL_INFO_LOG_LENGTH */, &len);
    if (len <= 0 || !lg) return jstr("");
    char *buf = calloc(1, (size_t)len + 1);
    lg((uint32_t)obj, len, NULL, buf);
    jobj *r = jstr(buf);
    free(buf);
    return r;
}
NAT(G_glGetProgramInfoLog) { (void)self; *ret = L(info_log("glGetProgramiv", "glGetProgramInfoLog", a[0].i)); return true; }
NAT(G_glGetShaderInfoLog) { (void)self; *ret = L(info_log("glGetShaderiv", "glGetShaderInfoLog", a[0].i)); return true; }
NAT(G_glGetShaderSource)
{
    (void)self;
    void (*f)(uint32_t, int32_t, int32_t *, char *) = gl_fn("glGetShaderSource");
    char buf[65536] = "";
    if (f) f((uint32_t)a[0].i, sizeof(buf), NULL, buf);
    *ret = L(jstr(buf));
    return true;
}
static jobj *active(const char *fn, int32_t program, int32_t index, int32_t *size, int32_t *type)
{
    void (*f)(uint32_t, uint32_t, int32_t, int32_t *, int32_t *, uint32_t *, char *) = gl_fn(fn);
    char name[512] = ""; int32_t len = 0, sz = 0; uint32_t ty = 0;
    if (f) f((uint32_t)program, (uint32_t)index, sizeof(name), &len, &sz, &ty, name);
    if (size) *size = sz;
    if (type) *type = (int32_t)ty;
    return jstr(name);
}
NAT(G_glGetActiveAttrib6)
{
    (void)self;
    *ret = L(active("glGetActiveAttrib", a[0].i, a[1].i, gl_array(a[2].l, a[3].i), gl_array(a[4].l, a[5].i)));
    return true;
}
NAT(G_glGetActiveAttrib4) { (void)self; *ret = L(active("glGetActiveAttrib", a[0].i, a[1].i, gl_buffer(a[2].l), gl_buffer(a[3].l))); return true; }
NAT(G_glGetActiveUniform6)
{
    (void)self;
    *ret = L(active("glGetActiveUniform", a[0].i, a[1].i, gl_array(a[2].l, a[3].i), gl_array(a[4].l, a[5].i)));
    return true;
}
NAT(G_glGetActiveUniform4) { (void)self; *ret = L(active("glGetActiveUniform", a[0].i, a[1].i, gl_buffer(a[2].l), gl_buffer(a[3].l))); return true; }
static void active11(const char *fn, const jvalue *a)
{
    void (*f)(uint32_t, uint32_t, int32_t, int32_t *, int32_t *, uint32_t *, char *) = gl_fn(fn);
    if (f) f((uint32_t)a[0].i, (uint32_t)a[1].i, a[2].i, gl_array(a[3].l, a[4].i), gl_array(a[5].l, a[6].i), gl_array(a[7].l, a[8].i), gl_array(a[9].l, a[10].i));
}
NAT(G_glGetActiveAttrib11) { (void)self; (void)ret; active11("glGetActiveAttrib", a); return true; }
NAT(G_glGetActiveUniform11) { (void)self; (void)ret; active11("glGetActiveUniform", a); return true; }

NAT(G_glShaderSource)
{
    (void)self; (void)ret;
    void (*f)(uint32_t, int32_t, const char *const *, const int32_t *) = gl_fn("glShaderSource");
    const char *src = gl_str(a[1].l);
    if (f && src) f((uint32_t)a[0].i, 1, &src, NULL);
    return true;
}

static const gl_native k_gles_special[] = {
    { "glShaderSource", "(ILjava/lang/String;)V", G_glShaderSource },
    { "glGetString", "(I)Ljava/lang/String;", G_glGetString },
    { "glGetProgramInfoLog", "(I)Ljava/lang/String;", G_glGetProgramInfoLog },
    { "glGetShaderInfoLog", "(I)Ljava/lang/String;", G_glGetShaderInfoLog },
    { "glGetShaderSource", "(I)Ljava/lang/String;", G_glGetShaderSource },
    { "glGetActiveAttrib", "(II[II[II)Ljava/lang/String;", G_glGetActiveAttrib6 },
    { "glGetActiveAttrib", "(IILjava/nio/IntBuffer;Ljava/nio/IntBuffer;)Ljava/lang/String;", G_glGetActiveAttrib4 },
    { "glGetActiveUniform", "(II[II[II)Ljava/lang/String;", G_glGetActiveUniform6 },
    { "glGetActiveUniform", "(IILjava/nio/IntBuffer;Ljava/nio/IntBuffer;)Ljava/lang/String;", G_glGetActiveUniform4 },
    { "glGetActiveAttrib", "(III[II[II[II[BI)V", G_glGetActiveAttrib11 },
    { "glGetActiveUniform", "(III[II[II[II[BI)V", G_glGetActiveUniform11 },
    { NULL, NULL, NULL },
};

/* ================================================================== husk.Native */

void tl_log_note_suppressed(const char *sample);
/* Guest immersive fullscreen -> template SwiftUI status
 * bar. The overlay ViewRoot logs fullscreen: immersive=
 * on/off on every change; intercept it here (same line
 * is the device-log proof) and expose a poll getter. */
static atomic_int g_immersive_hidden;
int apkcontainer_immersive_hidden(void)
{
    return atomic_load(&g_immersive_hidden);
}
/* Guest requested orientation (Activity.
 * setRequestedOrientation -> Native.setOrientation);
 * cfg.set_orientation was NULL, so video landscape
 * requests did nothing. Template polls and applies. */
static atomic_int g_orientation_req = -1;
int apkcontainer_orientation_requested(void)
{
    return atomic_load(&g_orientation_req);
}
NAT(N_log)
{
    (void)self; (void)ret;
    static const char lv[] = "??VDIWEF";
    int p = a[0].i;
    /* w71: cut guest VERBOSE/DEBUG at the source, before string
     * conversion/formatting on the calling (often main) thread.
     * The Komi freeze flooded 2000+ suppressed debug lines while
     * swaps froze; counted + sampled, never formatted. */
    if (p == 2 || p == 3) {
        const char *tag = tl_jni_string(a[1].l);
        char sample[96];
        snprintf(sample, sizeof(sample), "%c/%s: (debug cut)",
                 lv[p], tag ? tag : "");
        tl_log_note_suppressed(sample);
        return true;
    }
    const char *msg = tl_jni_string(a[2].l);
    if (msg && strstr(msg, "fullscreen: immersive=on"))
        atomic_store(&g_immersive_hidden, 1);
    else if (msg && strstr(msg, "fullscreen: immersive=off"))
        atomic_store(&g_immersive_hidden, 0);
    tl_log_line("%c/%s: %s", p >= 0 && p < 8 ? lv[p] : '?', tl_jni_string(a[1].l) ? tl_jni_string(a[1].l) : "", msg ? msg : "");
    return true;
}
/* Assets: the app's APK first, then its splits and asset packs (a Play install keeps a game's data in an install-time asset pack). */
static const tl_zip_entry *asset_find(const char *n, const tl_zip **zout)
{
    /* "/lib/x.so": a file from the APK's root (openNonAssetFd), which asset names never start with */
    char path[1024]; if (n && n[0] == '/') snprintf(path, sizeof(path), "%s", n + 1); else snprintf(path, sizeof(path), "assets/%s", n ? n : "");
    for (int i = 0; i < 16; i++) {
        const tl_zip *z = tl_ld_apk_at(i);
        if (!z) { if (i == 0) continue; break; }
        const tl_zip_entry *e = tl_zip_find(z, path);
        if (e) { if (zout) *zout = z; return e; }
    }
    return NULL;
}
NAT(N_readAsset)
{
    (void)self;
    const tl_zip *z = NULL;
    const tl_zip_entry *e = asset_find(tl_jni_string(a[0].l), &z);
    if (!e) { *ret = L(NULL); return true; }
    const uint8_t *d; size_t len; bool owned; char err[160];
    if (!tl_zip_data(z, e, (size_t)1 << 30, &d, &len, &owned, err, sizeof(err))) { *ret = L(NULL); return true; }
    jobj *arr = tl_jni_new_prim_array('B', (uint32_t)len);
    arr->refs = 1u << 30;
    memcpy(arr->arr.data, d, len);
    if (owned) free((void *)d);
    *ret = L(arr);
    return true;
}
NAT(N_listAssets)
{
    (void)self;
    const char *dir = tl_jni_string(a[0].l);
    char prefix[1024]; snprintf(prefix, sizeof(prefix), "assets/%s%s", dir ? dir : "", dir && *dir ? "/" : "");
    size_t pl = strlen(prefix);
    char **names = NULL; int n = 0, cap = 0;
    for (int zi = 0; zi < 16; zi++) {
        const tl_zip *z = tl_ld_apk_at(zi);
        if (!z) { if (zi == 0) continue; break; }
        for (size_t i = 0; i < z->count; i++) {
            const char *en = z->entries[i].name;
            if (strncmp(en, prefix, pl)) continue;
            const char *rest = en + pl;
            if (!*rest) continue;
            size_t l = strcspn(rest, "/");
            bool dup = false;
            for (int k = 0; k < n && !dup; k++) dup = strlen(names[k]) == l && !strncmp(names[k], rest, l);
            if (dup) continue;
            if (n == cap) { cap = cap ? cap * 2 : 32; names = realloc(names, (size_t)cap * sizeof(*names)); }
            names[n++] = strndup(rest, l);
        }
    }
    jobj *arr = tl_jni_new_obj_array(tl_jni_class("java/lang/String"), (uint32_t)n);
    arr->cls = tl_jni_class("[Ljava/lang/String;");
    arr->refs = 1u << 30;
    for (int i = 0; i < n; i++) { arr->oarr.v[i] = jstr(names[i]); free(names[i]); }
    free(names);
    *ret = L(arr);
    return true;
}
/* An asset stored (not compressed) can be read straight out of its APK: a file descriptor and offset, as Android gives them. */
NAT(N_assetFd)
{
    (void)self;
    const tl_zip *z = NULL;
    const tl_zip_entry *e = asset_find(tl_jni_string(a[0].l), &z);
    if (!e || e->method != 0) { *ret = J(-1); return true; }
    const uint8_t *lh = z->map + e->local_offset;
    uint64_t data = e->local_offset + 30 + (lh[26] | lh[27] << 8) + (lh[28] | lh[29] << 8);
    int fd = z == tl_ld_apk_at(0) ? open(A.apk, O_RDONLY) : dup(z->fd);
    *ret = J(fd < 0 ? -1 : ((int64_t)fd << 40) | (int64_t)data);
    return true;
}
NAT(N_assetLength) { (void)self; const tl_zip_entry *e = asset_find(tl_jni_string(a[0].l), NULL); *ret = J(e ? (int64_t)e->usize : -1); return true; }
NAT(N_dataDir) { (void)self; (void)a; *ret = L(jstr(A.data)); return true; }
NAT(N_externalDir) { (void)self; (void)a; *ret = L(jstr(A.ext)); return true; }
NAT(N_packageName) { (void)self; (void)a; *ret = L(jstr(A.pkg)); return true; }
NAT(N_screenWidth) { (void)self; (void)a; *ret = I(A.cfg.width); return true; }
NAT(N_screenHeight) { (void)self; (void)a; *ret = I(A.cfg.height); return true; }
NAT(N_density) { (void)self; (void)a; *ret = F(A.cfg.density > 0 ? A.cfg.density : 3.0f); return true; }
NAT(N_requestRender) { (void)self; (void)a; (void)ret; atomic_store(&A.render_requested, true); return true; }
NAT(N_setContentView) { (void)self; (void)ret; A.content = a[0].l; return true; }
NAT(N_vibrate) { (void)self; (void)a; (void)ret; if (A.cfg.vibrate) A.cfg.vibrate((int)a[0].j); return true; }
NAT(N_openUrl) { (void)self; (void)ret; const char *u = tl_jni_string(a[0].l); tl_log_line("javaapp: open %s", u ? u : "?"); if (A.cfg.open_url && u) A.cfg.open_url(u); return true; }
NAT(N_exit) { (void)self; (void)a; (void)ret; tl_log_line("javaapp: the app finished"); atomic_store(&A.ended, true); return true; }
NAT(N_uptimeNanos) { (void)self; (void)a; struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); *ret = J((int64_t)t.tv_sec * 1000000000ll + t.tv_nsec); return true; }
static long in_now_ms(void)
{
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long)ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}
/* B4: input diagnostics are per-session. Called on javaapp start
 * and stop so a previous session's counters / last-poll timestamp
 * can neither fake nor hide a STALL in the next session
 * (last_poll=0 keeps the sincePollMs=-1 "never polled" semantics).
 * Retained across sessions: only the monotonic session id. */
static void in_diag_reset(const char *reason)
{
    unsigned long sess = atomic_fetch_add(&A.in_session, 1) + 1;
    atomic_store(&A.in_enq, 0); atomic_store(&A.in_drop, 0);
    atomic_store(&A.in_poll, 0); atomic_store(&A.in_drained, 0);
    atomic_store(&A.in_down, 0); atomic_store(&A.in_up, 0);
    atomic_store(&A.in_cancel, 0); atomic_store(&A.in_move, 0);
    atomic_store(&A.in_back, 0);
    atomic_store(&A.in_coalesced, 0); /* W43: was never reset */
    atomic_store(&A.in_last_poll_ms, 0);
    atomic_store(&A.in_last_enq_ms, 0);
    atomic_store(&A.in_qmax, 0);
    tl_log_line("input: session=%lu reset reason=%s"
                " (enq/poll/drained/drop/qmax/lastPoll cleared)",
                sess, reason);
}
NAT(N_pollInput)
{
    (void)self; (void)a;
    atomic_fetch_add(&A.in_poll, 1);
    atomic_store(&A.in_last_poll_ms, in_now_ms());
    pthread_mutex_lock(&A.q_lock);
    int n = A.qn / 4;
    if (!n) { pthread_mutex_unlock(&A.q_lock); *ret = L(NULL); return true; }
    atomic_fetch_add(&A.in_drained, (unsigned long)n);
    jobj *arr = tl_jni_new_prim_array('I', (uint32_t)(1 + A.qn));
    arr->refs = 1u << 30;
    int32_t *v = arr->arr.data;
    v[0] = n;
    memcpy(v + 1, A.q, (size_t)A.qn * 4);
    A.qn = 0;
    pthread_mutex_unlock(&A.q_lock);
    *ret = L(arr);
    return true;
}

/* ---- files in the APKs: 0 the app's, 1 the platform's resources, 2.. the app's splits */
static const tl_zip *apk_n(int n, const char **path)
{
    if (path) *path = NULL;
    if (n == 0) { if (path) *path = A.apk; return tl_ld_apk_at(0); }
    if (n == 1) {
        if (!A.fwres_tried) {
            A.fwres_tried = true;
            char err[160];
            if (A.fwres[0]) A.fwres_ok = tl_zip_open(&A.fwres_zip, A.fwres, err, sizeof(err));
            if (!A.fwres_ok) tl_log_line("javaapp: no platform resources (%s): %s", A.fwres[0] ? A.fwres : "none given", A.fwres[0] ? err : "-");
        }
        if (path) *path = A.fwres;
        return A.fwres_ok ? &A.fwres_zip : NULL;
    }
    return tl_ld_apk_at(n - 1);
}
const char *tl_ld_queued_split(int i);
void dvm_set_app_loader(jobj *loader);
NAT(N_setAppClassLoader) { (void)self; (void)ret; dvm_set_app_loader(a[0].l); return true; }
/* The NDK's ALooper for a Java Looper's thread: native code that asks for its UI thread's looper (ALooper_forThread) and watches
 * file descriptors on it (Unity 6, GameActivity-style code) has its callbacks run between that thread's messages */
NAT(N_looperPrepare) { (void)self; (void)a; (void)ret; void *(*prep)(int) = tl_bionic_find("ALooper_prepare"); if (prep) prep(0); return true; }
NAT(N_sessionEnded) { (void)self; (void)a; *ret = I(atomic_load(&A.ended) ? 1 : 0); return true; }
NAT(N_looperPoll)
{
    (void)self; (void)a;
    ret->j = 0;
    /* W42: cache the bionic symbol lookups -- this runs on
     * every MessageQueue.next() loop (W41 poll=13083) and
     * tl_bionic_find is a name search each time. A missing
     * symbol is retried until found (shim may load late). */
    static void *(*cur)(void);
    static int (*poll_all)(int, int *, int *, void **);
    if (!cur) cur = tl_bionic_find("ALooper_forThread");
    if (!poll_all) poll_all = tl_bionic_find("ALooper_pollAll");
    if (cur && poll_all && cur()) { poll_all(0, NULL, NULL, NULL); ret->z = true; }
    return true;
}
NAT(N_splitPaths)
{
    (void)self; (void)a;
    int n = 0;
    while (n < 16 && tl_ld_queued_split(n)) n++;
    jobj *arr = tl_jni_new_obj_array(tl_jni_class("java/lang/String"), (uint32_t)n);
    arr->cls = tl_jni_class("[Ljava/lang/String;");
    arr->refs = 1u << 30;
    for (int i = 0; i < n; i++) arr->oarr.v[i] = jstr(tl_ld_queued_split(i));
    *ret = L(arr);
    return true;
}
NAT(N_readApkFile)
{
    (void)self;
    const char *n = tl_jni_string(a[1].l);
    const tl_zip *z = apk_n(a[0].i, NULL);
    const tl_zip_entry *e = z && n ? tl_zip_find(z, n) : NULL;
    if (!e) { *ret = L(NULL); return true; }
    const uint8_t *d; size_t len; bool owned; char err[160];
    if (!tl_zip_data(z, e, (size_t)1 << 30, &d, &len, &owned, err, sizeof(err))) { *ret = L(NULL); return true; }
    jobj *arr = tl_jni_new_prim_array('B', (uint32_t)len);
    arr->refs = 1u << 30;
    memcpy(arr->arr.data, d, len);
    if (owned) free((void *)d);
    *ret = L(arr);
    return true;
}
NAT(N_apkFileFd)
{
    (void)self;
    const char *n = tl_jni_string(a[1].l), *path;
    const tl_zip *z = apk_n(a[0].i, &path);
    const tl_zip_entry *e = z && n ? tl_zip_find(z, n) : NULL;
    if (!e || e->method != 0) { *ret = J(-1); return true; }
    const uint8_t *lh = z->map + e->local_offset;
    uint64_t data = e->local_offset + 30 + (lh[26] | lh[27] << 8) + (lh[28] | lh[29] << 8);
    int fd = path && path[0] ? open(path, O_RDONLY) : dup(z->fd);
    *ret = J(fd < 0 ? -1 : ((int64_t)fd << 40) | (int64_t)data);
    return true;
}
NAT(N_apkFileLength)
{
    (void)self;
    const char *n = tl_jni_string(a[1].l);
    const tl_zip *z = apk_n(a[0].i, NULL);
    const tl_zip_entry *e = z && n ? tl_zip_find(z, n) : NULL;
    *ret = J(e ? (int64_t)e->usize : -1);
    return true;
}
NAT(N_apkPath) { (void)self; (void)a; *ret = L(jstr(A.apk)); return true; }

/* ---- the host keyboard, clipboard, share sheet, orientation, insets */
/* W49 pump proof: pushes (iOS side) vs polls (guest main
 * looper deliverPending). Phase 7 rides the input queue,
 * which MessageQueue.next() drains at least every 4ms on
 * the main looper even when idle (2 FPS keyboard-idle is
 * overlay sampling, not a stalled pump). */
static atomic_ulong ime_push_count, ime_poll_count;
static void text_push(const char *kind, const char *utf8)
{
    pthread_mutex_lock(&A.t_lock);
    if (A.ntext == A.ctext) { A.ctext = A.ctext ? A.ctext * 2 : 16; A.text = realloc(A.text, (size_t)A.ctext * sizeof(*A.text)); }
    size_t l = strlen(kind) + (utf8 ? strlen(utf8) : 0) + 1;
    char *e = malloc(l);
    snprintf(e, l, "%s%s", kind, utf8 ? utf8 : "");
    A.text[A.ntext++] = e;
    pthread_mutex_unlock(&A.t_lock);
    unsigned long push = atomic_fetch_add(&ime_push_count, 1) + 1;
    if (push <= 3 || push % 10 == 0)
        tl_log_line("ime-native: push=%lu kind=%c len=%zu poll=%lu",
                    push, kind[0], utf8 ? strlen(utf8) : 0,
                    atomic_load(&ime_poll_count));
    tl_javaapp_touch(7, 0, 0, 0);
}
void tl_javaapp_text(const char *utf8) { if (utf8 && *utf8) text_push("t", utf8); }
void tl_javaapp_text_composing(const char *utf8) { text_push("c", utf8 ? utf8 : ""); }
void tl_javaapp_text_delete(void) { text_push("d", NULL); }
void tl_javaapp_text_action(void) { text_push("e", NULL); }
void tl_javaapp_keyboard_closed(void) { text_push("h", NULL); }
void tl_javaapp_documents_picked(const char *const *paths, int n)
{
    for (int i = 0; i < n; i++) if (paths[i] && *paths[i]) text_push("f", paths[i]);
    text_push("F", NULL);
}
void tl_javaapp_set_insets(int l, int t, int r, int b, int ime)
{
    A.insets[0] = l; A.insets[1] = t; A.insets[2] = r; A.insets[3] = b; A.insets[4] = ime;
    tl_javaapp_touch(8, 0, 0, 0);
}
NAT(N_pollText)
{
    (void)self; (void)a;
    pthread_mutex_lock(&A.t_lock);
    int n = A.ntext;
    if (!n) { pthread_mutex_unlock(&A.t_lock); *ret = L(NULL); return true; }
    atomic_fetch_add(&ime_poll_count, 1);
    jobj *arr = tl_jni_new_obj_array(tl_jni_class("java/lang/String"), (uint32_t)n);
    arr->cls = tl_jni_class("[Ljava/lang/String;");
    arr->refs = 1u << 30;
    for (int i = 0; i < n; i++) { arr->oarr.v[i] = jstr(A.text[i]); free(A.text[i]); }
    A.ntext = 0;
    pthread_mutex_unlock(&A.t_lock);
    *ret = L(arr);
    return true;
}
NAT(N_showKeyboard) { (void)self; (void)ret; if (A.cfg.show_keyboard) A.cfg.show_keyboard(a[0].i != 0, a[1].i, a[2].i); else tl_log_line("javaapp: the app asked for the keyboard (%s)", a[0].i ? "show" : "hide"); return true; }
NAT(N_setClipboard) { (void)self; (void)ret; const char *t = tl_jni_string(a[0].l); if (A.cfg.set_clipboard) A.cfg.set_clipboard(t ? t : ""); return true; }
NAT(N_getClipboard)
{
    (void)self; (void)a;
    char *t = A.cfg.get_clipboard ? A.cfg.get_clipboard() : NULL;
    *ret = L(t ? jstr(t) : NULL);
    free(t);
    return true;
}
NAT(N_share) { (void)self; (void)ret; const char *t = tl_jni_string(a[0].l); tl_log_line("javaapp: share %.80s", t ? t : ""); if (A.cfg.share && t) A.cfg.share(t); return true; }
NAT(N_pickDocuments)
{
    (void)self; (void)ret;
    const char *t = tl_jni_string(a[0].l);
    tl_log_line("javaapp: file picker for %s%s", t ? t : "*/*", a[1].i ? " (several)" : "");
    if (A.cfg.pick_documents) A.cfg.pick_documents(t ? t : "*/*", a[1].i != 0);
    else tl_javaapp_documents_picked(NULL, 0);     /* no picker here (host tests): the user backed out */
    return true;
}
NAT(N_setOrientation) { (void)self; (void)ret;
    atomic_store(&g_orientation_req, a[0].i);
    tl_log_line("orientation: requested=%d src=0a894934", a[0].i);
    if (A.cfg.set_orientation) A.cfg.set_orientation(a[0].i);
    return true; }
NAT(N_nightMode) { (void)self; (void)a; jvalue v; v.j = A.cfg.night_mode ? 1 : 0; *ret = v; return true; }
/* 24-hour time as the phone's region and Settings > General > Date & Time choose it: the locale's hour pattern ("j") has no am/pm */
NAT(N_is24Hour)
{
    (void)self; (void)a;
    bool h24 = true;
    CFLocaleRef loc = CFLocaleCopyCurrent();
    CFStringRef f = loc ? CFDateFormatterCreateDateFormatFromTemplate(NULL, CFSTR("j"), 0, loc) : NULL;
    if (f) { h24 = CFStringFind(f, CFSTR("a"), 0).location == kCFNotFound; CFRelease(f); }
    if (loc) CFRelease(loc);
    jvalue v; v.j = h24; *ret = v;
    return true;
}
NAT(N_insets)
{
    (void)self; (void)a;
    jobj *arr = tl_jni_new_prim_array('I', 5);
    arr->refs = 1u << 30;
    memcpy(arr->arr.data, A.insets, sizeof(A.insets));
    *ret = L(arr);
    return true;
}

static void *gl_main(void *arg);
NAT(N_startGL)
{
    void tl_thread_altstack(void); tl_thread_altstack();
    (void)self; (void)ret;
    if (A.gl_started) return true;
    A.gl_version = a[2].i; A.gl_view = a[0].l;
    A.gl_started = true;
    /* the render thread picks it up; released after the version and view, so it never sees the renderer without them */
    __atomic_store_n(&A.gl_renderer, a[1].l, __ATOMIC_RELEASE);
    return true;
}

static const struct { const char *name, *sig; dvm_native_fn fn; } k_native[] = {
    { "log", "(ILjava/lang/String;Ljava/lang/String;)V", N_log },
    { "readAsset", "(Ljava/lang/String;)[B", N_readAsset },
    { "listAssets", "(Ljava/lang/String;)[Ljava/lang/String;", N_listAssets },
    { "assetFd", "(Ljava/lang/String;)J", N_assetFd },
    { "assetLength", "(Ljava/lang/String;)J", N_assetLength },
    { "dataDir", "()Ljava/lang/String;", N_dataDir },
    { "externalDir", "()Ljava/lang/String;", N_externalDir },
    { "packageName", "()Ljava/lang/String;", N_packageName },
    { "screenWidth", "()I", N_screenWidth },
    { "screenHeight", "()I", N_screenHeight },
    { "density", "()F", N_density },
    { "startGL", "(Ljava/lang/Object;Ljava/lang/Object;I)V", N_startGL },
    { "requestRender", "()V", N_requestRender },
    { "setContentView", "(Ljava/lang/Object;)V", N_setContentView },
    { "pollInput", "()[I", N_pollInput },
    { "vibrate", "(J)V", N_vibrate },
    { "openUrl", "(Ljava/lang/String;)V", N_openUrl },
    { "exit", "()V", N_exit },
    { "uptimeNanos", "()J", N_uptimeNanos },
    { "readApkFile", "(ILjava/lang/String;)[B", N_readApkFile },
    { "splitPaths", "()[Ljava/lang/String;", N_splitPaths },
    { "nativeLooperPrepare", "()V", N_looperPrepare },
    { "nativeLooperPoll", "()Z", N_looperPoll },
    { "sessionEnded", "()Z", N_sessionEnded },
    { "setAppClassLoader", "(Ljava/lang/ClassLoader;)V", N_setAppClassLoader },
    { "apkFileFd", "(ILjava/lang/String;)J", N_apkFileFd },
    { "apkFileLength", "(ILjava/lang/String;)J", N_apkFileLength },
    { "apkPath", "()Ljava/lang/String;", N_apkPath },
    { "pollText", "()[Ljava/lang/String;", N_pollText },
    { "showKeyboard", "(ZII)V", N_showKeyboard },
    { "setClipboard", "(Ljava/lang/String;)V", N_setClipboard },
    { "getClipboard", "()Ljava/lang/String;", N_getClipboard },
    { "share", "(Ljava/lang/String;)V", N_share },
    { "pickDocuments", "(Ljava/lang/String;Z)V", N_pickDocuments },
    { "setOrientation", "(I)V", N_setOrientation },
    { "insets", "()[I", N_insets },
    { "nightMode", "()Z", N_nightMode },
    { "is24Hour", "()Z", N_is24Hour },
    { NULL, NULL, NULL },
};

static dvm_native_fn egl_native_lookup(const char *name, const char *sig);
dvm_native_fn dvm_android_native(const char *cls, const char *name, const char *sig);
dvm_native_fn tl_gfx_native(const char *name, const char *sig);
dvm_native_fn tl_gpu_count_native(const char *name, const char *sig);
dvm_native_fn tl_audio_native(const char *name, const char *sig);
dvm_native_fn tl_sensors_native(const char *name, const char *sig);
dvm_native_fn tl_perm_native(const char *name, const char *sig);
dvm_native_fn tl_bt_native(const char *name, const char *sig);
dvm_native_fn tl_contacts_native(const char *name, const char *sig);
dvm_native_fn tl_full_native(const char *name, const char *sig);
dvm_native_fn tl_privilege_native(const char *name, const char *sig);
dvm_native_fn tl_sqlite_native(const char *name, const char *sig);
dvm_native_fn tl_media_native(const char *name, const char *sig);
dvm_native_fn tl_web_native(const char *name, const char *sig);
bool tl_web_any_visible(void);
int tl_vsync120_enabled(void); /* W39 husk-tl-jni-loop.c */
int tl_frame_cap(void);
/* W41: Java Choreographer overlay queries the 120 experiment
 * toggle once at class load; the core dex Choreographer had a
 * fixed 16_666_667ns interval the W39 native-only change never
 * reached (W40 log vsync120=1, choreoPosted=0, peak 56). */
NAT(N_huskVsync120)
{
    (void)self; (void)a;
    ret->j = 0; ret->z = tl_vsync120_enabled() != 0;
    return true;
}
NAT(N_huskFrameCap)
{
    (void)self; (void)a;
    ret->j = 0; ret->i = tl_frame_cap();
    return true;
}
dvm_native_fn dvm_android_native(const char *cls, const char *name, const char *sig)
{
    if (!strcmp(cls, "android/view/Choreographer") &&
        !strcmp(name, "huskVsync120") && !strcmp(sig, "()Z"))
        return N_huskVsync120;
    if (!strcmp(cls, "android/view/Choreographer") &&
        !strcmp(name, "huskFrameCap") && !strcmp(sig, "()I"))
        return N_huskFrameCap;
    if (!strcmp(cls, "husk/Sqlite")) return tl_sqlite_native(name, sig);
    if (!strcmp(cls, "husk/MediaCodecNative")) return tl_media_native(name, sig);
    if (!strcmp(cls, "husk/Web")) return tl_web_native(name, sig);
    if (!strcmp(cls, "husk/Sensors")) return tl_sensors_native(name, sig);
    if (!strcmp(cls, "husk/Permissions")) return tl_perm_native(name, sig);
    if (!strcmp(cls, "husk/Bluetooth")) return tl_bt_native(name, sig);
    if (!strcmp(cls, "husk/Contacts")) return tl_contacts_native(name, sig);
    if (!strcmp(cls, "husk/Full")) return tl_full_native(name, sig);
    if (!strcmp(cls, "husk/Privilege")) return tl_privilege_native(name, sig);
    if (!strcmp(cls, "husk/Gfx")) return tl_gfx_native(name, sig);
    if (!strcmp(cls, "husk/GpuCount")) return tl_gpu_count_native(name, sig);
    if (!strcmp(cls, "husk/Audio")) return tl_audio_native(name, sig);
    if (!strcmp(cls, "husk/EGLNative")) {
        return egl_native_lookup(name, sig);
    }
    if (!strcmp(cls, "husk/Native")) {
        for (int i = 0; k_native[i].name; i++) if (!strcmp(k_native[i].name, name) && !strcmp(k_native[i].sig, sig)) return k_native[i].fn;
    } else if (!strcmp(cls, "android/opengl/GLES20")) {
        for (int i = 0; k_gles_special[i].name; i++) if (!strcmp(k_gles_special[i].name, name) && !strcmp(k_gles_special[i].sig, sig)) return k_gles_special[i].fn;
        for (int i = 0; k_gles20[i].name; i++) if (!strcmp(k_gles20[i].name, name) && !strcmp(k_gles20[i].sig, sig)) return k_gles20[i].fn;
    } else if (!strncmp(cls, "android/opengl/GLES3", 20) || !strncmp(cls, "android/opengl/GLES1", 20)) {
        const char *v = cls + 19;
        const gl_native *t = !strcmp(v, "30") ? k_gles30 : !strcmp(v, "31") ? k_gles31 : !strcmp(v, "32") ? k_gles32 : !strcmp(v, "10") ? k_gles10
                           : !strcmp(v, "10Ext") ? k_gles10ext : !strcmp(v, "11") ? k_gles11 : !strcmp(v, "11Ext") ? k_gles11ext : NULL;
        for (int i = 0; t && t[i].name; i++) if (!strcmp(t[i].name, name) && !strcmp(t[i].sig, sig)) return t[i].fn;
    }
    return NULL;
}

/* ================================================================== the GL thread */

typedef void *EGLDisplay, *EGLSurface, *EGLContext, *EGLConfig;
typedef int32_t EGLint;
#define EGL_NONE 0x3038

static int64_t now_ns(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return (int64_t)ts.tv_sec * 1000000000ll + ts.tv_nsec; }

/* W33 GL 线程阶段面包屑：看门狗 trigger 行与里程碑行据此
 * 定位卡点（0 idle,1 upload,2 replay,3 swap,4 draw,5 app）。
 * 原子写（GL 线程）/原子读（看门狗），不加锁。 */
static atomic_int gl_stage;
static atomic_long gl_stage_since_ms;
static atomic_ulong gl_swaps;
/* W34 GL 心跳/取帧面包屑：循环每轮（含 paused）更新心跳，
 * 看门狗据 loop_age 判定 GL 线程是否还活着/卡在哪一轮；
 * take_attempts/hits 区分「没调 take」与「调了取不到」。 */
static atomic_ulong gl_loop_count;
static atomic_long gl_loop_last_ms;
static atomic_bool gl_alive;
static atomic_ulong gl_take_attempts, gl_take_hits;
static void gl_heartbeat(void)
{
    atomic_fetch_add(&gl_loop_count, 1);
    atomic_store(&gl_loop_last_ms, in_now_ms());
}
static void gl_stage_set(int stage)
{
    atomic_store(&gl_stage, stage);
    atomic_store(&gl_stage_since_ms, in_now_ms());
}
void tl_gl_stage_snapshot(int *stage, unsigned long *age_ms,
                          unsigned long *swaps)
{
    long since = atomic_load(&gl_stage_since_ms);
    long now = in_now_ms();
    if (stage) *stage = atomic_load(&gl_stage);
    if (age_ms) *age_ms = since && now > since
                              ? (unsigned long)(now - since) : 0;
    if (swaps) *swaps = atomic_load(&gl_swaps);
}
void tl_gl_diag_snapshot(tl_gl_diag *out)
{
    if (!out) return;
    long now = in_now_ms();
    long since = atomic_load(&gl_stage_since_ms);
    long loop_last = atomic_load(&gl_loop_last_ms);
    long last_poll = atomic_load(&A.in_last_poll_ms);
    out->stage = atomic_load(&gl_stage);
    out->stage_age_ms = since && now > since
                            ? (unsigned long)(now - since) : 0;
    out->swaps = atomic_load(&gl_swaps);
    out->loop_count = atomic_load(&gl_loop_count);
    out->loop_age_ms = loop_last && now > loop_last
                           ? (unsigned long)(now - loop_last) : 0;
    out->take_attempts = atomic_load(&gl_take_attempts);
    out->take_hits = atomic_load(&gl_take_hits);
    out->alive = atomic_load(&gl_alive) ? 1 : 0;
    out->paused = atomic_load(&A.paused) ? 1 : 0;
    out->ended = atomic_load(&A.ended) ? 1 : 0;
    out->input_poll = atomic_load(&A.in_poll);
    out->input_poll_age_ms = last_poll && now > last_poll
                                 ? (unsigned long)(now - last_poll) : 0;
    out->input_enq = atomic_load(&A.in_enq);
}

static void log_pending(const char *where)
{
    char buf[600];
    if (tl_dvm_describe_pending(buf, sizeof(buf))) tl_log_line("javaapp: %s threw %s", where, buf);
    tl_jni_clear();
}

/* ---- the view system's frame, drawn over whatever the app's GL drew (its own context, so the app's GL state is never touched) */

bool tl_ui_frame_take(const uint8_t **px, int *w, int *h, bool *any,
                      int *band_y0, int *band_y1, uint64_t *seq);
void tl_ui_frame_done(void);
bool tl_ui_has_frame(void);

typedef struct {
    uint32_t prog, tex, vbo;
    int tw, th;
} overlay;

static uint32_t ov_shader(uint32_t kind, const char *src)
{
    uint32_t (*create)(uint32_t) = gl_fn("glCreateShader");
    void (*source)(uint32_t, int32_t, const char *const *, const int32_t *) = gl_fn("glShaderSource");
    void (*compile)(uint32_t) = gl_fn("glCompileShader");
    uint32_t sh = create(kind);
    source(sh, 1, &src, NULL);
    compile(sh);
    return sh;
}

static void ov_init_flip(overlay *o, bool bottom_up)
{
    static const char *vs_top = "attribute vec2 p; varying vec2 t; void main() { t = vec2((p.x + 1.0) * 0.5, (1.0 - p.y) * 0.5); gl_Position = vec4(p, 0.0, 1.0); }";
    static const char *vs_bottom = "attribute vec2 p; varying vec2 t; void main() { t = vec2((p.x + 1.0) * 0.5, (1.0 + p.y) * 0.5); gl_Position = vec4(p, 0.0, 1.0); }";
    const char *vs = bottom_up ? vs_bottom : vs_top;
    static const char *fs = "precision mediump float; uniform sampler2D s; varying vec2 t; void main() { gl_FragColor = texture2D(s, t); }";
    uint32_t (*createProgram)(void) = gl_fn("glCreateProgram");
    void (*attach)(uint32_t, uint32_t) = gl_fn("glAttachShader");
    void (*bindAttrib)(uint32_t, uint32_t, const char *) = gl_fn("glBindAttribLocation");
    void (*link)(uint32_t) = gl_fn("glLinkProgram");
    void (*genTex)(int32_t, uint32_t *) = gl_fn("glGenTextures");
    void (*genBuf)(int32_t, uint32_t *) = gl_fn("glGenBuffers");
    void (*bindBuf)(uint32_t, uint32_t) = gl_fn("glBindBuffer");
    void (*bufData)(uint32_t, intptr_t, const void *, uint32_t) = gl_fn("glBufferData");
    o->prog = createProgram();
    attach(o->prog, ov_shader(0x8B31, vs));
    attach(o->prog, ov_shader(0x8B30, fs));
    bindAttrib(o->prog, 0, "p");
    link(o->prog);
    genTex(1, &o->tex);
    static const float quad[] = { -1, -1, 1, -1, -1, 1, 1, 1 };
    genBuf(1, &o->vbo);
    bindBuf(0x8892, o->vbo);
    bufData(0x8892, sizeof(quad), quad, 0x88E4);
}
static void ov_init(overlay *o) { ov_init_flip(o, false); }

static void ov_upload(overlay *o, const uint8_t *px, int w, int h)
{
    void (*bindTex)(uint32_t, uint32_t) = gl_fn("glBindTexture");
    void (*texParam)(uint32_t, uint32_t, int32_t) = gl_fn("glTexParameteri");
    void (*texImage)(uint32_t, int32_t, int32_t, int32_t, int32_t, int32_t, uint32_t, uint32_t, const void *) = gl_fn("glTexImage2D");
    void (*texSub)(uint32_t, int32_t, int32_t, int32_t, int32_t, int32_t, uint32_t, uint32_t, const void *) = gl_fn("glTexSubImage2D");
    void (*activeTex)(uint32_t) = gl_fn("glActiveTexture");
    void (*pixelStore)(uint32_t, int32_t) = gl_fn("glPixelStorei");
    activeTex(0x84C0);
    bindTex(0x0DE1, o->tex);
    pixelStore(0x0CF5, 4);
    if (o->tw != w || o->th != h) {
        texParam(0x0DE1, 0x2801, 0x2601); texParam(0x0DE1, 0x2800, 0x2601);
        texParam(0x0DE1, 0x2802, 0x812F); texParam(0x0DE1, 0x2803, 0x812F);
        texImage(0x0DE1, 0, 0x1908, w, h, 0, 0x1908, 0x1401, px);
        o->tw = w; o->th = h;
    } else texSub(0x0DE1, 0, 0, 0, w, h, 0x1908, 0x1401, px);
}

/* W18: upload only the changed row band [y0, y1) of the view frame.
 * Memory row i is texture row i (the full upload puts row 0 at t=0 and
 * the shader flips), so the band goes in at yoffset y0 from px + y0 rows.
 * A texture that is not this size yet (first frame, resize, or the frame
 * was cleared) always gets the whole frame; an empty band uploads
 * nothing and the texture already shows this frame. */
static void ov_upload_band(overlay *o, const uint8_t *px, int w, int h,
                           int y0, int y1)
{
    if (o->tw != w || o->th != h) { ov_upload(o, px, w, h); return; }
    if (y0 < 0) y0 = 0;
    if (y1 > h) y1 = h;
    if (y1 <= y0) return;
    void (*bindTex)(uint32_t, uint32_t) = gl_fn("glBindTexture");
    void (*texSub)(uint32_t, int32_t, int32_t, int32_t, int32_t, int32_t, uint32_t, uint32_t, const void *) = gl_fn("glTexSubImage2D");
    void (*activeTex)(uint32_t) = gl_fn("glActiveTexture");
    void (*pixelStore)(uint32_t, int32_t) = gl_fn("glPixelStorei");
    activeTex(0x84C0);
    bindTex(0x0DE1, o->tex);
    pixelStore(0x0CF5, 4);
    texSub(0x0DE1, 0, 0, y0, w, y1 - y0, 0x1908, 0x1401,
           px + (size_t)y0 * (size_t)w * 4);
}

static void ov_draw(overlay *o, int vw, int vh)
{
    void (*viewport)(int32_t, int32_t, int32_t, int32_t) = gl_fn("glViewport");
    void (*useProgram)(uint32_t) = gl_fn("glUseProgram");
    void (*enable)(uint32_t) = gl_fn("glEnable");
    void (*disable)(uint32_t) = gl_fn("glDisable");
    void (*blendFunc)(uint32_t, uint32_t) = gl_fn("glBlendFunc");
    void (*bindTex)(uint32_t, uint32_t) = gl_fn("glBindTexture");
    void (*bindBuf)(uint32_t, uint32_t) = gl_fn("glBindBuffer");
    void (*attrPtr)(uint32_t, int32_t, uint32_t, uint8_t, int32_t, const void *) = gl_fn("glVertexAttribPointer");
    void (*enableAttr)(uint32_t) = gl_fn("glEnableVertexAttribArray");
    void (*draw)(uint32_t, int32_t, int32_t) = gl_fn("glDrawArrays");
    void (*activeTex)(uint32_t) = gl_fn("glActiveTexture");
    if (!o->tw) return;
    viewport(0, 0, vw, vh);
    disable(0x0B71); disable(0x0B44); disable(0x0C11); disable(0x0B90);    /* depth, cull, scissor, stencil */
    enable(0x0BE2);
    blendFunc(1, 0x0303);                                                  /* premultiplied: ONE, ONE_MINUS_SRC_ALPHA */
    useProgram(o->prog);
    activeTex(0x84C0);
    bindTex(0x0DE1, o->tex);
    bindBuf(0x8892, o->vbo);
    attrPtr(0, 2, 0x1406, 0, 0, NULL);
    enableAttr(0);
    draw(0x0005, 0, 4);
}


/* ---- W22 路线 A：GPU 图层合成器（GL 线程，ui context） ----
 * Java 侧把帧拆成有序基础段+图层条目（gpu-comp.h）；这里只上传
 * 变化的段带/图层纹理，按条目顺序画 quad（预乘混合、矩形 scissor、
 * alpha uniform）。未变图层纹理常驻，滚动只改 quad 位置。
 * GL 错误时用 staging 把本帧 CPU 重构进基础纹理并永久回退。 */
#include "gpu-comp.h"
#include "skia-bridge-weak.h" /* W28 Ganesh 上屏（弱符号） */

typedef struct { int64_t node; uint32_t tex; int w, h, gen; } gpu_tex_entry;
static struct {
    uint32_t prog, vbo;
    int loc_rect, loc_alpha;
    bool ready;
    uint32_t seg_tex[GPU_COMP_MAX_SEGMENTS];
    int seg_tw[GPU_COMP_MAX_SEGMENTS], seg_th[GPU_COMP_MAX_SEGMENTS];
    uint64_t seg_version[GPU_COMP_MAX_SEGMENTS];
    int seg_dirty_y0[GPU_COMP_MAX_SEGMENTS], seg_dirty_y1[GPU_COMP_MAX_SEGMENTS];
    bool seg_has[GPU_COMP_MAX_SEGMENTS];
    gpu_tex_entry *entries;
    int n_entries, cap_entries;
    gpu_comp_frame last;
    bool has_last;
    /* 基础纹理 ov 与 Java 侧 S.px 已分叉（GL 错误重构帧上传进了
     * ov）：下一 CPU 帧必须整帧上传，不能只传与旧 S.px 的变化带，
     * 否则重构帧的行会永久残留。 */
    bool ov_stale;
    int evict_retained; /* 上次排空时因上一帧在用而保留的通知数 */
    uint8_t *recon;
    int recon_w, recon_h;
    uint64_t stat_frames, stat_upload_bytes;
    int64_t stat_upload_ns;
} GC2;

static uint32_t gpu_gl_error(void)
{
    uint32_t (*getError)(void) = gl_fn("glGetError");
    return getError ? getError() : 0;
}

static bool gpu_gl_init(void)
{
    if (!tl_gpu_comp_enabled()) return false;
    static const char *vs =
        "attribute vec2 p; uniform vec4 rect; varying vec2 t;"
        "void main() { t = p; gl_Position = vec4(rect.xy + p * rect.zw, 0.0, 1.0); }";
    static const char *fs =
        "precision mediump float; uniform sampler2D s; uniform float alpha;"
        "varying vec2 t; void main() { gl_FragColor = texture2D(s, t) * alpha; }";
    uint32_t (*createProgram)(void) = gl_fn("glCreateProgram");
    void (*attach)(uint32_t, uint32_t) = gl_fn("glAttachShader");
    void (*bindAttrib)(uint32_t, uint32_t, const char *) = gl_fn("glBindAttribLocation");
    void (*link)(uint32_t) = gl_fn("glLinkProgram");
    void (*getProgramiv)(uint32_t, uint32_t, int32_t *) = gl_fn("glGetProgramiv");
    int (*getUniform)(uint32_t, const char *) = gl_fn("glGetUniformLocation");
    void (*genBuf)(int32_t, uint32_t *) = gl_fn("glGenBuffers");
    void (*bindBuf)(uint32_t, uint32_t) = gl_fn("glBindBuffer");
    void (*bufData)(uint32_t, intptr_t, const void *, uint32_t) = gl_fn("glBufferData");
    if (!createProgram || !getProgramiv || !getUniform) {
        tl_gpu_comp_gl_failed("gl entry points missing");
        return false;
    }
    (void)gpu_gl_error();
    GC2.prog = createProgram();
    attach(GC2.prog, ov_shader(0x8B31, vs));
    attach(GC2.prog, ov_shader(0x8B30, fs));
    bindAttrib(GC2.prog, 0, "p");
    link(GC2.prog);
    int32_t linked = 0;
    getProgramiv(GC2.prog, 0x8B82, &linked); /* GL_LINK_STATUS */
    GC2.loc_rect = getUniform(GC2.prog, "rect");
    GC2.loc_alpha = getUniform(GC2.prog, "alpha");
    static const float quad[] = { 0, 0, 1, 0, 0, 1, 1, 1 };
    genBuf(1, &GC2.vbo);
    bindBuf(0x8892, GC2.vbo);
    bufData(0x8892, sizeof(quad), quad, 0x88E4);
    uint32_t err = gpu_gl_error();
    if (!linked || GC2.loc_rect < 0 || GC2.loc_alpha < 0 || err) {
        char why[64];
        snprintf(why, sizeof(why), "program link=%d err=0x%x", linked, err);
        tl_gpu_comp_gl_failed(why);
        return false;
    }
    GC2.ready = true;
    tl_gpu_comp_set_gl_ready(true);
    return true;
}

static gpu_tex_entry *gpu_tex_find(int64_t node)
{
    for (int i = 0; i < GC2.n_entries; i++)
        if (GC2.entries[i].node == node) return &GC2.entries[i];
    return NULL;
}

static void gpu_tex_evict(int64_t node)
{
    for (int i = 0; i < GC2.n_entries; i++) {
        if (GC2.entries[i].node != node) continue;
        void (*delTex)(int32_t, const uint32_t *) = gl_fn("glDeleteTextures");
        if (delTex && GC2.entries[i].tex) delTex(1, &GC2.entries[i].tex);
        GC2.entries[i] = GC2.entries[--GC2.n_entries];
        return;
    }
}

/* 排空淘汰队列并删除纹理（调用时 ui context 必须 current）。
 * 通知永不丢弃（动态队列）；这里再防误删：
 * - 节点已重新注册（纹理还要用，含本帧/命中帧）：丢弃通知，
 *   删除义务转给下一次淘汰；
 * - 节点还在上一 GPU 帧里（app GL 重画要用）：保留通知放回
 *   队列，has_last 失效后的下一轮排空再删；
 * - 其余立即 glDeleteTextures，64MB 预算在 GL 侧真实成立。
 * 返回保留数。无 GPU 帧上传/回退 CPU 后同样调用，不泄漏累积。 */
static int gpu_gl_drain_evictions(void)
{
    int initial = tl_gpu_comp_evict_pending_count();
    int processed = 0, retained = 0;
    while (processed < initial) {
        int64_t nodes[128];
        int want = initial - processed;
        if (want > 128) want = 128;
        int n = tl_gpu_comp_take_evictions(nodes, want);
        if (n <= 0) break;
        processed += n;
        int64_t keep[128];
        int nkeep = 0;
        for (int i = 0; i < n; i++) {
            int64_t node = nodes[i];
            if (tl_gpu_comp_node_registered(node)) continue;
            bool in_last = false;
            if (GC2.has_last) {
                for (int j = 0; j < GC2.last.n_items; j++)
                    if (GC2.last.items[j].type == GPU_ITEM_LAYER &&
                        GC2.last.items[j].node_id == node)
                        in_last = true;
            }
            if (in_last) { keep[nkeep++] = node; continue; }
            gpu_tex_evict(node);
        }
        if (nkeep > 0) {
            tl_gpu_comp_requeue_evictions(keep, nkeep);
            retained += nkeep;
        }
    }
    GC2.evict_retained = retained;
    return retained;
}

static void gpu_tex_params(void)
{
    void (*texParam)(uint32_t, uint32_t, int32_t) = gl_fn("glTexParameteri");
    texParam(0x0DE1, 0x2801, 0x2601); /* MIN_FILTER LINEAR */
    texParam(0x0DE1, 0x2800, 0x2601); /* MAG_FILTER LINEAR */
    texParam(0x0DE1, 0x2802, 0x812F); /* WRAP_S CLAMP_TO_EDGE */
    texParam(0x0DE1, 0x2803, 0x812F); /* WRAP_T CLAMP_TO_EDGE */
}

/* 上传变化段带与变化图层；staging 保留到绘制成功（GL 错误重构用）。 */
static bool gpu_gl_upload_frame(gpu_comp_frame *f)
{
    int64_t t0 = now_ns();
    void (*bindTex)(uint32_t, uint32_t) = gl_fn("glBindTexture");
    void (*texImage)(uint32_t, int32_t, int32_t, int32_t, int32_t, int32_t, uint32_t, uint32_t, const void *) = gl_fn("glTexImage2D");
    void (*texSub)(uint32_t, int32_t, int32_t, int32_t, int32_t, int32_t, uint32_t, uint32_t, const void *) = gl_fn("glTexSubImage2D");
    void (*activeTex)(uint32_t) = gl_fn("glActiveTexture");
    void (*pixelStore)(uint32_t, int32_t) = gl_fn("glPixelStorei");
    void (*genTex)(int32_t, uint32_t *) = gl_fn("glGenTextures");
    (void)gpu_gl_error();
    /* 先删被淘汰纹理再上传新图层：GL 侧峰值不超预算+段纹理。
     * 本帧图层都已注册，排空不会误删帧内纹理。 */
    gpu_gl_drain_evictions();
    activeTex(0x84C0);
    pixelStore(0x0CF5, 4);
    uint64_t uploaded = 0;
    for (int i = 0; i < f->n_items; i++) {
        gpu_comp_item *it = &f->items[i];
        if (it->type == GPU_ITEM_SEGMENT) {
            int idx = it->seg_index;
            if (idx < 0 || idx >= GPU_COMP_MAX_SEGMENTS || !it->seg_px) continue;
            if (!GC2.seg_tex[idx]) genTex(1, &GC2.seg_tex[idx]);
            bindTex(0x0DE1, GC2.seg_tex[idx]);
            if (GC2.seg_tw[idx] != f->frame_w || GC2.seg_th[idx] != f->frame_h) {
                gpu_tex_params();
                texImage(0x0DE1, 0, 0x1908, f->frame_w, f->frame_h, 0,
                         0x1908, 0x1401, it->seg_px);
                uploaded += (uint64_t)f->frame_w * (uint64_t)f->frame_h * 4;
                GC2.seg_tw[idx] = f->frame_w;
                GC2.seg_th[idx] = f->frame_h;
                GC2.seg_version[idx] = it->seg_version;
                GC2.seg_dirty_y0[idx] = it->seg_dirty_y0;
                GC2.seg_dirty_y1[idx] = it->seg_dirty_y1;
                GC2.seg_has[idx] = true;
            } else if (!GC2.seg_has[idx] || GC2.seg_version[idx] != it->seg_version) {
                int y0 = it->seg_dirty_y0, y1 = it->seg_dirty_y1;
                if (GC2.seg_has[idx]) {
                    if (GC2.seg_dirty_y0[idx] < y0) y0 = GC2.seg_dirty_y0[idx];
                    if (GC2.seg_dirty_y1[idx] > y1) y1 = GC2.seg_dirty_y1[idx];
                }
                if (y0 < 0) y0 = 0;
                if (y1 > f->frame_h) y1 = f->frame_h;
                if (y1 > y0) {
                    texSub(0x0DE1, 0, 0, y0, f->frame_w, y1 - y0,
                           0x1908, 0x1401,
                           it->seg_px + (size_t)y0 * (size_t)f->frame_w * 4);
                    uploaded += (uint64_t)f->frame_w * (uint64_t)(y1 - y0) * 4;
                }
                GC2.seg_version[idx] = it->seg_version;
                GC2.seg_dirty_y0[idx] = it->seg_dirty_y0;
                GC2.seg_dirty_y1[idx] = it->seg_dirty_y1;
                GC2.seg_has[idx] = true;
            }
        } else if (it->type == GPU_ITEM_LAYER) {
            gpu_tex_entry *e = gpu_tex_find(it->node_id);
            bool need = !e || e->gen != it->generation ||
                        e->w != it->w || e->h != it->h || !it->cache_hit;
            if (!need) continue;
            if (!e) {
                if (GC2.n_entries >= GC2.cap_entries) {
                    int ncap = GC2.cap_entries ? GC2.cap_entries * 2 : 64;
                    gpu_tex_entry *ne = realloc(GC2.entries, sizeof(*ne) * (size_t)ncap);
                    if (!ne) {
                        /* 分配失败与 GL 错误同等处理：本会话永久回退
                         * CPU，不逐帧重试+重构费电。 */
                        tl_gpu_comp_upload_done();
                        tl_gpu_comp_gl_failed("texture table alloc");
                        GC2.ready = false;
                        return false;
                    }
                    GC2.entries = ne;
                    GC2.cap_entries = ncap;
                }
                e = &GC2.entries[GC2.n_entries++];
                memset(e, 0, sizeof(*e));
                e->node = it->node_id;
                e->gen = -1;
            }
            if (!e->tex) genTex(1, &e->tex);
            bindTex(0x0DE1, e->tex);
            if (e->w != it->w || e->h != it->h) {
                gpu_tex_params();
                texImage(0x0DE1, 0, 0x1908, it->w, it->h, 0,
                         0x1908, 0x1401, it->staging);
                uploaded += (uint64_t)it->w * (uint64_t)it->h * 4;
            } else if (e->gen == it->upload_base_gen &&
                       it->upload_y1 > it->upload_y0 &&
                       it->upload_y0 >= 0 && it->upload_y1 <= it->h) {
                /* W24 脏带部分上传：纹理现内容代次与比较基准一致
                 * 才传脏行带（行 i 即纹理行 i，与整图上传同布局）；
                 * 带外行纹理已有正确像素。顺序/clip/alpha 不变。 */
                texSub(0x0DE1, 0, 0, it->upload_y0, it->w,
                       it->upload_y1 - it->upload_y0,
                       0x1908, 0x1401,
                       it->staging + (size_t)it->upload_y0 *
                                         (size_t)it->w * 4);
                uploaded += (uint64_t)it->w *
                            (uint64_t)(it->upload_y1 - it->upload_y0) * 4;
            } else if (it->upload_base_gen >= 0 &&
                       e->gen == it->upload_base_gen &&
                       it->upload_y1 <= it->upload_y0) {
                /* 像素未变（代次变但内容同）：只更新代次，零上传 */
            } else {
                texSub(0x0DE1, 0, 0, 0, it->w, it->h,
                       0x1908, 0x1401, it->staging);
                uploaded += (uint64_t)it->w * (uint64_t)it->h * 4;
            }
            e->w = it->w;
            e->h = it->h;
            e->gen = it->generation;
            tl_gpu_comp_mark_uploaded(it->node_id, it->generation, it->w, it->h);
        }
    }
    uint32_t err = gpu_gl_error();
    tl_gpu_comp_upload_done();
    GC2.stat_frames++;
    GC2.stat_upload_bytes += uploaded;
    GC2.stat_upload_ns += now_ns() - t0;
    if (GC2.stat_frames >= 60) { /* W23: 短测可达 */
        tl_log_line("gpu-comp-gl: %llu frames upload avg %.2fms %.0fKB/frame textures=%d",
                    (unsigned long long)GC2.stat_frames,
                    (double)GC2.stat_upload_ns / (double)GC2.stat_frames / 1e6,
                    (double)GC2.stat_upload_bytes / (double)GC2.stat_frames / 1024.0,
                    GC2.n_entries);
        GC2.stat_frames = GC2.stat_upload_bytes = 0;
        GC2.stat_upload_ns = 0;
    }
    if (err) {
        char why[64];
        snprintf(why, sizeof(why), "upload gl error 0x%x", err);
        tl_gpu_comp_gl_failed(why);
        GC2.ready = false;
        return false;
    }
    return true;
}

static bool gpu_gl_draw_frame(gpu_comp_frame *f, int vw, int vh)
{
    void (*viewport)(int32_t, int32_t, int32_t, int32_t) = gl_fn("glViewport");
    void (*useProgram)(uint32_t) = gl_fn("glUseProgram");
    void (*enable)(uint32_t) = gl_fn("glEnable");
    void (*disable)(uint32_t) = gl_fn("glDisable");
    void (*blendFunc)(uint32_t, uint32_t) = gl_fn("glBlendFunc");
    void (*bindTex)(uint32_t, uint32_t) = gl_fn("glBindTexture");
    void (*bindBuf)(uint32_t, uint32_t) = gl_fn("glBindBuffer");
    void (*attrPtr)(uint32_t, int32_t, uint32_t, uint8_t, int32_t, const void *) = gl_fn("glVertexAttribPointer");
    void (*enableAttr)(uint32_t) = gl_fn("glEnableVertexAttribArray");
    void (*draw)(uint32_t, int32_t, int32_t) = gl_fn("glDrawArrays");
    void (*activeTex)(uint32_t) = gl_fn("glActiveTexture");
    void (*uniform4f)(int, float, float, float, float) = gl_fn("glUniform4f");
    void (*uniform1f)(int, float) = gl_fn("glUniform1f");
    void (*scissor)(int32_t, int32_t, int32_t, int32_t) = gl_fn("glScissor");
    viewport(0, 0, vw, vh);
    disable(0x0B71); disable(0x0B44); disable(0x0B90); /* depth/cull/stencil */
    enable(0x0BE2);
    blendFunc(1, 0x0303); /* premultiplied ONE, ONE_MINUS_SRC_ALPHA */
    useProgram(GC2.prog);
    activeTex(0x84C0);
    bindBuf(0x8892, GC2.vbo);
    attrPtr(0, 2, 0x1406, 0, 0, NULL);
    enableAttr(0);
    double sx = f->frame_w > 0 ? (double)vw / f->frame_w : 1;
    double sy = f->frame_h > 0 ? (double)vh / f->frame_h : 1;
    for (int i = 0; i < f->n_items; i++) {
        gpu_comp_item *it = &f->items[i];
        uint32_t tex = 0;
        float rx, ry, rw, rh, alpha;
        if (it->type == GPU_ITEM_SEGMENT) {
            if (it->seg_index < 0 || it->seg_index >= GPU_COMP_MAX_SEGMENTS)
                continue;
            tex = GC2.seg_tex[it->seg_index];
            rx = -1; ry = 1; rw = 2; rh = -2; alpha = 1;
            disable(0x0C11); /* scissor */
        } else {
            gpu_tex_entry *e = gpu_tex_find(it->node_id);
            if (!e || !e->tex) continue;
            tex = e->tex;
            rx = (float)((double)it->x / f->frame_w * 2 - 1);
            ry = (float)(1 - (double)it->y / f->frame_h * 2);
            rw = (float)((double)it->w / f->frame_w * 2);
            rh = (float)(-(double)it->h / f->frame_h * 2);
            alpha = it->alpha;
            enable(0x0C11);
            scissor((int)(it->clip_x * sx),
                    vh - (int)((it->clip_y + it->clip_h) * sy),
                    (int)(it->clip_w * sx + 0.5),
                    (int)(it->clip_h * sy + 0.5));
        }
        if (!tex) continue;
        bindTex(0x0DE1, tex);
        uniform4f(GC2.loc_rect, rx, ry, rw, rh);
        uniform1f(GC2.loc_alpha, alpha);
        draw(0x0005, 0, 4);
    }
    disable(0x0C11);
    uint32_t err = gpu_gl_error();
    if (err) {
        char why[64];
        snprintf(why, sizeof(why), "draw gl error 0x%x", err);
        tl_gpu_comp_gl_failed(why);
        GC2.ready = false;
        return false;
    }
    return true;
}

/* GL 失败兜底：本帧条目 CPU 重构进基础纹理，之后走 CPU 路径。
 * 重构帧只进 ov、Java 侧 S.px 仍是上一 CPU 帧，两者分叉：标记
 * ov_stale，下一 CPU 帧整帧上传把 ov 拉回与 S.px 一致，绝不只
 * 传变化带留下重构帧残行。重构失败也标记（多一次整帧上传，
 * 保证不变量无条件成立）。 */
static bool gpu_gl_reconstruct_to_overlay(gpu_comp_frame *f, overlay *ov)
{
    GC2.ov_stale = true;
    if (!GC2.recon || GC2.recon_w != f->frame_w || GC2.recon_h != f->frame_h) {
        free(GC2.recon);
        GC2.recon = malloc((size_t)f->frame_w * (size_t)f->frame_h * 4);
        GC2.recon_w = f->frame_w;
        GC2.recon_h = f->frame_h;
        if (!GC2.recon) return false;
    }
    if (!tl_gpu_comp_reconstruct(f, GC2.recon, f->frame_w, f->frame_h))
        return false;
    ov_upload(ov, GC2.recon, f->frame_w, f->frame_h);
    return true;
}

static void gpu_frame_free_staging(gpu_comp_frame *f)
{
    /* W24: staging 引用计数，释放条目那份（注册表保留份独立） */
    for (int i = 0; i < f->n_items; i++)
        tl_gpu_comp_staging_release(&f->items[i]);
}

/* ---- EGL for the app's own threads (a GLSurfaceView copied into the app, an engine's GL thread, EGL14 users)
 *
 * The app's contexts are real ANGLE contexts made on its threads, sharing the render thread's objects. A window surface is a pbuffer
 * the size of the SurfaceView; eglSwapBuffers copies it into a texture (two, in turn) and hands that to the render thread, which
 * draws it where the SurfaceView is, under the window's views. A context that cannot share (ANGLE refuses some pairs) reads its
 * frame back into memory instead. */
typedef struct { EGLContext c; int version; bool readback; } app_ctx;
typedef struct { EGLSurface pb; int w, h; uint32_t tex[2]; int tw[2], th[2]; int cur; uint8_t *px; } app_surf;
static struct {
    pthread_mutex_t lk;
    pthread_cond_t cv;
    EGLDisplay dpy; EGLConfig cfg; EGLContext ui; bool es3, ready;
    /* the frame to show: a shared texture, or pixels (bottom row first) */
    uint32_t tex; uint8_t *px; int pw, ph; int x, y, w, h; uint64_t seq; bool on;
} E2 = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER };

static bool e2_wait_ready(void)
{
    pthread_mutex_lock(&E2.lk);
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_sec += 5;
    while (!E2.ready) if (pthread_cond_timedwait(&E2.cv, &E2.lk, &ts)) break;
    bool r = E2.ready;
    pthread_mutex_unlock(&E2.lk);
    return r;
}

NAT(EN_createContext)
{
    (void)self;
    ret->j = 0;
    if (!e2_wait_ready()) return true;
    EGLContext (*createContext)(EGLDisplay, EGLConfig, EGLContext, const EGLint *) = tl_egl_resolve("eglCreateContext");
    int v = a[0].i <= 1 ? 1 : a[0].i >= 3 && E2.es3 ? 3 : 2;
    app_ctx *share = (app_ctx *)(uintptr_t)a[1].j;
    app_ctx *c = calloc(1, sizeof(*c));
    for (int tries = 0; tries < 2 && !c->c; tries++) {
        const EGLint attr[] = { 0x3098, v, EGL_NONE };
        c->c = createContext(E2.dpy, E2.cfg, share && share->c ? share->c : E2.ui, attr);
        if (!c->c) { c->c = createContext(E2.dpy, E2.cfg, share && share->c ? share->c : NULL, attr); c->readback = c->c != NULL; }
        if (!c->c && v == 1) v = 2;
    }
    if (!c->c) { tl_log_line("egl: no ES %d context for the app's thread", v); free(c); return true; }
    c->version = v;
    tl_log_line("egl: the app made an ES %d context on its own thread%s", v, c->readback ? " (frames read back)" : "");
    ret->j = (int64_t)(uintptr_t)c;
    return true;
}
NAT(EN_destroyContext)
{
    (void)self; (void)ret;
    app_ctx *c = (app_ctx *)(uintptr_t)a[0].j;
    if (!c) return true;
    unsigned (*destroy)(EGLDisplay, EGLContext) = tl_egl_resolve("eglDestroyContext");
    if (destroy) destroy(E2.dpy, c->c);
    free(c);
    return true;
}
NAT(EN_createSurface)
{
    (void)self;
    ret->j = 0;
    if (!e2_wait_ready()) return true;
    EGLSurface (*createPbuffer)(EGLDisplay, EGLConfig, const EGLint *) = tl_egl_resolve("eglCreatePbufferSurface");
    int w = a[0].i > 0 ? a[0].i : 1, h = a[1].i > 0 ? a[1].i : 1;
    const EGLint attr[] = { 0x3057, w, 0x3056, h, EGL_NONE };
    EGLSurface pb = createPbuffer ? createPbuffer(E2.dpy, E2.cfg, attr) : NULL;
    if (!pb) { tl_log_line("egl: no %dx%d surface for the app", w, h); return true; }
    app_surf *s = calloc(1, sizeof(*s));
    s->pb = pb; s->w = w; s->h = h;
    ret->j = (int64_t)(uintptr_t)s;
    return true;
}
NAT(EN_destroySurface)
{
    (void)self; (void)ret;
    app_surf *s = (app_surf *)(uintptr_t)a[0].j;
    if (!s) return true;
    unsigned (*destroy)(EGLDisplay, EGLSurface) = tl_egl_resolve("eglDestroySurface");
    pthread_mutex_lock(&E2.lk);
    if (E2.on && (E2.tex == s->tex[0] || E2.tex == s->tex[1])) { E2.on = false; E2.seq++; }
    pthread_mutex_unlock(&E2.lk);
    if (destroy) destroy(E2.dpy, s->pb);
    free(s->px);
    free(s);
    return true;
}
/* makeCurrent(surface, context): no context releases the thread's */
NAT(EN_makeCurrent)
{
    (void)self;
    unsigned (*makeCurrent)(EGLDisplay, EGLSurface, EGLSurface, EGLContext) = tl_egl_resolve("eglMakeCurrent");
    app_surf *s = (app_surf *)(uintptr_t)a[0].j;
    app_ctx *c = (app_ctx *)(uintptr_t)a[1].j;
    ret->j = 0;
    if (!E2.ready) { ret->z = !c; return true; }
    if (!c) { ret->z = makeCurrent(E2.dpy, NULL, NULL, NULL) != 0; return true; }
    EGLSurface surf = s ? s->pb : NULL;
    if (!surf) {
        /* a context with no surface: a small pbuffer per thread when the display cannot go surfaceless */
        static __thread EGLSurface tiny;
        if (makeCurrent(E2.dpy, NULL, NULL, c->c)) { ret->z = true; return true; }
        if (!tiny) { EGLSurface (*createPbuffer)(EGLDisplay, EGLConfig, const EGLint *) = tl_egl_resolve("eglCreatePbufferSurface"); const EGLint at[] = { 0x3057, 1, 0x3056, 1, EGL_NONE }; tiny = createPbuffer(E2.dpy, E2.cfg, at); }
        surf = tiny;
    }
    ret->z = makeCurrent(E2.dpy, surf, surf, c->c) != 0;
    if (!ret->z) tl_log_line("egl: makeCurrent failed for the app's thread");
    return true;
}
/* swap(surface, context, x, y, w, h): the frame the app drew goes on screen at the view's place */
NAT(EN_swap)
{
    (void)self;
    app_surf *s = (app_surf *)(uintptr_t)a[0].j;
    app_ctx *c = (app_ctx *)(uintptr_t)a[1].j;
    ret->j = 0;
    if (!s || !c) return true;
    void (*getIntegerv)(uint32_t, int32_t *) = gl_fn("glGetIntegerv");
    void (*bindTex)(uint32_t, uint32_t) = gl_fn("glBindTexture");
    void (*activeTex)(uint32_t) = gl_fn("glActiveTexture");
    void (*genTex)(int32_t, uint32_t *) = gl_fn("glGenTextures");
    void (*texParam)(uint32_t, uint32_t, int32_t) = gl_fn("glTexParameteri");
    void (*copyTex)(uint32_t, int32_t, uint32_t, int32_t, int32_t, int32_t, int32_t, int32_t) = gl_fn("glCopyTexImage2D");
    void (*copyTexSub)(uint32_t, int32_t, int32_t, int32_t, int32_t, int32_t, int32_t, int32_t) = gl_fn("glCopyTexSubImage2D");
    void (*bindFb)(uint32_t, uint32_t) = gl_fn("glBindFramebuffer");
    void (*readPixels)(int32_t, int32_t, int32_t, int32_t, uint32_t, uint32_t, void *) = gl_fn("glReadPixels");
    void (*pixelStore)(uint32_t, int32_t) = gl_fn("glPixelStorei");
    void (*finish)(void) = gl_fn("glFinish");
    int32_t fb = 0, active = 0x84C0, tex = 0, pack = 4;
    if (c->version >= 2) getIntegerv(0x8CA6, &fb);                /* the app's framebuffer: the frame is the surface's own */
    getIntegerv(0x84E0, &active);
    if (fb && bindFb) bindFb(0x8D40, 0);
    if (c->readback) {
        getIntegerv(0x0D05, &pack);
        s->px = realloc(s->px, (size_t)s->w * s->h * 4);
        pixelStore(0x0D05, 4);
        readPixels(0, 0, s->w, s->h, 0x1908, 0x1401, s->px);
        pixelStore(0x0D05, pack);
        pthread_mutex_lock(&E2.lk);
        E2.px = realloc(E2.px, (size_t)s->w * s->h * 4);
        memcpy(E2.px, s->px, (size_t)s->w * s->h * 4);
        E2.pw = s->w; E2.ph = s->h; E2.tex = 0;
    } else {
        activeTex(0x84C0);
        getIntegerv(0x8069, &tex);
        int k = s->cur;
        if (!s->tex[k]) genTex(1, &s->tex[k]);
        bindTex(0x0DE1, s->tex[k]);
        if (s->tw[k] != s->w || s->th[k] != s->h) {
            texParam(0x0DE1, 0x2801, 0x2601); texParam(0x0DE1, 0x2800, 0x2601);
            texParam(0x0DE1, 0x2802, 0x812F); texParam(0x0DE1, 0x2803, 0x812F);
            copyTex(0x0DE1, 0, 0x1908, 0, 0, s->w, s->h, 0);
            s->tw[k] = s->w; s->th[k] = s->h;
        } else copyTexSub(0x0DE1, 0, 0, 0, 0, 0, s->w, s->h);
        bindTex(0x0DE1, (uint32_t)tex);
        activeTex((uint32_t)active);
        finish();
        s->cur ^= 1;
        pthread_mutex_lock(&E2.lk);
        E2.tex = s->tex[k]; E2.pw = s->w; E2.ph = s->h;
    }
    /* W9：Java 给的矩形是渲染像素，视口是显示像素，按比例换算（等比时为 1）。3.1.10 同款。 */
    if (disp_w() != A.cfg.width && A.cfg.width > 0) {
        float sx = (float)disp_w() / (float)A.cfg.width, sy = (float)disp_h() / (float)A.cfg.height;
        E2.x = (int)(a[2].i * sx + 0.5f); E2.y = (int)(a[3].i * sy + 0.5f);
        E2.w = (int)((a[4].i > 0 ? a[4].i : s->w) * sx + 0.5f);
        E2.h = (int)((a[5].i > 0 ? a[5].i : s->h) * sy + 0.5f);
    } else {
        E2.x = a[2].i; E2.y = a[3].i; E2.w = a[4].i > 0 ? a[4].i : s->w; E2.h = a[5].i > 0 ? a[5].i : s->h;
    }
    E2.on = true; E2.seq++;
    pthread_mutex_unlock(&E2.lk);
    if (fb && bindFb) bindFb(0x8D40, (uint32_t)fb);
    ret->z = true;
    return true;
}
/* the GL thread Husk drives GLSurfaceView from: there EGL10 answers for the context it made */
static pthread_t g_render_thread;
NAT(EN_isRenderThread) { (void)self; (void)a; ret->j = 0; ret->z = pthread_equal(pthread_self(), g_render_thread) != 0; return true; }
NAT(EN_hide) { (void)self; (void)a; (void)ret; pthread_mutex_lock(&E2.lk); E2.on = false; E2.seq++; pthread_mutex_unlock(&E2.lk); return true; }
static const struct { const char *name, *sig; dvm_native_fn fn; } k_eglnative[] = {
    { "createContext", "(IJ)J", EN_createContext }, { "destroyContext", "(J)V", EN_destroyContext },
    { "createSurface", "(II)J", EN_createSurface }, { "destroySurface", "(J)V", EN_destroySurface },
    { "makeCurrent", "(JJ)Z", EN_makeCurrent }, { "swap", "(JJIIII)Z", EN_swap },
    { "isRenderThread", "()Z", EN_isRenderThread }, { "hide", "()V", EN_hide },
    { NULL, NULL, NULL },
};
static dvm_native_fn egl_native_lookup(const char *name, const char *sig)
{
    for (int i = 0; k_eglnative[i].name; i++) if (!strcmp(k_eglnative[i].name, name) && !strcmp(k_eglnative[i].sig, sig)) return k_eglnative[i].fn;
    return NULL;
}

/* drawing the app's frame on the render thread: a quad at the view's place, the frame's bottom row first */
static void app_frame_draw(overlay *o, overlay *up, int vw, int vh)
{
    pthread_mutex_lock(&E2.lk);
    bool on = E2.on; uint32_t tex = E2.tex; int x = E2.x, y = E2.y, w = E2.w, h = E2.h;
    if (on && !tex && E2.px) { ov_upload(up, E2.px, E2.pw, E2.ph); }
    pthread_mutex_unlock(&E2.lk);
    if (!on) return;
    void (*viewport)(int32_t, int32_t, int32_t, int32_t) = gl_fn("glViewport");
    void (*useProgram)(uint32_t) = gl_fn("glUseProgram");
    void (*disable)(uint32_t) = gl_fn("glDisable");
    void (*bindTex)(uint32_t, uint32_t) = gl_fn("glBindTexture");
    void (*bindBuf)(uint32_t, uint32_t) = gl_fn("glBindBuffer");
    void (*attrPtr)(uint32_t, int32_t, uint32_t, uint8_t, int32_t, const void *) = gl_fn("glVertexAttribPointer");
    void (*enableAttr)(uint32_t) = gl_fn("glEnableVertexAttribArray");
    void (*draw)(uint32_t, int32_t, int32_t) = gl_fn("glDrawArrays");
    void (*activeTex)(uint32_t) = gl_fn("glActiveTexture");
    viewport(x, vh - y - h, w, h);
    disable(0x0B71); disable(0x0B44); disable(0x0C11); disable(0x0B90); disable(0x0BE2);
    useProgram(o->prog);
    activeTex(0x84C0);
    bindTex(0x0DE1, tex ? tex : up->tex);
    bindBuf(0x8892, o->vbo);
    attrPtr(0, 2, 0x1406, 0, 0, NULL);
    enableAttr(0);
    draw(0x0005, 0, 4);
    viewport(0, 0, vw, vh);
}
/* For EGL: whether this runtime's compositor holds the screen, and an app's own EGL window's frame for it (NULL: no longer shown) */
bool tl_javaapp_compositing(void) { pthread_mutex_lock(&E2.lk); bool r = E2.ready; pthread_mutex_unlock(&E2.lk); return r; }
void tl_javaapp_app_pixels(const void *px, int w, int h)
{
    pthread_mutex_lock(&E2.lk);
    if (!px) { E2.on = false; E2.seq++; pthread_mutex_unlock(&E2.lk); return; }
    size_t n = (size_t)w * h * 4;
    if (E2.pw != w || E2.ph != h || !E2.px) E2.px = realloc(E2.px, n);
    if (E2.px) memcpy(E2.px, px, n);
    E2.pw = w; E2.ph = h; E2.tex = 0;
    E2.x = 0; E2.y = 0; E2.w = disp_w(); E2.h = disp_h();
    E2.on = true; E2.seq++;
    pthread_mutex_unlock(&E2.lk);
}
static uint64_t app_frame_seq(void) { pthread_mutex_lock(&E2.lk); uint64_t q = E2.seq; pthread_mutex_unlock(&E2.lk); return q; }
static bool app_frame_on(void) { pthread_mutex_lock(&E2.lk); bool q = E2.on; pthread_mutex_unlock(&E2.lk); return q; }
/* W28：app GL/Web 底图在屏下时 Skia 直绘 FBO0 会盖掉底图，
 * present 帧边界据此锁存降级 gpu-comp（不读屏）。 */
bool tl_skia_underlay_active(void)
{
    return __atomic_load_n(&A.gl_renderer, __ATOMIC_ACQUIRE) != NULL ||
           app_frame_on() || tl_web_any_visible();
}
static void *skia_get_proc(void *ctx, const char *name)
{
    (void)ctx;
    return tl_egl_get_proc_address(name); /* 原始 eglGetProcAddress */
}

/*
 * The render thread: one EGL surface on the app's screen, and on it, each frame, what the app's GLSurfaceView renderer draws (in
 * the app's own context) with the window's views over it (in Husk's). An app without GL still gets this thread for its views.
 */
static void *gl_main(void *arg)
{
    (void)arg;
    pthread_setname_np("GLThread");
    /* W40: present thread is on the frame critical path. */
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    EGLDisplay (*getDisplay)(void *) = tl_egl_resolve("eglGetDisplay");
    unsigned (*initialize)(EGLDisplay, EGLint *, EGLint *) = tl_egl_resolve("eglInitialize");
    unsigned (*bindAPI)(unsigned) = tl_egl_resolve("eglBindAPI");
    unsigned (*chooseConfig)(EGLDisplay, const EGLint *, EGLConfig *, EGLint, EGLint *) = tl_egl_resolve("eglChooseConfig");
    EGLContext (*createContext)(EGLDisplay, EGLConfig, EGLContext, const EGLint *) = tl_egl_resolve("eglCreateContext");
    EGLSurface (*createWindowSurface)(EGLDisplay, EGLConfig, void *, const EGLint *) = tl_egl_resolve("eglCreateWindowSurface");
    unsigned (*makeCurrent)(EGLDisplay, EGLSurface, EGLSurface, EGLContext) = tl_egl_resolve("eglMakeCurrent");
    unsigned (*swapBuffers)(EGLDisplay, EGLSurface) = tl_egl_resolve("eglSwapBuffers");
    unsigned (*swapInterval)(EGLDisplay, EGLint) = tl_egl_resolve("eglSwapInterval");
    if (!getDisplay || !createWindowSurface || !swapBuffers) { tl_log_line("javaapp: EGL is not available"); return NULL; }
    EGLDisplay dpy = getDisplay(NULL);
    EGLint major = 0, minor = 0;
    initialize(dpy, &major, &minor);
    bindAPI(0x30A0);
    EGLConfig cfg = NULL; EGLint ncfg = 0;
    const EGLint want3[] = { 0x3040, 0x40, 0x3033, 0x5, 0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8, 0x3025, 24, 0x3026, 8, EGL_NONE };
    const EGLint want2[] = { 0x3040, 0x4, 0x3033, 0x5, 0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8, 0x3025, 24, 0x3026, 8, EGL_NONE };
    bool es3 = chooseConfig(dpy, want3, &cfg, 1, &ncfg) && ncfg >= 1;
    if (!es3 && (!chooseConfig(dpy, want2, &cfg, 1, &ncfg) || ncfg < 1)) { tl_log_line("javaapp: no EGL config"); return NULL; }
    const EGLint ui_attr[] = { 0x3098, 2, EGL_NONE };
    EGLContext ui = createContext(dpy, cfg, NULL, ui_attr), app = NULL;
    EGLSurface surf = createWindowSurface(dpy, cfg, tl_nwindow_get(), NULL);
    if (!ui || !surf || !makeCurrent(dpy, surf, surf, ui)) { tl_log_line("javaapp: no GL context"); return NULL; }
    /* W43: with the 120 experiment on, swapInterval 1 makes
     * ANGLE/Metal pace swaps to vsync on a grid unaligned with
     * the Choreographer grid (W42: drop=237/2460=9.6% while
     * replay+flush was only 2.72ms). Interval 0 lets the GL
     * thread take every produced frame; the compositor still
     * displays latest-wins at panel rate. Off = interval 1. */
    if (swapInterval) swapInterval(dpy, tl_vsync120_enabled() ? 0 : 1);
    tl_log_line("present-0a894934: swapInterval=%d vsync120=%d fpsSrc=swaps",
                tl_vsync120_enabled() ? 0 : 1, tl_vsync120_enabled());
    overlay ov = { 0 }, appov = { 0 }, appup = { 0 };
    ov_init(&ov);
    ov_init_flip(&appov, true);
    ov_init_flip(&appup, true);
    gpu_gl_init(); /* W22: GPU 合成器（开关关时不初始化，Java 恒 CPU） */
    /* W28 2.4：Skia Ganesh 上屏初始化（专用 ES3 context，
     * share=NULL，ui/app context 不动；同窗口表面 FBO0）。
     * 仅会话模式=SKIA（双开关开）时尝试；探针 RGBA8/FBO0/
     * 表面尺寸，失败锁存降 gpu-comp（帧边界生效）。 */
    EGLContext skia_ctx = NULL;
    skb_gl *skia_gl = NULL;
    skb_frame skia_last = { 0 };
    bool skia_has_last = false;
    if (&skb_gl_init && &skb_session_mode &&
        skb_session_mode() == SKB_MODE_SKIA) {
        unsigned (*getConfigAttrib)(EGLDisplay, EGLConfig, EGLint, EGLint *) =
            tl_egl_resolve("eglGetConfigAttrib");
        unsigned (*querySurface)(EGLDisplay, EGLSurface, EGLint, EGLint *) =
            tl_egl_resolve("eglQuerySurface");
        unsigned (*destroyContext)(EGLDisplay, EGLContext) =
            tl_egl_resolve("eglDestroyContext");
        const EGLint skia_attr[] = { 0x3098, 3, EGL_NONE };
        EGLint rgba[4] = { 0, 0, 0, 0 }, surf_w = 0, surf_h = 0;
        bool probe = es3 && getConfigAttrib && querySurface;
        if (probe) {
            /* EGL_RED/GREEN/BLUE/ALPHA_SIZE = 0x3024/23/22/21 */
            probe = getConfigAttrib(dpy, cfg, 0x3024, &rgba[0]) &&
                    getConfigAttrib(dpy, cfg, 0x3023, &rgba[1]) &&
                    getConfigAttrib(dpy, cfg, 0x3022, &rgba[2]) &&
                    getConfigAttrib(dpy, cfg, 0x3021, &rgba[3]) &&
                    querySurface(dpy, surf, 0x3057, &surf_w) &&
                    querySurface(dpy, surf, 0x3056, &surf_h) &&
                    surf_w > 0 && surf_h > 0;
        }
        if (probe) skia_ctx = createContext(dpy, cfg, NULL, skia_attr);
        if (skia_ctx && makeCurrent(dpy, surf, surf, skia_ctx)) {
            int32_t fbo = -1;
            void (*getIntegerv)(uint32_t, int32_t *) = gl_fn("glGetIntegerv");
            if (getIntegerv) getIntegerv(0x8CA6, &fbo); /* FRAMEBUFFER_BINDING */
            uint32_t fmt = (rgba[0] == 8 && rgba[1] == 8 &&
                            rgba[2] == 8 && rgba[3] == 8)
                               ? 0x8058u /* GL_RGBA8 */ : 0u;
            skb_status st = SKB_OK;
            if (fbo == 0)
                skia_gl = skb_gl_init(skia_get_proc, NULL, surf_w, surf_h,
                                      0, fmt, &st);
            if (skia_gl)
                tl_log_line("gpu-skia: Ganesh 就绪 surface=%dx%d RGBA=%d%d%d%d "
                            "FBO0=GL_RGBA8 cache=64/16MB（完整帧上屏）",
                            surf_w, surf_h, rgba[0], rgba[1], rgba[2], rgba[3]);
            else
                tl_log_line("gpu-skia: Ganesh 初始化失败 fbo=%d RGBA=%d%d%d%d "
                            "st=%d，锁存降 gpu-comp",
                            fbo, rgba[0], rgba[1], rgba[2], rgba[3], (int)st);
        } else {
            tl_log_line("gpu-skia: ES3 context 不可用（es3=%d），锁存降 gpu-comp",
                        es3 ? 1 : 0);
        }
        if (!skia_gl) {
            if (skb_session_mode() == SKB_MODE_SKIA)
                skb_session_latch_fallback(SKB_LATCH_GL_INIT_FAIL);
            if (skia_ctx && destroyContext) destroyContext(dpy, skia_ctx);
            skia_ctx = NULL;
        }
        makeCurrent(dpy, surf, surf, ui);
    }
    g_render_thread = pthread_self();
    pthread_mutex_lock(&E2.lk);
    E2.dpy = dpy; E2.cfg = cfg; E2.ui = ui; E2.es3 = es3; E2.ready = true;
    pthread_cond_broadcast(&E2.cv);
    pthread_mutex_unlock(&E2.lk);
    uint64_t app_seq = 0;
    void (*clearColor)(float, float, float, float) = gl_fn("glClearColor");
    void (*clear)(uint32_t) = gl_fn("glClear");
    /* W42: cached once (was a gl_fn name lookup per Skia frame). */
    void (*bindFbo)(uint32_t, uint32_t) = gl_fn("glBindFramebuffer");
    void (*viewport)(int32_t, int32_t, int32_t, int32_t) = gl_fn("glViewport");
    tl_log_line("javaapp: render thread ready (ES %d available), render %dx%d display %dx%d", es3 ? 3 : 2, A.cfg.width, A.cfg.height, disp_w(), disp_h());

    jobj *gl10 = NULL;
    jvalue p1[1];
    int64_t next = now_ns();
    /* W43 present proof: swap cost + pacing skips, logged
     * every 240 swaps as present-w45 (user-visible outcome:
     * swaps are what the fps peak counts). W45 adds mcSkip:
     * eglMakeCurrent calls skipped because the wanted context
     * was already current on this thread (steady Skia scroll
     * re-made skia_ctx current every frame; ANGLE/Metal
     * context switches are not free and flushMs is the
     * largest native slice). cur_ctx is invalidated after
     * guest renderer callbacks, which may makeCurrent on
     * this thread behind our back. */
    uint64_t w45_swaps = 0, w45_swap_ns = 0, w45_pace_skip = 0;
    uint64_t w45_mc_skip = 0;
    /* W46 present jitter proof: worst swap cost and the
     * share of active swap gaps inside the panel slot
     * (6.5-10ms at 120Hz, 14-19ms at 60Hz; gaps >=25ms are
     * idle and excluded), so present stability is judged by
     * distribution beside the fps peak. */
    uint64_t w46_swap_max_ns = 0, w46_gap_n = 0, w46_gap_ok = 0;
    int64_t w46_last_swap_ns = 0;
    /* W47: swap-gap histogram (ms buckets <6.5/6.5-10/10-14/
     * 14-19/19-25) + window swap rate, so a 60Hz-quantized
     * present (14-19 dominant, W46 gapOk 9/703) is numeric
     * beside the fps peak; fps counts these swaps. */
    uint64_t w47_gap_b[5] = {0, 0, 0, 0, 0};
    int64_t w47_rate_t0 = 0;
    uint64_t w47_rate_s0 = 0;
    void *cur_ctx = ui; /* init above left ui current */
    bool skia_fbo_clean = false;
    int skia_vp_w = 0, skia_vp_h = 0;
#define MAKE_CURRENT(ctx) do { \
        if (cur_ctx != (void *)(ctx)) { \
            makeCurrent(dpy, surf, surf, (ctx)); \
            cur_ctx = (void *)(ctx); \
            skia_fbo_clean = false; \
        } else w45_mc_skip++; \
    } while (0)
    /* W34 GL 心跳/alive：看门狗区分 GL 卡死与静态画面；
     * 本地一次性面包屑标志（first take/replay、null 锁存）。 */
    atomic_store(&gl_loop_count, 0);
    atomic_store(&gl_take_attempts, 0);
    atomic_store(&gl_take_hits, 0);
    atomic_store(&gl_alive, true);
    gl_heartbeat();
    bool w34_first_take_logged = false;
    bool w34_first_replay_logged = false;
    bool w34_null_gl_latched = false;
    while (!atomic_load(&A.ended)) {
        gl_heartbeat();
        gl_stage_set(6); /* between：循环顶/仲裁/取帧前 */
        if (atomic_load(&A.paused)) { usleep(20000); next = now_ns(); continue; }
        bool drew = false;
        bool w45_skia_drew = false;
        /* the app's renderer, once its GLSurfaceView is on screen */
        if (__atomic_load_n(&A.gl_renderer, __ATOMIC_ACQUIRE) && !app) {
            /* GLSurfaceView's default is OpenGL ES 1 (fixed function, through ANGLE's ES1 front end); 2 and 3 as asked */
            int es = A.gl_version >= 3 && es3 ? 3 : A.gl_version <= 1 ? 1 : 2;
            const EGLint attr[] = { 0x3098, es, EGL_NONE };
            app = createContext(dpy, cfg, NULL, attr);
            if (!app && es == 1) {
                tl_log_line("javaapp: no GL ES 1 context; the app gets ES 2");
                es = 2;
                const EGLint attr2[] = { 0x3098, 2, EGL_NONE };
                app = createContext(dpy, cfg, NULL, attr2);
            }
            if (!app || !makeCurrent(dpy, surf, surf, app)) { tl_log_line("javaapp: no GL ES %d context for the app", es); A.gl_renderer = NULL; app = NULL; cur_ctx = NULL; skia_fbo_clean = false; }
            else {
                cur_ctx = app; /* W45 */
                tl_log_line("javaapp: the app's GL ES %d context is ready", es);
                gl10 = dvm_new_object(dvm_class_named("android/opengl/HuskGL10"));
                dvm_slots(gl10);
                tl_jclass *cfgc = dvm_class_named("javax/microedition/khronos/egl/HuskEGL$Config");
                jobj *eglcfg = cfgc ? dvm_new_object(cfgc) : NULL;
                if (eglcfg) dvm_slots(eglcfg);
                jvalue p2[2] = { L(gl10), L(eglcfg) };
                tl_jni_call(A.gl_renderer, "onSurfaceCreated", "(Ljavax/microedition/khronos/opengles/GL10;Ljavax/microedition/khronos/egl/EGLConfig;)V", p2);
                if (tl_jni_pending()) log_pending("onSurfaceCreated");
                jvalue p3[3] = { L(gl10), I(disp_w()), I(disp_h()) };
                tl_jni_call(A.gl_renderer, "onSurfaceChanged", "(Ljavax/microedition/khronos/opengles/GL10;II)V", p3);
                if (tl_jni_pending()) log_pending("onSurfaceChanged");
                cur_ctx = NULL; skia_fbo_clean = false; /* W45 */
                p1[0] = L(gl10);
            }
        }
        /* W22: GPU 合成帧与 CPU 帧按 present 序号比新旧：同轮取到
         * 新 GPU 帧与未取的旧 CPU 帧时画 GPU 帧（旧 CPU 帧只上传
         * 进基础纹理保持 ov 与 S.px 同步，不再盖掉新帧倒退一帧）；
         * CPU 帧更新时画 CPU 帧、丢弃 GPU staging。上传失败则
         * CPU 重构进基础纹理并标记 ov_stale（见 reconstruct）。 */
        gpu_comp_frame gf;
        bool gpu_fresh = false, gpu_ok = false;
        if (GC2.ready && tl_gpu_comp_frame_take(&gf)) {
            gpu_fresh = true;
            MAKE_CURRENT(ui);
            gl_stage_set(1); /* W34 upload */
            gpu_ok = gpu_gl_upload_frame(&gf);
            if (!gpu_ok) {
                gpu_gl_reconstruct_to_overlay(&gf, &ov);
                gpu_frame_free_staging(&gf);
                GC2.has_last = false;
            }
        }
        const uint8_t *px; int fw, fh, band_y0, band_y1; bool any;
        uint64_t cpu_seq = 0;
        bool fresh = tl_ui_frame_take(&px, &fw, &fh, &any, &band_y0, &band_y1,
                                      &cpu_seq);
        /* W28：Skia 帧与 CPU/GPU 帧同 seq 仲裁，只画最新者 */
        skb_frame sf = { 0 };
        bool skia_fresh = false;
        if (skia_gl && &skb_present_take) {
            atomic_fetch_add(&gl_take_attempts, 1);
            skia_fresh = skb_present_take(&sf);
            if (skia_fresh) {
                unsigned long hits =
                    atomic_fetch_add(&gl_take_hits, 1) + 1;
                if (!w34_first_take_logged) {
                    w34_first_take_logged = true;
                    tl_log_line("gpu-skia: first take seq=%llu "
                                "takeAttempts=%lu takeHits=%lu swaps=%lu",
                                (unsigned long long)sf.seq,
                                atomic_load(&gl_take_attempts), hits,
                                atomic_load(&gl_swaps));
                }
            }
        } else if (!skia_gl && !w34_null_gl_latched &&
                   &skb_watchdog_snapshot &&
                   &skb_session_latch_fallback_try) {
            /* W34 防御：队列有帧但本 GL 线程无 skia_gl
             * （初始化竞态/已销毁）时永远取不到帧——立即
             * 锁存降 gpu-comp，留底帧接管，不等看门狗。 */
            skb_watchdog_snapshot_t ws;
            skb_watchdog_snapshot(&ws);
            if (ws.mode == SKB_MODE_SKIA && ws.queue_depth > 0) {
                int busy = 0;
                int after = skb_session_latch_fallback_try(
                    SKB_LATCH_WATCHDOG, &busy);
                w34_null_gl_latched = true;
                tl_log_line("gpu-skia: gl-null queue-stall "
                            "queueDepth=%llu queuedSeq=%llu "
                            "submitted=%llu taken=%llu mode %d->%d "
                            "lockBusy=%d (latched degrade)",
                            (unsigned long long)ws.queue_depth,
                            (unsigned long long)ws.queued_seq,
                            (unsigned long long)ws.submitted,
                            (unsigned long long)ws.taken,
                            ws.mode, after, busy);
            }
        }
        if (skia_has_last && &skb_session_mode &&
            skb_session_mode() != SKB_MODE_SKIA) {
            /* W34 降级后清陈旧 Skia last，防无新帧时重绘旧帧
             * 盖住 gpu-comp/CPU 接管画面。 */
            skb_picture_unref(skia_last.pic);
            skia_has_last = false;
        }
        bool cpu_newer = fresh && (!gpu_fresh || cpu_seq > gf.seq) &&
                         (!skia_fresh || cpu_seq > sf.seq);
        bool gpu_newer = gpu_fresh && (!fresh || gf.seq > cpu_seq) &&
                         (!skia_fresh || gf.seq > sf.seq);
        bool skia_newer = skia_fresh && (!fresh || sf.seq > cpu_seq) &&
                          (!gpu_fresh || sf.seq > gf.seq);
        if (skia_fresh && !skia_newer) { /* 旧 Skia 帧丢弃 */
            if (&skb_present_resolved) skb_present_resolved(sf.seq);
            skb_picture_unref(sf.pic);
            skia_fresh = false;
        }
        if (cpu_newer || gpu_newer) {
            GC2.has_last = cpu_newer ? false : GC2.has_last;
            if (skia_has_last) { /* CPU/GPU 帧接管，Skia 重绘失效 */
                skb_picture_unref(skia_last.pic);
                skia_has_last = false;
            }
        }
        if (fresh) {
            MAKE_CURRENT(ui);
            /* 无 GPU 帧上传/回退 CPU 后也要排空淘汰，纹理不泄漏。 */
            gpu_gl_drain_evictions();
            if (any) {
                /* W18: only the changed rows go up (full frame when the
                 * texture is not this size yet). The upload holds the
                 * frame lock, so its time also stalls the next present
                 * on the Java main thread; log it with the present side.
                 * 例外：ov_stale（重构帧与 S.px 分叉）必须整帧上传；
                 * GPU 上传失败且 CPU 帧更新时整帧上传盖掉重构帧；
                 * GPU 上传失败且 GPU 帧更新时跳过旧 CPU 带上传，
                 * ov 保留重构帧显示，ov_stale 留给下一 CPU 帧整帧。 */
                bool skip_band = gpu_fresh && !gpu_ok && gpu_newer;
                if (!skip_band) {
                    int64_t up_t0 = now_ns();
                    bool up_full = ov.tw != fw || ov.th != fh || GC2.ov_stale ||
                                   (gpu_fresh && !gpu_ok && cpu_newer);
                    gl_stage_set(1); /* W34 upload */
                    if (up_full && ov.tw == fw && ov.th == fh)
                        ov_upload(&ov, px, fw, fh);
                    else
                        ov_upload_band(&ov, px, fw, fh, band_y0, band_y1);
                    GC2.ov_stale = false;
                    static uint64_t up_frames, up_rows;
                    static int64_t up_ns;
                    up_frames++;
                    up_rows += (uint64_t)(up_full ? fh
                                           : band_y1 > band_y0 ? band_y1 - band_y0 : 0);
                    up_ns += now_ns() - up_t0;
                    if (up_frames >= 240) {
                        tl_log_line("perf: upload %llu frames avg %.2fms band %llu/%d rows",
                                    (unsigned long long)up_frames,
                                    (double)up_ns / (double)up_frames / 1e6,
                                    (unsigned long long)(up_rows / up_frames), fh);
                        up_frames = up_rows = 0;
                        up_ns = 0;
                    }
                }
            } else if (cpu_newer) {
                ov.tw = ov.th = 0;
                GC2.ov_stale = false;
            }
            tl_ui_frame_done();
        }
        if (app) {
            MAKE_CURRENT(app);
            jvalue draw = tl_jni_call(A.gl_view, "huskBeginFrame", "()Z", NULL);
            if (tl_jni_pending()) log_pending("a queued GL event");
            /* the view's surface changed size (laid out again: the app hid the bars, or turned): onSurfaceChanged again, as GLThread does */
            jvalue rs = tl_jni_call(A.gl_view, "huskTakeResize", "()J", NULL);
            if (tl_jni_pending()) log_pending("huskTakeResize");
            if (rs.j) {
                jvalue p3[3] = { L(gl10), I(disp_w()), I(disp_h()) };
                tl_log_line("javaapp: the GL view is now %dx%d (render), surface stays %dx%d (display)", (int)(rs.j >> 32), (int)(rs.j & 0xffffffff), disp_w(), disp_h());
                tl_jni_call(A.gl_renderer, "onSurfaceChanged", "(Ljavax/microedition/khronos/opengles/GL10;II)V", p3);
                if (tl_jni_pending()) log_pending("onSurfaceChanged");
                draw.z = true;
            }
            /* a new frame of views needs the scene under it again: what was swapped is gone */
            if (draw.z || fresh || gpu_fresh || skia_fresh || atomic_exchange(&A.render_requested, false)) {
                gl_stage_set(5); /* W34 app onDrawFrame（客代码，不作 gl-stall 触发） */
                if (&skb_gl_note_external) skb_gl_note_external(); /* W40 */
                tl_jni_call(A.gl_renderer, "onDrawFrame", "(Ljavax/microedition/khronos/opengles/GL10;)V", p1);
                if (tl_jni_pending()) log_pending("onDrawFrame");
                cur_ctx = NULL; skia_fbo_clean = false; /* W45 guest may have switched ctx */
                drew = true;
            }
        }
        uint64_t q = app_frame_seq();
        bool app_fresh = q != app_seq;
        app_seq = q;
        if (drew || fresh || app_fresh || gpu_fresh || skia_fresh) {
          /* W28 Skia 上屏：最新帧且无底图时 Ganesh 回放直绘
           * FBO0。W29 阻断3：replay 失败本轮不 swap——front
           * buffer 保留上一 Skia 帧（有 last 时），绝不 clear 后
           * 重画 Skia 接管前的陈旧 CPU 纹理、也不 swap 黑帧；
           * 已锁存降级，下一 present 走留底整帧更新（不读屏）。
           * 静态 UI 无下一 present 时屏幕停在上一完整 Skia 帧。 */
          bool skia_drew = false;
          bool skia_skip_swap = false; /* 本轮保留 front buffer */
          if (skia_gl && (skia_newer ||
                          (skia_has_last && !cpu_newer && !gpu_newer)) &&
              !app && !app_frame_on() && !tl_web_any_visible()) {
              skb_frame *fr = skia_newer ? &sf : &skia_last;
              MAKE_CURRENT(skia_ctx);
              /* W45: FBO0+viewport already set by the previous
               * Skia frame and nothing else drew since (any
               * context switch or guest callback clears this). */
              if (!skia_fbo_clean || skia_vp_w != disp_w()
                  || skia_vp_h != disp_h()) {
                  if (bindFbo) bindFbo(0x8D40, 0);
                  if (viewport) viewport(0, 0, disp_w(), disp_h());
                  skia_vp_w = disp_w(); skia_vp_h = disp_h();
                  skia_fbo_clean = true;
              }
              uint32_t clear_argb = tl_web_any_visible() ? 0u : 0xff000000u;
              gl_stage_set(2); /* W33 replay */
              if (skb_gl_replay(skia_gl, fr, clear_argb) == SKB_OK) {
                  skia_drew = true;
                  if (!w34_first_replay_logged) {
                      w34_first_replay_logged = true;
                      tl_log_line("gpu-skia: first replay ok "
                                  "seq=%llu takeHits=%lu swaps=%lu",
                                  (unsigned long long)fr->seq,
                                  atomic_load(&gl_take_hits),
                                  atomic_load(&gl_swaps));
                  }
                  if (skia_newer) {
                      if (skia_has_last) skb_picture_unref(skia_last.pic);
                      skia_last = sf;
                      skia_has_last = true;
                      GC2.has_last = false;
                  }
              } else {
                  tl_log_line("gpu-skia: 回放失败，锁存降级，本轮不 swap 保留上一帧");
                  if (skia_newer) {
                      if (&skb_present_resolved)
                          skb_present_resolved(sf.seq);
                      skb_picture_unref(sf.pic);
                  }
                  if (skia_has_last) skb_picture_unref(skia_last.pic);
                  skia_has_last = false;
                  skb_gl_abandon(skia_gl);
                  skb_gl_destroy(skia_gl);
                  skia_gl = NULL;
                  cur_ctx = NULL; skia_fbo_clean = false; /* W45 */
                  unsigned (*destroyContext)(EGLDisplay, EGLContext) =
                      tl_egl_resolve("eglDestroyContext");
                  if (destroyContext) destroyContext(dpy, skia_ctx);
                  skia_ctx = NULL;
                  skia_skip_swap = true; /* W29：不 swap 陈旧/黑帧 */
              }
              if (skia_drew && gpu_fresh && gpu_ok)
                  gpu_frame_free_staging(&gf);
              if (skia_drew) {
                  w45_skia_drew = true;
                  gl_stage_set(3); /* W33 swap */
                  int64_t w45_t0 = now_ns();
                  swapBuffers(dpy, surf);
                  int64_t w46_swap_done = now_ns();
                  uint64_t w46_swap_cost =
                      (uint64_t)(w46_swap_done - w45_t0);
                  w45_swap_ns += w46_swap_cost;
                  if (w46_swap_cost > w46_swap_max_ns)
                      w46_swap_max_ns = w46_swap_cost;
                  if (w46_last_swap_ns) {
                      int64_t gap = w46_swap_done - w46_last_swap_ns;
                      if (gap > 0 && gap < 25000000ll) {
                          w46_gap_n++;
                          w47_gap_b[gap < 6500000ll ? 0 :
                                    gap <= 10000000ll ? 1 :
                                    gap < 14000000ll ? 2 :
                                    gap <= 19000000ll ? 3 : 4]++;
                          int64_t lo = tl_vsync120_enabled()
                              ? 6500000ll : 14000000ll;
                          int64_t hi = tl_vsync120_enabled()
                              ? 10000000ll : 19000000ll;
                          if (gap >= lo && gap <= hi) w46_gap_ok++;
                      }
                  }
                  w46_last_swap_ns = w46_swap_done;
                  if (++w45_swaps % 240 == 0) {
                      double w47_rate = 0;
                      if (w47_rate_t0 && w46_swap_done > w47_rate_t0)
                          w47_rate = (double)(w45_swaps - w47_rate_s0)
                              * 1e9 / (double)(w46_swap_done - w47_rate_t0);
                      tl_log_line("present-0a894934: swaps=%llu swapRate=%.1f fpsSrc=swaps swapMsAvg=%.3f swapMaxMs=%.3f gapOk=%llu/%llu gapHist=%llu,%llu,%llu,%llu,%llu paceSkip=%llu mcSkip=%llu vsync120=%d",
                                  (unsigned long long)w45_swaps, w47_rate,
                                  (double)w45_swap_ns / 1e6 / (double)w45_swaps,
                                  (double)w46_swap_max_ns / 1e6,
                                  (unsigned long long)w46_gap_ok,
                                  (unsigned long long)w46_gap_n,
                                  (unsigned long long)w47_gap_b[0],
                                  (unsigned long long)w47_gap_b[1],
                                  (unsigned long long)w47_gap_b[2],
                                  (unsigned long long)w47_gap_b[3],
                                  (unsigned long long)w47_gap_b[4],
                                  (unsigned long long)w45_pace_skip,
                                  (unsigned long long)w45_mc_skip,
                                  tl_vsync120_enabled());
                      w47_rate_t0 = w46_swap_done;
                      w47_rate_s0 = w45_swaps;
                  }
                  atomic_fetch_add(&gl_swaps, 1);
                  atomic_fetch_add(&A.frames, 1);
                  gl_stage_set(0);
              }
          } else if (skia_newer) {
              /* 底图已出现：本 Skia 帧丢弃并锁存，ui 路径画底图+UI。
               * W29 同源收尾：已有 Skia 帧上屏（ov 纹理陈旧）且本轮
               * 无 app 新帧时本轮不 swap，避免陈旧 UI 盖底图/倒退；
               * 下一 present 留底帧带底图整帧更新。无 last（从未
               * 上屏）或 app 已画新帧时照常 ui 路径 swap。 */
              if (&skb_present_resolved) skb_present_resolved(sf.seq);
              skb_picture_unref(sf.pic);
              if (skia_has_last) {
                  skb_picture_unref(skia_last.pic);
                  skia_has_last = false;
                  if (!drew && !app_fresh) skia_skip_swap = true;
              }
              if (&skb_session_mode &&
                  skb_session_mode() == SKB_MODE_SKIA)
                  skb_session_latch_fallback(SKB_LATCH_UNDERLAY);
          }
          if (skia_skip_swap) {
            /* W29：保留 front buffer 上一完整帧；只排空 staging，
             * 不 clear/不画陈旧纹理/不 swap。下一 present 更新。 */
            if (gpu_fresh && gpu_ok) gpu_frame_free_staging(&gf);
          } else if (!skia_drew) {
            gl_stage_set(4); /* W34 draw */
            if (&skb_gl_note_external) skb_gl_note_external(); /* W40 ui GL */
            MAKE_CURRENT(ui);
            gpu_gl_drain_evictions();
            if (!app) { clearColor(0, 0, 0, tl_web_any_visible() && !app_frame_on() ? 0 : 1); clear(0x4000); }     /* web views show through from under the screen */
            if (!app) app_frame_draw(&appov, &appup, disp_w(), disp_h());
            if (gpu_fresh && gpu_ok && gpu_newer) {
                if (gpu_gl_draw_frame(&gf, disp_w(), disp_h())) {
                    gpu_frame_free_staging(&gf);
                    GC2.last = gf;
                    GC2.has_last = true;
                } else {
                    /* 绘制 GL 错误：部分条目可能已画进帧缓冲，先 clear
                     * + 重画 app 帧，再画重构帧，绝不双重合成变暗；
                     * 本会话回退 CPU，ov_stale 已由重构标记。 */
                    bool recon_ok = gpu_gl_reconstruct_to_overlay(&gf, &ov);
                    clearColor(0, 0, 0, tl_web_any_visible() && !app_frame_on() ? 0 : 1);
                    clear(0x4000);
                    if (!app) app_frame_draw(&appov, &appup, disp_w(), disp_h());
                    if (recon_ok) ov_draw(&ov, disp_w(), disp_h());
                    gpu_frame_free_staging(&gf);
                    GC2.has_last = false;
                }
            } else if (GC2.has_last && GC2.ready && !cpu_newer) {
                /* app GL 重画场景后，UI 合成帧从纹理重绘（免上传） */
                if (!gpu_gl_draw_frame(&GC2.last, disp_w(), disp_h())) {
                    /* 重绘绘制错误：部分条目已进帧缓冲，clear 后画
                     * 基础纹理（完整旧帧）代替残缺帧；标记 ov_stale
                     * 让下一 CPU 帧整帧上传，本会话回退 CPU。 */
                    GC2.has_last = false;
                    GC2.ov_stale = true;
                    clearColor(0, 0, 0, tl_web_any_visible() && !app_frame_on() ? 0 : 1);
                    clear(0x4000);
                    if (!app) app_frame_draw(&appov, &appup, disp_w(), disp_h());
                    if (tl_ui_has_frame()) ov_draw(&ov, disp_w(), disp_h());
                }
            } else if (tl_ui_has_frame()) ov_draw(&ov, disp_w(), disp_h());
            if (gpu_fresh && gpu_ok && !gpu_newer) gpu_frame_free_staging(&gf);
            gl_stage_set(3); /* W33 swap */
            swapBuffers(dpy, surf);
            atomic_fetch_add(&gl_swaps, 1);
            atomic_fetch_add(&A.frames, 1);
            gl_stage_set(0);
          }
        } else if (gpu_fresh && gpu_ok) {
            gpu_frame_free_staging(&gf);
        }
        /* 空闲轮次也排空淘汰（帧被丢弃/暂停后队列有残留时）：
         * 只在待删数与上次保留数不同时切 context，保留通知
         * （上一帧在用）不会让空闲轮次每轮空转。 */
        if (!drew && !fresh && !gpu_fresh && !skia_fresh) {
            int pending_evict = tl_gpu_comp_evict_pending_count();
            if (pending_evict > 0 && pending_evict != GC2.evict_retained) {
                MAKE_CURRENT(ui);
                gpu_gl_drain_evictions();
            }
        }
        /* W18 pace 120Hz; W40 event-driven when Skia is the
         * presenter and this round drew nothing: block on the
         * present queue (submit wakes instantly) instead of
         * polling every 8.33ms -- W39 takeCalls=6480 for 1033
         * hits, and frames waited up to a full interval after
         * submit. Timeout = pace interval keeps heartbeat,
         * cpu/gpu/app polling and watchdog ages identical. */
        /* W43 event-driven present (120 experiment on): after
         * a Skia swap, loop immediately to take the next frame
         * instead of sleeping to an unaligned 120Hz grid --
         * W42 drop was 9.6% with replay+flush only 2.72ms, so
         * the pacing sleep, not rendering, overwrote frames in
         * the latest-wins queue. Idle rounds block on the
         * present queue (submit wakes instantly, 8ms timeout
         * keeps heartbeat/polling), never busy-spin. With the
         * experiment off the W40 pacing is unchanged. */
        if (tl_vsync120_enabled() && skia_gl && w45_skia_drew) {
            w45_pace_skip++;
            next = now_ns();
        } else if (tl_vsync120_enabled() && skia_gl && !drew &&
                   !fresh && !gpu_fresh && !skia_fresh &&
                   &skb_present_wait) {
            skb_present_wait(8);
            next = now_ns();
        } else {
            next += 1000000000ll / 120;
            int64_t late = now_ns() - next;
            if (late > 100000000ll) next = now_ns();
            else if (late < 0) {
                if (skia_gl && !drew && !fresh && !gpu_fresh &&
                    !skia_fresh && &skb_present_wait) {
                    int wait_ms = (int)((-late) / 1000000);
                    if (wait_ms < 1) wait_ms = 1;
                    if (wait_ms > 9) wait_ms = 9;
                    skb_present_wait(wait_ms);
                } else {
                    struct timespec ts = { 0, (long)(-late) };
                    nanosleep(&ts, NULL);
                }
            }
        }
    }
    atomic_store(&gl_alive, false);
    gl_stage_set(0);
    return NULL;
}

/* ================================================================== the driver */

static uint32_t rd32le(const uint8_t *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }
static uint16_t rd16le(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static bool pool_str(const uint8_t *pool, size_t sz, uint32_t idx, char *out, size_t n)
{
    uint32_t count = rd32le(pool + 8), flags = rd32le(pool + 16), strings = rd32le(pool + 20);
    if (idx >= count) return false;
    uint32_t off = rd32le(pool + 28 + 4 * idx);
    const uint8_t *p = pool + strings + off;
    if (p >= pool + sz) return false;
    if (flags & 0x100) {                                       /* UTF-8 */
        if (*p & 0x80) p += 2; else p++;
        size_t len = *p; if (*p & 0x80) { len = ((size_t)(p[0] & 0x7f) << 8) | p[1]; p += 2; } else p++;
        snprintf(out, n, "%.*s", (int)len, (const char *)p);
    } else {
        size_t len = rd16le(p); p += 2;
        size_t k = 0;
        for (size_t i = 0; i < len && k + 1 < n; i++) { uint16_t c = rd16le(p + 2 * i); out[k++] = c < 0x80 ? (char)c : '?'; }
        out[k] = 0;
    }
    return true;
}

/* The launcher activity and package, from the binary manifest. */
bool tl_javaapp_manifest(const char *apk, char *pkg, size_t pn, char *activity, size_t an, char *application, size_t apn)
{
    tl_zip z; char err[160];
    if (!tl_zip_open(&z, apk, err, sizeof(err))) return false;
    bool ok = false;
    const tl_zip_entry *e = tl_zip_find(&z, "AndroidManifest.xml");
    const uint8_t *d; size_t len; bool owned = false;
    char act[260] = "", found[260] = "", app[260] = "";
    if (application && apn) application[0] = 0;
    if (e && tl_zip_data(&z, e, 8u << 20, &d, &len, &owned, err, sizeof(err)) && len > 8 && rd16le(d) == 0x0003) {
        const uint8_t *pool = NULL; size_t psz = 0;
        const uint8_t *resmap = NULL; uint32_t nres = 0;              /* string index -> attribute resource id */
        for (size_t off = rd16le(d + 2); off + 8 <= len; ) {
            uint16_t type = rd16le(d + off); uint32_t size = rd32le(d + off + 4);
            if (size < 8 || off + size > len) break;
            if (type == 0x0001) { pool = d + off; psz = size; }
            else if (type == 0x0180) { resmap = d + off + rd16le(d + off + 2); nres = (size - rd16le(d + off + 2)) / 4; }
            else if (type == 0x0102 && pool && size >= 36) {
                const uint8_t *el = d + off;
                char name[64] = "";
                pool_str(pool, psz, rd32le(el + 20), name, sizeof(name));
                uint16_t astart = rd16le(el + 24), asize = rd16le(el + 26), acount = rd16le(el + 28);
                for (unsigned i = 0; i < acount; i++) {
                    const uint8_t *at = el + 16 + astart + (size_t)i * asize;
                    char an2[64] = "", av[260] = "";
                    uint32_t ni = rd32le(at + 4);
                    if (!pool_str(pool, psz, ni, an2, sizeof(an2))) continue;
                    /* a shrunk manifest keeps only the attribute's resource id (PayPal's): name and targetActivity by id */
                    if (!an2[0] && resmap && ni < nres) {
                        uint32_t id = rd32le(resmap + 4 * ni);
                        if (id == 0x01010003) snprintf(an2, sizeof(an2), "name"); else if (id == 0x01010202) snprintf(an2, sizeof(an2), "targetActivity");
                    }
                    if (rd32le(at + 8) != 0xFFFFFFFFu) pool_str(pool, psz, rd32le(at + 8), av, sizeof(av));
                    if (!strcmp(name, "manifest") && !strcmp(an2, "package")) snprintf(pkg, pn, "%s", av);
                    if (!strcmp(name, "application") && !strcmp(an2, "name")) snprintf(app, sizeof(app), "%s", av);
                    if ((!strcmp(name, "activity") || !strcmp(name, "activity-alias")) && !strcmp(an2, "name")) snprintf(act, sizeof(act), "%s", av);
                    if (!strcmp(name, "activity-alias") && !strcmp(an2, "targetActivity")) snprintf(act, sizeof(act), "%s", av);
                    if (!strcmp(name, "category") && !strcmp(an2, "name") && !strcmp(av, "android.intent.category.LAUNCHER") && act[0] && !found[0]) snprintf(found, sizeof(found), "%s", act);
                }
            }
            off += size;
        }
    }
    if (found[0]) {
        if (found[0] == '.') snprintf(activity, an, "%s%s", pkg, found);
        else if (!strchr(found, '.')) snprintf(activity, an, "%s.%s", pkg, found);
        else snprintf(activity, an, "%s", found);
        ok = true;
    }
    /* the app's Application subclass, created and its onCreate run before any activity */
    if (app[0] && application && apn) {
        if (app[0] == '.') snprintf(application, apn, "%s%s", pkg, app);
        else if (!strchr(app, '.')) snprintf(application, apn, "%s.%s", pkg, app);
        else snprintf(application, apn, "%s", app);
    }
    if (owned) free((void *)d);
    tl_zip_close(&z);
    return ok;
}

/* The pending exception's stack trace, through android.util.Log, line by line; the exception is cleared. */
static void log_pending_stack(void)
{
    jobj *e = tl_jni_pending_object();
    if (!e) return;
    tl_jni_clear();
    jvalue a[1] = { L(e) }, r;
    if (!tl_dvm_call_static("android/util/Log", "getStackTraceString", "(Ljava/lang/Throwable;)Ljava/lang/String;", a, &r)) { tl_jni_clear(); return; }
    const char *t = tl_jni_string(r.l);
    while (t && *t) {
        const char *nl = strchr(t, '\n');
        int len = nl ? (int)(nl - t) : (int)strlen(t);
        tl_log_line("javaapp:   %.*s", len, t);
        t = nl ? nl + 1 : NULL;
    }
}

static void *app_main(void *arg)
{
    void tl_thread_altstack(void); tl_thread_altstack();
    (void)arg;
    pthread_setname_np("main");
    /* W40: Java main thread produces every frame. */
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    jvalue r;
    bool ok = false;
    if (tl_dvm_defines_class("husk/AppRunner")) {
        jvalue a[2] = { L(dvm_new_string_utf8(A.activity)), L(A.application[0] ? dvm_new_string_utf8(A.application) : NULL) };
        ok = tl_dvm_call_static("husk/AppRunner", "run", "(Ljava/lang/String;Ljava/lang/String;)V", a, &r);
    } else if (tl_dvm_defines_class("android/app/ActivityThread")) {
        tl_log_line("javaapp: AOSP ActivityThread on the boot path");
        jobj *args = tl_jni_new_obj_array(tl_jni_class("java/lang/String"), 0);
        jvalue a[1] = { L(args) };
        ok = tl_dvm_call_static("android/app/ActivityThread", "main", "([Ljava/lang/String;)V", a, &r);
    } else {
        tl_log_line("javaapp: no AppRunner and no ActivityThread on the boot path");
    }
    if (!ok) {
        char buf[800];
        tl_log_line("javaapp: the app's main thread ended with %s", tl_dvm_describe_pending(buf, sizeof(buf)) ? buf : "?");
        log_pending_stack();
        atomic_store(&A.ended, true);
    }
    return NULL;
}

/* An empty file in the native library directory for each library the APKs carry: ClassLoader.findLibrary() and File.exists() checks
 * find it (Unity asks the class loader where libil2cpp is), while loading still takes the library from the APK by its name. */
static void stub_lib(const char *name, uint64_t size, void *dir)
{
    (void)size;
    char p[1400]; snprintf(p, sizeof(p), "%s/%s", (const char *)dir, name);
    struct stat st;
    if (stat(p, &st) != 0) { int fd = open(p, O_CREAT | O_WRONLY, 0755); if (fd >= 0) close(fd); }
}

bool tl_javaapp_start(const tl_javaapp_config *cfg)
{
    atomic_store(&A.ended, false);
    atomic_store(&A.paused, false);
    atomic_store(&A.frames, 0);
    in_diag_reset("javaapp-start");
    /* B4: also clear Java-side sIn* at start (not only stop), in
     * case a session starts without a prior stop in this process.
     * First start: class not defined yet, counters are already 0. */
    { jvalue r;
      if (tl_dvm_defines_class("husk/AppRunner"))
          tl_dvm_call_static("husk/AppRunner", "resetSession", "()V", NULL, &r); }
    pthread_mutex_lock(&A.q_lock); A.qn = 0; pthread_mutex_unlock(&A.q_lock);
    A.gl_view = NULL; A.gl_renderer = NULL; A.content = NULL; A.gl_started = false;
    /* stores into a library's executable view (data sharing a page with its code, as Unity's does) go through the writable one */
    { void tl_codewrite_enable(void); tl_codewrite_enable(); }
    A.cfg = *cfg;
    atomic_store(&g_disp_w, cfg->display_width);
    atomic_store(&g_disp_h, cfg->display_height);
    snprintf(A.apk, sizeof(A.apk), "%s", cfg->apk_path);
    /* JIT-less mode: LuaJIT (LÖVE games) runs its interpreter, as the SDL driver already has it do */
    if (getenv("TL_NO_XMEM")) { void tl_luajit_interpreter_only(void); tl_luajit_interpreter_only(); }
    /* an app whose manifest needs OpenGL ES 3.1 or 3.2 is told the driver has it (ANGLE over Metal stops at 3.0; the shim writes
       its 310/320 es shaders down), as it would otherwise refuse to start */
    { int tl_manifest_gles(const char *); void tl_egl_es3_claim(int); int gv = tl_manifest_gles(cfg->apk_path);
      if (gv >= 0x30001) { tl_egl_es3_claim(gv & 0xffff); tl_log_line("egl: the manifest asks for OpenGL ES 3.%d: the driver is described so", gv & 0xffff); } }
    /* the data folder as its canonical path: apps check where a file lands with getCanonicalPath() against getFilesDir() or
       getExternalFilesDir() (Sims FreePlay's zip-slip guard refused all its game data), and on iOS the container is /var/...,
       which is /private/var/... once resolved */
    mkdir(cfg->data_dir, 0755);
    /* ...unless that path has a space, which an Android data path never has: Qt splits its library list on them (a Mac volume
       name has one) */
    { char canon[PATH_MAX]; snprintf(A.data, sizeof(A.data), "%s", realpath(cfg->data_dir, canon) && !strchr(canon, ' ') ? canon : cfg->data_dir); }
    snprintf(A.ext, sizeof(A.ext), "%s/sdcard", A.data);
    snprintf(A.fwres, sizeof(A.fwres), "%s", cfg->framework_res ? cfg->framework_res : "");
    for (int i = 0; i < 4; i++) A.insets[i] = cfg->insets[i];
    mkdir(A.data, 0755); mkdir(A.ext, 0755);
    if (!tl_javaapp_manifest(cfg->apk_path, A.pkg, sizeof(A.pkg), A.activity, sizeof(A.activity), A.application, sizeof(A.application))) {
        /* a feature split can declare the launcher (Chromium's: the "chrome" split has the Main alias) */
        const char *tl_ld_queued_split(int i);
        bool got = false;
        for (int i = 0; !got && tl_ld_queued_split(i); i++) {
            char spkg[260] = "";
            got = tl_javaapp_manifest(tl_ld_queued_split(i), spkg, sizeof(spkg), A.activity, sizeof(A.activity), NULL, 0);
            if (got && !A.pkg[0]) snprintf(A.pkg, sizeof(A.pkg), "%s", spkg);
        }
        if (!got) { tl_log_line("javaapp: the manifest names no launcher activity"); return false; }
    }
    if (cfg->package_name && cfg->package_name[0]) snprintf(A.pkg, sizeof(A.pkg), "%s", cfg->package_name);
    husk_aosp_set_session(A.pkg, cfg->width, cfg->height);
    tl_log_line("javaapp: %s, launcher %s, application %s", A.pkg, A.activity, A.application[0] ? A.application : "(none)");
    tl_nwindow_configure(cfg->width, cfg->height, cfg->metal_layer);
    if (cfg->angle_egl && !tl_egl_init(cfg->angle_egl, cfg->angle_gles, cfg->frame_dir, cfg->frame_every)) return false;
    { void tl_set_data_dir(const char *dir); tl_set_data_dir(A.data); }
    /* the environment every Android process starts with (TrustedCertificateStore builds paths from ANDROID_DATA) */
    setenv("ANDROID_DATA", "/data", 0); setenv("ANDROID_ROOT", "/system", 0); setenv("ANDROID_STORAGE", "/storage", 0);
    setenv("EXTERNAL_STORAGE", "/sdcard", 0); setenv("ANDROID_ASSETS", "/system/app", 0); setenv("BOOTCLASSPATH", "", 0);
    if (!tl_ld_add_apk(cfg->apk_path)) return false;
    if (!tl_dvm_add_apk(cfg->apk_path)) return false;
    { char lib[1100]; snprintf(lib, sizeof(lib), "%s/lib", A.data); mkdir(lib, 0755); tl_ld_apk_libs(stub_lib, lib); }
    { pthread_attr_t rt; pthread_attr_init(&rt); pthread_attr_setstacksize(&rt, 64u << 20); A.gl_thread_started = pthread_create(&A.gl_thread, &rt, gl_main, NULL) == 0; }
    pthread_attr_t at; pthread_attr_init(&at); pthread_attr_setstacksize(&at, 256u << 20);
    A.app_started = pthread_create(&A.app_thread, &at, app_main, NULL) == 0;
    return A.app_started;
}

void tl_javaapp_stop(void)
{
    atomic_store(&A.ended, true);
    if (A.app_started) { pthread_join(A.app_thread, NULL); A.app_started = false; }
    if (A.gl_thread_started) { pthread_join(A.gl_thread, NULL); A.gl_thread_started = false; }
    A.gl_started = false;
    A.gl_view = NULL; A.gl_renderer = NULL; A.content = NULL;
    pthread_mutex_lock(&A.q_lock); A.qn = 0; pthread_mutex_unlock(&A.q_lock);
    in_diag_reset("javaapp-stop");
    jvalue r;
    if (tl_dvm_defines_class("husk/AppRunner")) tl_dvm_call_static("husk/AppRunner", "resetSession", "()V", NULL, &r);
    atomic_store(&A.ended, false);
    atomic_store(&A.paused, false);
    atomic_store(&A.frames, 0);
}

void tl_javaapp_touch(int phase, int id, float x, float y)
{
    union { float f; int32_t i; } fx, fy; fx.f = x; fy.f = y;
    long now = in_now_ms();
    long last_poll = atomic_load(&A.in_last_poll_ms);
    unsigned long seq = atomic_fetch_add(&A.in_enq, 1) + 1;
    if (phase == 0) atomic_fetch_add(&A.in_down, 1);
    else if (phase == 1) atomic_fetch_add(&A.in_move, 1);
    else if (phase == 2) atomic_fetch_add(&A.in_up, 1);
    else if (phase == 3) atomic_fetch_add(&A.in_cancel, 1);
    else if (phase == 5) atomic_fetch_add(&A.in_back, 1);
    atomic_store(&A.in_last_enq_ms, now);
    bool dropped = false; int depth = 0;
    pthread_mutex_lock(&A.q_lock);
    /* W40 backlog move coalescing, W42 threshold lowered:
     * W41 coalesced only 15 of 717 moves (threshold was 4
     * queued events; qmax was 5) while Java frame work
     * (~14ms) spans ~2 touch intervals at 120Hz, so stale
     * moves were dispatched sequentially through Compose
     * gesture handling. Now any tail move for the same
     * pointer that Java has not yet polled is replaced by
     * the latest coords; down/up/cancel are never merged
     * and the total scroll delta is preserved (latest
     * position vs last dispatched). */
    if (phase == 1 && A.qn >= 4 &&
        A.q[A.qn - 4] == 1 && A.q[A.qn - 3] == id) {
        A.q[A.qn - 2] = fx.i; A.q[A.qn - 1] = fy.i;
        atomic_fetch_add(&A.in_coalesced, 1);
    } else if (A.qn + 4 <= 4096) { A.q[A.qn++] = phase; A.q[A.qn++] = id; A.q[A.qn++] = fx.i; A.q[A.qn++] = fy.i; }
    else dropped = true;
    depth = A.qn / 4;
    pthread_mutex_unlock(&A.q_lock);
    if (depth > atomic_load(&A.in_qmax)) atomic_store(&A.in_qmax, depth);
    if (dropped) atomic_fetch_add(&A.in_drop, 1);
    /* W32: log tap boundaries (not moves), queue drops, and a
     * main-thread stall signature: touch enqueued long after the
     * last Java pollInput. Same log timeline as gpu-skia. */
    if (phase == 0 || phase == 2 || phase == 3 || phase == 5 || dropped)
        tl_log_line("input: enq session=%lu seq=%lu phase=%d id=%d x=%.0f y=%.0f depth=%d drop=%d sincePollMs=%ld enq=%lu down=%lu up=%lu cancel=%lu move=%lu back=%lu poll=%lu drained=%lu qmax=%d frames=%lu coalesced=%lu",
                    atomic_load(&A.in_session), seq, phase, id, x, y,
                    depth, dropped ? 1 : 0,
                    last_poll ? now - last_poll : -1L,
                    atomic_load(&A.in_enq), atomic_load(&A.in_down),
                    atomic_load(&A.in_up), atomic_load(&A.in_cancel),
                    atomic_load(&A.in_move), atomic_load(&A.in_back),
                    atomic_load(&A.in_poll), atomic_load(&A.in_drained),
                    atomic_load(&A.in_qmax), atomic_load(&A.frames),
                    atomic_load(&A.in_coalesced));
    if ((phase == 0 || phase == 5) && last_poll && now - last_poll > 2000)
        tl_log_line("input: STALL session=%lu seq=%lu main thread not polling input for %ldms depth=%d frames=%lu (Java main thread blocked or looper stopped)",
                    atomic_load(&A.in_session), seq, now - last_poll,
                    depth, atomic_load(&A.frames));
}
void tl_javaapp_key(int code, bool down) { tl_javaapp_touch(4, code, down ? 1e-45f : 0.0f, 0); }
void tl_javaapp_back(void) { tl_javaapp_touch(5, 0, 0, 0); }
void tl_javaapp_set_paused(bool p)
{
    if (atomic_exchange(&A.paused, p) != p) tl_javaapp_touch(6, p ? 1 : 0, 0, 0);     /* the activity pauses and resumes with the host */
}
unsigned long tl_javaapp_frames(void) { return atomic_load(&A.frames); }
bool tl_javaapp_ended(void) { return atomic_load(&A.ended); }
