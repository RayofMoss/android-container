/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_privilege_bridge.c — w71 Shizuku/root sandbox
 * simulation: switch state, proof counters, the elevated
 * fake-command set (su / Shizuku newProcess), and the
 * husk.Privilege Java natives.
 *
 * Honest boundary: there is no privileged process and no iOS
 * escape. "Root" is uid=0 semantics inside the guest sandbox
 * (su answers, file commands resolve into guest data);
 * "Shizuku" is a local binder service in the guest process.
 * Commands outside the answered set fail with 127, they are
 * not silently pretended to have run.
 */
#define _DARWIN_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#include "apkcontainer_privilege.h"
#include "husk-tl-dvm-internal.h"
#include "husk-tl-jni.h"
#include "husk-tl-servicemanager.h"

#include <dirent.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

void tl_log_line(const char *fmt, ...);
const char *tl_path_resolve(const char *path, char *buf, size_t n);
const char *tl_data_dir(void);
int tl_property_get(const char *name, char *value);
size_t tl_property_list(char *buf, size_t n);
void *apkcontainer_binder_proxy(unsigned handle);

static atomic_int g_flags; /* bit0 shizuku, bit1 root */
static atomic_ulong g_ping, g_auth, g_process, g_su;
static atomic_ulong g_attach, g_user_service;

void apkcontainer_set_privilege(bool shizuku, bool root)
{
    atomic_store(&g_flags, (shizuku ? 1 : 0) | (root ? 2 : 0));
    tl_log_line("privilege: shizuku=%d root=%d src=0a894934",
                shizuku ? 1 : 0, root ? 1 : 0);
}

int apkcontainer_privilege_flags(void) { return atomic_load(&g_flags); }
bool apkcontainer_shizuku_enabled(void)
{
    return (atomic_load(&g_flags) & 1) != 0;
}
bool apkcontainer_root_enabled(void)
{
    return (atomic_load(&g_flags) & 2) != 0;
}

void apkcontainer_privilege_log_proof(void)
{
    int f = atomic_load(&g_flags);
    tl_log_line("privilege: shizuku=%d root=%d ping=%lu auth=%lu "
                "process=%lu su=%lu attach=%lu userService=%lu "
                "src=0a894934",
                f & 1, (f >> 1) & 1,
                atomic_load(&g_ping), atomic_load(&g_auth),
                atomic_load(&g_process), atomic_load(&g_su),
                atomic_load(&g_attach),
                atomic_load(&g_user_service));
}

void apkcontainer_privilege_note(const char *kind)
{
    if (!kind) return;
    if (!strcmp(kind, "ping")) atomic_fetch_add(&g_ping, 1);
    else if (!strcmp(kind, "auth")) atomic_fetch_add(&g_auth, 1);
    else if (!strcmp(kind, "process"))
        atomic_fetch_add(&g_process, 1);
    else if (!strcmp(kind, "su")) atomic_fetch_add(&g_su, 1);
    else if (!strcmp(kind, "attach"))
        atomic_fetch_add(&g_attach, 1);
    else if (!strcmp(kind, "userService"))
        atomic_fetch_add(&g_user_service, 1);
    else return;
    apkcontainer_privilege_log_proof();
}

/* ------------------------------------------------ commands */

static void appendf(char *buf, size_t cap, const char *fmt, ...)
{
    if (!buf || !cap) return;
    size_t len = strlen(buf);
    if (len + 1 >= cap) return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf + len, cap - len, fmt, ap);
    va_end(ap);
}

static const char *base_name(const char *p)
{
    const char *s = strrchr(p, '/');
    return s ? s + 1 : p;
}

static void id_line(int uid, char *out, size_t cap)
{
    if (uid == 0)
        appendf(out, cap,
                "uid=0(root) gid=0(root) groups=0(root) "
                "context=u:r:su:s0\n");
    else if (uid == 2000)
        appendf(out, cap,
                "uid=2000(shell) gid=2000(shell) "
                "groups=2000(shell),1004(input),1007(log),"
                "1011(adb),1015(sdcard_rw),1028(sdcard_r),"
                "1078(ext_data_rw),1079(ext_obb_rw),3001(net_bt_admin),"
                "3002(net_bt),3003(inet),3006(net_bw_stats),"
                "3009(readproc),3011(uhid) context=u:r:shell:s0\n");
    else
        appendf(out, cap,
                "uid=10001(u0_a1) gid=10001(u0_a1) "
                "groups=10001(u0_a1),3003(inet),9997(everybody),"
                "20001(u0_a1_cache),50001(all_a1)\n");
}

static bool is_su_path(const char *p)
{
    static const char *const paths[] = {
        "su", "/system/xbin/su", "/system/bin/su", "/sbin/su",
        "/su/bin/su", "/system/sbin/su", "/vendor/bin/su",
        "/data/local/xbin/su", "/data/local/bin/su",
        "/system/xbin/busybox", NULL
    };
    for (int i = 0; paths[i]; i++)
        if (!strcmp(p, paths[i])) return true;
    return false;
}

static bool cmd_ls(char **argv, int argc, char *out, size_t cap,
                   char *err, size_t ecap, int *code)
{
    const char *path = NULL;
    bool all = false, longs = false;
    for (int i = 1; i < argc; i++) {
        if (argv[i][0] == '-' && argv[i][1]) {
            if (strchr(argv[i], 'a')) all = true;
            if (strchr(argv[i], 'l')) longs = true;
        } else if (!path) path = argv[i];
    }
    if (!path) path = "/data";
    /* Virtual system dirs a root checker lists. */
    if (!strcmp(path, "/system/xbin") ||
        !strcmp(path, "/system/bin") || !strcmp(path, "/sbin")) {
        if (apkcontainer_root_enabled())
            appendf(out, cap, longs
                    ? "-rwsr-xr-x 1 root root 0 su\n"
                    : "su\n");
        *code = 0;
        return true;
    }
    char buf[1200];
    const char *real = tl_path_resolve(path, buf, sizeof(buf));
    struct stat st;
    if (!real || !real[0] || stat(real, &st) != 0) {
        appendf(err, ecap, "ls: %s: No such file or directory\n",
                path);
        *code = 1;
        return true;
    }
    if (!S_ISDIR(st.st_mode)) {
        appendf(out, cap, "%s\n", path);
        *code = 0;
        return true;
    }
    DIR *d = opendir(real);
    if (!d) {
        appendf(err, ecap, "ls: %s: Permission denied\n", path);
        *code = 1;
        return true;
    }
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!all && e->d_name[0] == '.') continue;
        if (longs) {
            char full[1400];
            snprintf(full, sizeof(full), "%s/%s", real, e->d_name);
            struct stat fst;
            long long size = stat(full, &fst) == 0
                                 ? (long long)fst.st_size : 0;
            appendf(out, cap, "%s 1 root root %lld %s\n",
                    (stat(full, &fst) == 0 && S_ISDIR(fst.st_mode))
                        ? "drwxr-xr-x" : "-rw-r--r--",
                    size, e->d_name);
        } else {
            appendf(out, cap, "%s\n", e->d_name);
        }
    }
    closedir(d);
    *code = 0;
    return true;
}

static bool cmd_cat(char **argv, int argc, char *out, size_t cap,
                    char *err, size_t ecap, int *code)
{
    if (argc < 2) { *code = 1; return true; }
    *code = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "/proc/self/status")) {
            appendf(out, cap,
                    "Name:\tapp_process64\nUid:\t0\t0\t0\t0\n");
            continue;
        }
        char buf[1200];
        const char *real = tl_path_resolve(argv[i], buf, sizeof(buf));
        FILE *f = real && real[0] ? fopen(real, "rb") : NULL;
        if (!f) {
            appendf(err, ecap, "cat: %s: No such file or directory\n",
                    argv[i]);
            *code = 1;
            continue;
        }
        size_t len = strlen(out);
        if (len + 1 < cap) {
            size_t got = fread(out + len, 1, cap - len - 1, f);
            out[len + got] = 0;
        }
        fclose(f);
    }
    return true;
}

bool apkcontainer_privilege_exec(char **argv, int argc, int uid,
                                 char *out, size_t out_cap,
                                 char *err, size_t err_cap,
                                 int *code)
{
    *code = 0;
    if (out_cap) out[0] = 0;
    if (err_cap) err[0] = 0;
    if (argc <= 0 || !argv[0] || !argv[0][0]) return false;
    const char *prog = base_name(argv[0]);
    bool elevated = uid == 0 || uid == 2000;

    /* su itself: only when the root switch is on. When off the
     * caller keeps the w56 answer (exit 1, nothing found). */
    if (is_su_path(argv[0]) && !strcmp(prog, "su")) {
        if (!apkcontainer_root_enabled()) return false;
        apkcontainer_privilege_note("su");
        /* su [-c cmd] / su root -c cmd / su 0 cmd / su -v */
        const char *cmd = NULL;
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "-v") ||
                !strcmp(argv[i], "--version")) {
                appendf(out, out_cap, "3.2.0:CONTAINER\n");
                return true;
            }
            if (!strcmp(argv[i], "-c") && i + 1 < argc) {
                /* join the rest, as a shell would receive it */
                static __thread char joined[2048];
                joined[0] = 0;
                for (int j = i + 1; j < argc; j++)
                    appendf(joined, sizeof(joined), "%s%s",
                            j > i + 1 ? " " : "", argv[j]);
                cmd = joined;
                break;
            }
            if (!strcmp(argv[i], "-") || !strcmp(argv[i], "-l") ||
                !strcmp(argv[i], "--login") ||
                !strcmp(argv[i], "root") || !strcmp(argv[i], "0") ||
                !strcmp(argv[i], "-s")) {
                if (!strcmp(argv[i], "-s")) i++; /* skip shell path */
                continue;
            }
            /* bare command words: su id / su 0 id */
            static __thread char joined[2048];
            joined[0] = 0;
            for (int j = i; j < argc; j++)
                appendf(joined, sizeof(joined), "%s%s",
                        j > i ? " " : "", argv[j]);
            cmd = joined;
            break;
        }
        if (!cmd) return true; /* interactive: caller feeds stdin */
        return apkcontainer_privilege_shell(cmd, 0, out, out_cap,
                                            err, err_cap, code);
    }
    if (!strcmp(prog, "busybox") && apkcontainer_root_enabled() &&
        argc >= 2) {
        return apkcontainer_privilege_exec(argv + 1, argc - 1, uid,
                                           out, out_cap, err,
                                           err_cap, code);
    }
    if ((!strcmp(prog, "sh") || !strcmp(prog, "bash") ||
         !strcmp(prog, "mksh")) &&
        argc >= 3 && !strcmp(argv[1], "-c")) {
        return apkcontainer_privilege_shell(argv[2], uid, out,
                                            out_cap, err, err_cap,
                                            code);
    }
    if (!strcmp(prog, "id")) { id_line(uid, out, out_cap); return true; }
    if (!strcmp(prog, "whoami")) {
        appendf(out, out_cap, "%s\n",
                uid == 0 ? "root" : uid == 2000 ? "shell" : "u0_a1");
        return true;
    }
    if (!strcmp(prog, "echo")) {
        for (int i = 1; i < argc; i++)
            appendf(out, out_cap, "%s%s", i > 1 ? " " : "", argv[i]);
        appendf(out, out_cap, "\n");
        return true;
    }
    if (!strcmp(prog, "true")) return true;
    if (!strcmp(prog, "false")) { *code = 1; return true; }
    if (!strcmp(prog, "uname")) {
        bool all = argc >= 2 && strchr(argv[1], 'a');
        bool rel = argc >= 2 && strchr(argv[1], 'r');
        bool mach = argc >= 2 && strchr(argv[1], 'm');
        if (all)
            appendf(out, out_cap,
                    "Linux localhost 6.1.75-android14-11 "
                    "#1 SMP PREEMPT aarch64 Toybox\n");
        else if (rel) appendf(out, out_cap, "6.1.75-android14-11\n");
        else if (mach) appendf(out, out_cap, "aarch64\n");
        else appendf(out, out_cap, "Linux\n");
        return true;
    }
    if (!strcmp(prog, "getprop")) {
        if (argc >= 2) {
            char v[92] = "";
            tl_property_get(argv[1], v);
            if (!v[0] && argc >= 3)
                snprintf(v, sizeof(v), "%s", argv[2]);
            appendf(out, out_cap, "%s\n", v);
        } else if (out_cap > 1) {
            tl_property_list(out, out_cap);
        }
        return true;
    }
    if (!strcmp(prog, "which") || !strcmp(prog, "command")) {
        int i = 1;
        if (!strcmp(prog, "command") && argc >= 2 &&
            !strcmp(argv[1], "-v")) i = 2;
        if (i >= argc) { *code = 1; return true; }
        const char *what = argv[i];
        if (!strcmp(what, "su")) {
            if (apkcontainer_root_enabled())
                appendf(out, out_cap, "/system/xbin/su\n");
            else *code = 1;
            return true;
        }
        static const char *const known[] = {
            "sh", "id", "echo", "ls", "cat", "getprop", "pm",
            "am", "settings", "dumpsys", "service", "cmd", NULL
        };
        for (int k = 0; known[k]; k++)
            if (!strcmp(what, known[k])) {
                appendf(out, out_cap, "/system/bin/%s\n", what);
                return true;
            }
        *code = 1;
        return true;
    }
    if (!elevated) return false;

    /* Elevated-only set (su -c / Shizuku newProcess). */
    if (!strcmp(prog, "ls"))
        return cmd_ls(argv, argc, out, out_cap, err, err_cap, code);
    if (!strcmp(prog, "cat"))
        return cmd_cat(argv, argc, out, out_cap, err, err_cap, code);
    if (!strcmp(prog, "pwd")) {
        appendf(out, out_cap, "%s\n", tl_data_dir());
        return true;
    }
    if (!strcmp(prog, "env") || !strcmp(prog, "printenv")) {
        appendf(out, out_cap,
                "ANDROID_ROOT=/system\nANDROID_DATA=/data\n"
                "PATH=/system/xbin:/system/bin\n"
                "USER=%s\nHOME=/data\n",
                uid == 0 ? "root" : "shell");
        return true;
    }
    if (!strcmp(prog, "mount")) {
        appendf(out, out_cap,
                "/dev/block/dm-0 on / type ext4 (ro,seclabel)\n"
                "tmpfs on /dev type tmpfs (rw,seclabel)\n");
        return true;
    }
    if (!strcmp(prog, "pm")) {
        if (argc >= 3 && !strcmp(argv[1], "list") &&
            !strcmp(argv[2], "packages")) {
            /* only what the container can honestly name */
            appendf(out, out_cap, "package:android\n");
            return true;
        }
        if (argc >= 2 && !strcmp(argv[1], "path")) {
            *code = 1;
            return true;
        }
        appendf(err, err_cap, "pm: unsupported in container\n");
        *code = 1;
        return true;
    }
    if (!strcmp(prog, "settings")) {
        if (argc >= 4 && !strcmp(argv[1], "get")) {
            appendf(out, out_cap, "null\n");
            return true;
        }
        appendf(err, err_cap, "settings: unsupported in container\n");
        *code = 1;
        return true;
    }
    if (!strcmp(prog, "service")) {
        if (argc >= 2 && !strcmp(argv[1], "list")) {
            char names[4096];
            int n = husk_sm_list(names, sizeof(names));
            appendf(out, out_cap, "Found %d services:\n", n);
            char *save = NULL;
            int idx = 0;
            for (char *t = strtok_r(names, "\n", &save); t;
                 t = strtok_r(NULL, "\n", &save))
                appendf(out, out_cap, "%d\t%s: []\n", idx++, t);
            if (apkcontainer_shizuku_enabled())
                appendf(out, out_cap, "%d\tshizuku: []\n", idx);
            return true;
        }
        appendf(err, err_cap, "service: unsupported in container\n");
        *code = 1;
        return true;
    }
    if (!strcmp(prog, "dumpsys") || !strcmp(prog, "cmd") ||
        !strcmp(prog, "am")) {
        appendf(err, err_cap,
                "%s: not available in container sandbox\n", prog);
        *code = 1;
        return true;
    }
    if (!strcmp(prog, "exit")) {
        *code = argc >= 2 ? atoi(argv[1]) : 0;
        return true;
    }
    appendf(err, err_cap, "%s: not found\n", prog);
    *code = 127;
    return true;
}

/* Split a shell line on ; and && outside quotes, tokenize each
 * part with simple single/double quote handling. Pipes and
 * redirection are not simulated: a part containing them is
 * answered 127 rather than pretended. */
bool apkcontainer_privilege_shell(const char *line, int uid,
                                  char *out, size_t out_cap,
                                  char *err, size_t err_cap,
                                  int *code)
{
    *code = 0;
    if (out_cap) out[0] = 0;
    if (err_cap) err[0] = 0;
    if (!line) return false;
    char buf[4096];
    snprintf(buf, sizeof(buf), "%s", line);
    bool any = false;
    char *p = buf;
    while (*p) {
        /* one segment up to ; or && outside quotes */
        char *seg = p;
        char quote = 0;
        while (*p) {
            if (quote) {
                if (*p == quote) quote = 0;
            } else if (*p == '\'' || *p == '"') quote = *p;
            else if (*p == ';') break;
            else if (*p == '&' && p[1] == '&') break;
            p++;
        }
        char saved = *p;
        int adv = saved == '&' ? 2 : saved == ';' ? 1 : 0;
        *p = 0;
        /* tokenize seg */
        char *argv[32];
        int argc = 0;
        char *q = seg;
        while (*q && argc < 31) {
            while (*q == ' ' || *q == '\t') q++;
            if (!*q) break;
            if (*q == '\'' || *q == '"') {
                char qc = *q++;
                argv[argc++] = q;
                while (*q && *q != qc) q++;
                if (*q) *q++ = 0;
            } else {
                argv[argc++] = q;
                while (*q && *q != ' ' && *q != '\t') q++;
                if (*q) *q++ = 0;
            }
        }
        if (argc > 0) {
            any = true;
            bool bad = false;
            for (int i = 0; i < argc; i++)
                if (strpbrk(argv[i], "|><`$")) bad = true;
            char o[8192] = "", e[2048] = "";
            int c = 0;
            if (bad) {
                appendf(e, sizeof(e),
                        "sh: pipe/redirection not simulated "
                        "in container\n");
                c = 127;
            } else if (!apkcontainer_privilege_exec(
                           argv, argc, uid, o, sizeof(o), e,
                           sizeof(e), &c)) {
                appendf(e, sizeof(e), "%s: not found\n", argv[0]);
                c = 127;
            }
            appendf(out, out_cap, "%s", o);
            appendf(err, err_cap, "%s", e);
            *code = c;
            if (saved == '&' && c != 0) break;
        }
        if (!saved) break;
        p += adv;
    }
    return any;
}

/* ------------------------------------------------ Java natives */

#define NAT(fn) static bool fn(jobj *self, const jvalue *a, jvalue *ret)
static jvalue JI(int32_t v) { jvalue r; r.j = (uint32_t)v; return r; }
static jvalue JL(void *p) { jvalue r; r.j = 0; r.l = p; return r; }

NAT(P_flags)
{
    (void)self; (void)a;
    *ret = JI(apkcontainer_privilege_flags());
    return true;
}

NAT(P_note)
{
    (void)self;
    const char *kind = tl_jni_string(a[0].l);
    apkcontainer_privilege_note(kind ? kind : "");
    *ret = JI(0);
    return true;
}

NAT(P_logProof)
{
    (void)self; (void)a;
    apkcontainer_privilege_log_proof();
    *ret = JI(0);
    return true;
}

/* exec(String[] cmd, int uid) -> "code\x01stdout\x01stderr" */
NAT(P_exec)
{
    (void)self;
    jobj *arr = a[0].l;
    int uid = a[1].i;
    char *argv[32];
    char storage[32][512];
    int argc = 0;
    if (arr && arr->kind == TL_K_OBJ_ARRAY) {
        jobj **items = arr->oarr.v;
        for (uint32_t i = 0; i < arr->oarr.len && argc < 31; i++) {
            const char *s = items[i] ? tl_jni_string(items[i]) : "";
            snprintf(storage[argc], sizeof(storage[argc]), "%s",
                     s ? s : "");
            argv[argc] = storage[argc];
            argc++;
        }
    }
    static __thread char out[32768], err[8192], joined[40960];
    int code = 127;
    if (argc > 0)
        apkcontainer_privilege_exec(argv, argc, uid, out,
                                    sizeof(out), err, sizeof(err),
                                    &code);
    else {
        out[0] = 0;
        snprintf(err, sizeof(err), "empty command\n");
    }
    snprintf(joined, sizeof(joined), "%d\x01%s\x01%s", code, out,
             err);
    *ret = JL(dvm_new_string_utf8(joined));
    return true;
}

/* systemService(String name) -> IBinder proxy or null.
 * "shizuku" is answered in Java (local binder); everything
 * else forwards to the C ServiceManager table. */
NAT(P_systemService)
{
    (void)self;
    const char *name = tl_jni_string(a[0].l);
    *ret = JL(NULL);
    if (!name) return true;
    unsigned handle = husk_sm_get(name);
    if (handle) *ret = JL(apkcontainer_binder_proxy(handle));
    return true;
}

NAT(P_serviceList)
{
    (void)self; (void)a;
    char names[4096];
    husk_sm_list(names, sizeof(names));
    *ret = JL(dvm_new_string_utf8(names));
    return true;
}

static const struct { const char *name, *sig; dvm_native_fn fn; }
k_privilege[] = {
    { "flags", "()I", P_flags },
    { "note", "(Ljava/lang/String;)V", P_note },
    { "logProof", "()V", P_logProof },
    { "exec", "([Ljava/lang/String;I)Ljava/lang/String;", P_exec },
    { "systemService",
      "(Ljava/lang/String;)Landroid/os/IBinder;",
      P_systemService },
    { "serviceList", "()Ljava/lang/String;", P_serviceList },
    { NULL, NULL, NULL },
};

dvm_native_fn tl_privilege_native(const char *name, const char *sig)
{
    for (int i = 0; k_privilege[i].name; i++)
        if (!strcmp(k_privilege[i].name, name) &&
            !strcmp(k_privilege[i].sig, sig))
            return k_privilege[i].fn;
    return NULL;
}
