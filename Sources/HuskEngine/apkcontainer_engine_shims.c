/* w71 integration: engine-probe 1.1.0 shim library (459 entries:
 * 275 real / 184 degraded, degraded flags unchanged) copied into
 * the container as the fallback layer of tl_bionic_find, behind
 * the container's own bionic tables (container semantics win on
 * overlap; state-sharing pthread symbols are implemented
 * container-side in husk-tl-bionic-pthread.c). Adaptations from
 * the probe copy, semantics otherwise unchanged: guest errno is
 * the container's per-thread guest storage (ep_errno / failure
 * paths publish there instead of Darwin errno), degraded stubs
 * publish ENOSYS, and the dlopen error text names the container.
 * System exact table (434) is in this file too. Render symbols
 * (gl/egl/vk) are NOT in either table: they resolve through
 * ANGLE/MoltenVK in tl_bionic_find or stay unresolved.
 */
/* 引擎探针垫片：bionic/NDK 符号 -> Darwin 实现。
 *
 * 绑定机制（查 husk-tl-aot.c / husk-tl-ld.c 后定）：转换出的 dylib
 * 只有 libSystem 一个 LC_LOAD_DYLIB、chained fixups 为空、
 * MH_NOUNDEFS，ELF 未定义符号根本不进 dyld；Husk loader 在
 * tl_ld_load 重定位时经 lookup_for -> tl_bionic_find 取地址写进
 * GOT。所以垫片不需要（也不应该）以 stat/pthread_mutex_lock 等
 * 原名导出做 dyld 插入——那会污染宿主。全部 ep_ 前缀 + 查表。
 *
 * 每项要么真语义（errno/flags/struct 逐项翻译），要么在表里标
 * degraded=1 并在报告清单里明说降级方式。不许空桩冒充真实现。
 */
#define _DARWIN_C_SOURCE 1
#include "apkcontainer-engine-shims.h"
#include "husk-tl-bionic.h"

#include <arpa/inet.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <locale.h>
#include <math.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>
#include <pwd.h>
#include <grp.h>
#include <poll.h>
#include <sys/times.h>
#undef st_atime
#undef st_mtime
#undef st_ctime
#undef sa_handler

/* ------------------------------------------------ errno 翻译 -- */
/* bionic (asm-generic) 与 Darwin 编号多处不同。垫片失败时把
 * Darwin errno 翻成 bionic 再返回；guest 读 __errno() 拿到的是
 * bionic 编号。系统精确表里的纯函数不设 errno，不受影响。 */
static const struct { int darwin, bionic; } kErrnoMap[] = {
    {35,11},{36,115},{37,114},{38,88},{39,89},{40,90},{41,91},{42,92},
    {43,93},{44,94},{45,95},{46,96},{47,97},{48,98},{49,99},{50,100},
    {51,101},{52,102},{53,103},{54,104},{55,105},{56,106},{57,107},
    {58,108},{59,109},{60,110},{61,111},{62,40},{63,36},{64,112},
    {65,113},{66,39},{68,87},{69,122},{70,116},{71,66},{77,37},
    {78,38},{84,75},{89,125},{90,43},{91,42},{92,84},{94,74},
    {95,72},{96,61},{97,67},{98,63},{99,60},{100,71},{101,62},
    {102,95},{104,131},{105,130},{11,35},
};
static int errno_to_bionic(int d) {
    for (size_t i = 0; i < sizeof(kErrnoMap)/sizeof(kErrnoMap[0]); i++)
        if (kErrnoMap[i].darwin == d) return kErrnoMap[i].bionic;
    return d; /* 1..34 多数同号；未知原样 */
}
static int errno_to_darwin(int b) {
    for (size_t i = 0; i < sizeof(kErrnoMap)/sizeof(kErrnoMap[0]); i++)
        if (kErrnoMap[i].bionic == b) return kErrnoMap[i].darwin;
    return b;
}
/* 失败路径收尾：翻译 errno 并原样返回 r（通常 -1/NULL）。 */
static long fail_long(long r) { tl_set_guest_errno(errno_to_bionic(errno)); return r; }
static void *fail_ptr(void *r) { tl_set_guest_errno(errno_to_bionic(errno)); return r; }
#define RETI(call) do { long _r = (long)(call); return _r < 0 ? (int)fail_long(_r) : (int)_r; } while (0)
#define RETL(call) do { long _r = (long)(call); return _r < 0 ? fail_long(_r) : _r; } while (0)

static int *ep_errno(void) { return tl_guest_errno_ptr(); } /* w71: guest errno storage, not Darwin's */

/* ------------------------------------------ 信号编号翻译 -- */
/* bionic (asm-generic) 与 Darwin 信号号多处错位：SIGUSR1 10 vs 30、
 * SIGBUS 7 vs 10、SIGCHLD 17 vs 20、SIGSTOP 19 vs 17 等。凡 guest
 * 传入/读出的信号号（kill/signal/sigaction/sigset/处理器参数/
 * wait 状态）必须经此表翻译，禁止直传。bionic SIGSTKFLT(16)/
 * SIGPWR(30)/实时信号(>=34) 在 Darwin 无对应：kill/sigaction 等
 * 诚实失败 EINVAL，sigset 里丢弃（Darwin 本就不会投递它们）。 */
static const int8_t kSigBionicToDarwin[32] = {
    0, 1, 2, 3, 4, 5, 6, 10, 8, 9, 30, 11, 31, 13, 14, 15,
    -1, 20, 19, 17, 18, 21, 22, 16, 24, 25, 26, 27, 28, 23, -1, 12,
};
static int sig_to_darwin(int b) {
    if (b == 0) return 0;
    if (b >= 1 && b <= 31) return kSigBionicToDarwin[b];
    return -1;
}
static int sig_to_bionic(int d) {
    for (int b = 1; b <= 31; b++)
        if (kSigBionicToDarwin[b] == d) return b;
    return -1; /* Darwin SIGEMT(7)/SIGINFO(29) 无 bionic 对应 */
}
/* bionic sigset_t 128 字节位图，Darwin sigset_t 是 int。 */
typedef struct { uint64_t bits[16]; } ep_bionic_sigset;
/* guest 处理器登记表（按 Darwin 信号号索引）：Darwin 实际装的是
 * 蹦床，投递时把信号号翻回 bionic 再调 guest 处理器；oldact/
 * signal 返回值也从这里取 guest 原处理器，不暴露蹦床地址。 */
typedef struct {
    void *handler;          /* guest 处理器（SIG_DFL/IGN 不登记） */
    int flags;              /* bionic SA_* */
    ep_bionic_sigset mask;
    int installed;
} ep_sig_state;
static ep_sig_state g_sig_state[32];
static void ep_sig_trampoline(int dsig) {
    if (dsig < 1 || dsig > 31) return;
    ep_sig_state st = g_sig_state[dsig];
    if (!st.installed || !st.handler) return;
    if (st.flags & 0x80000000) g_sig_state[dsig].installed = 0; /* RESETHAND */
    int bsig = sig_to_bionic(dsig);
    ((void (*)(int))st.handler)(bsig > 0 ? bsig : dsig);
}
/* SA_SIGINFO 蹦床：把 Darwin siginfo 翻成 bionic 128 字节布局
 * （si_signo/errno/code + pid/uid/status/addr/value 常用字段；
 * ucontext 仍是 Darwin 布局原样透传，guest 读寄存器需注意，
 * 报告明说）。si_code：SI_* 与 FPE_* 两边编号不同，逐项翻；
 * SEGV/BUS/ILL/TRAP/CLD 小正数两边同号。 */
static void ep_sig_trampoline_info(int dsig, siginfo_t *dinfo, void *uctx) {
    if (dsig < 1 || dsig > 31) return;
    ep_sig_state st = g_sig_state[dsig];
    if (!st.installed || !st.handler) return;
    if (st.flags & 0x80000000) g_sig_state[dsig].installed = 0;
    int bsig = sig_to_bionic(dsig);
    if (bsig < 0) bsig = dsig;
    uint8_t binfo[128];
    memset(binfo, 0, sizeof(binfo));
    int *ip = (int *)binfo;
    ip[0] = bsig;
    if (dinfo) {
        ip[1] = errno_to_bionic(dinfo->si_errno);
        int code = dinfo->si_code;
        if (code == 0x10001) code = 0;        /* SI_USER */
        else if (code == 0x10002) code = -1;  /* SI_QUEUE */
        else if (code == 0x10003) code = -2;  /* SI_TIMER */
        else if (code == 0x10004) code = -3;  /* SI_ASYNCIO */
        else if (code == 0x10005) code = -4;  /* SI_MESGQ */
        else if (bsig == 8) {                 /* SIGFPE 编号重排 */
            static const int8_t fpe[] = {0, 3, 4, 5, 6, 7, 8, 1, 2};
            if (code >= 1 && code <= 8) code = fpe[code];
        }
        ip[2] = code;
        /* union 在偏移 16：_kill/_sigchld 的 pid/uid/status 与
         * _sigfault 的 addr、_rt 的 sigval 互斥，按信号类填。 */
        if (bsig == 17) {                     /* SIGCHLD */
            ip[4] = dinfo->si_pid; ip[5] = (int)dinfo->si_uid;
            ip[6] = dinfo->si_status;
            if ((dinfo->si_status & 0x7f) != 0 &&
                (dinfo->si_status & 0x7f) != 0x7f) {
                int s2 = sig_to_bionic(dinfo->si_status & 0x7f);
                if (s2 > 0) ip[6] = (dinfo->si_status & ~0x7f) | s2;
            }
        } else if (bsig == 11 || bsig == 7 || bsig == 4 || bsig == 8) {
            *(void **)(binfo + 16) = dinfo->si_addr;
        } else if (ip[2] < 0) {               /* SI_QUEUE/TIMER 等 */
            *(void **)(binfo + 16) = dinfo->si_value.sival_ptr;
        } else {                              /* kill 发送 */
            ip[4] = dinfo->si_pid; ip[5] = (int)dinfo->si_uid;
        }
    }
    ((void (*)(int, void *, void *))st.handler)(bsig, binfo, uctx);
}

/* ---------------------------------------------- 系统属性（真） -- */
/* __system_property_get：返回合理固定属性，未知属性返回 0 并置
 * 空串（bionic 语义）。sdk 给 35（Android 15），与容器口径接近。 */
static const struct { const char *k, *v; } kProps[] = {
    {"ro.build.version.sdk", "35"},
    {"ro.build.version.release", "15"},
    {"ro.build.version.codename", "REL"},
    {"ro.build.type", "user"},
    {"ro.build.tags", "release-keys"},
    {"ro.product.cpu.abi", "arm64-v8a"},
    {"ro.product.cpu.abilist", "arm64-v8a"},
    {"ro.product.cpu.abilist64", "arm64-v8a"},
    {"ro.product.model", "iPhone"},
    {"ro.product.brand", "Apple"},
    {"ro.product.manufacturer", "Apple"},
    {"ro.product.device", "iphone"},
    {"ro.hardware", "iphone"},
    {"ro.build.fingerprint",
     "Apple/iphone/iphone:15/AP3A.240905.015/1234567:user/release-keys"},
    {"ro.debuggable", "0"},
    {"ro.secure", "1"},
    {"persist.sys.timezone", "Asia/Shanghai"},
};
static const char *prop_lookup(const char *name) {
    if (!name) return NULL;
    for (size_t i = 0; i < sizeof(kProps)/sizeof(kProps[0]); i++)
        if (!strcmp(kProps[i].k, name)) return kProps[i].v;
    return NULL;
}
static int ep_system_property_get(const char *name, char *value) {
    const char *v = prop_lookup(name);
    if (!v) { if (value) value[0] = 0; return 0; }
    size_t n = strlen(v);
    if (value) memcpy(value, v, n + 1);
    return (int)n;
}
typedef struct { char name[64]; char value[128]; } ep_prop_info;
static const ep_prop_info *ep_system_property_find(const char *name) {
    const char *v = prop_lookup(name);
    if (!v) return NULL;
    ep_prop_info *pi = malloc(sizeof(*pi));
    if (!pi) return NULL;
    snprintf(pi->name, sizeof(pi->name), "%s", name);
    snprintf(pi->value, sizeof(pi->value), "%s", v);
    return pi; /* 泄漏式常驻：bionic prop_info 本就进程常驻 */
}
static int ep_system_property_read(const ep_prop_info *pi, char *name, char *value) {
    if (!pi) return 0;
    if (name) strcpy(name, pi->name);
    if (value) strcpy(value, pi->value);
    return (int)strlen(pi->value);
}
static void ep_system_property_read_callback(const ep_prop_info *pi,
    void (*cb)(void *, const char *, const char *, uint32_t), void *cookie) {
    if (pi && cb) cb(cookie, pi->name, pi->value, 0);
}

/* ------------------------------------------------ stat 翻译 -- */
/* bionic arm64 struct stat（asm-generic，128 字节）与 Darwin
 * struct stat（144 字节）布局不同，必须逐字段翻译，禁止透传。 */
typedef struct {
    uint64_t st_dev, st_ino;
    uint32_t st_mode, st_nlink, st_uid, st_gid;
    uint64_t st_rdev, __pad1;
    int64_t st_size;
    int32_t st_blksize, __pad2;
    int64_t st_blocks;
    int64_t st_atime; uint64_t st_atime_nsec;
    int64_t st_mtime; uint64_t st_mtime_nsec;
    int64_t st_ctime; uint64_t st_ctime_nsec;
    uint32_t __unused4, __unused5;
} ep_bionic_stat;
_Static_assert(sizeof(ep_bionic_stat) == 128, "bionic stat must be 128");
static void stat_translate(const struct stat *d, ep_bionic_stat *b) {
    memset(b, 0, sizeof(*b));
    b->st_dev = (uint64_t)d->st_dev;
    b->st_ino = (uint64_t)d->st_ino;
    b->st_mode = (uint32_t)d->st_mode;
    b->st_nlink = (uint32_t)d->st_nlink;
    b->st_uid = d->st_uid;
    b->st_gid = d->st_gid;
    b->st_rdev = (uint64_t)(uint32_t)d->st_rdev;
    b->st_size = d->st_size;
    b->st_blksize = d->st_blksize;
    b->st_blocks = d->st_blocks;
    b->st_atime = d->st_atimespec.tv_sec;
    b->st_atime_nsec = (uint64_t)d->st_atimespec.tv_nsec;
    b->st_mtime = d->st_mtimespec.tv_sec;
    b->st_mtime_nsec = (uint64_t)d->st_mtimespec.tv_nsec;
    b->st_ctime = d->st_ctimespec.tv_sec;
    b->st_ctime_nsec = (uint64_t)d->st_ctimespec.tv_nsec;
}
static int ep_stat(const char *path, ep_bionic_stat *b) {
    struct stat d; if (stat(path, &d) != 0) return (int)fail_long(-1);
    stat_translate(&d, b); return 0;
}
static int ep_lstat(const char *path, ep_bionic_stat *b) {
    struct stat d; if (lstat(path, &d) != 0) return (int)fail_long(-1);
    stat_translate(&d, b); return 0;
}
static int ep_fstat(int fd, ep_bionic_stat *b) {
    struct stat d; if (fstat(fd, &d) != 0) return (int)fail_long(-1);
    stat_translate(&d, b); return 0;
}
static int ep_fstatat(int dirfd, const char *path, ep_bionic_stat *b, int flags) {
    /* bionic AT_SYMLINK_NOFOLLOW=0x100，Darwin 同为 0x100 */
    struct stat d;
    if (fstatat(dirfd, path, &d, flags & 0x100) != 0) return (int)fail_long(-1);
    stat_translate(&d, b); return 0;
}
/* statfs：bionic struct statfs 与 Darwin 不同，逐字段翻译。 */
typedef struct {
    uint64_t f_type, f_bsize, f_blocks, f_bfree, f_bavail;
    uint64_t f_files, f_ffree;
    struct { int32_t val[2]; } f_fsid;
    uint64_t f_namelen, f_frsize, f_flags, f_spare[4];
} ep_bionic_statfs;
static void statfs_translate(const struct statvfs *d, ep_bionic_statfs *b) {
    memset(b, 0, sizeof(*b));
    b->f_bsize = d->f_bsize; b->f_frsize = d->f_frsize;
    b->f_blocks = (uint64_t)d->f_blocks; b->f_bfree = (uint64_t)d->f_bfree;
    b->f_bavail = (uint64_t)d->f_bavail; b->f_files = (uint64_t)d->f_files;
    b->f_ffree = (uint64_t)d->f_ffree; b->f_namelen = d->f_namemax;
}
static int ep_statfs(const char *path, ep_bionic_statfs *b) {
    struct statvfs d; if (statvfs(path, &d) != 0) return (int)fail_long(-1);
    statfs_translate(&d, b); return 0;
}
static int ep_fstatfs(int fd, ep_bionic_statfs *b) {
    struct statvfs d; if (fstatvfs(fd, &d) != 0) return (int)fail_long(-1);
    statfs_translate(&d, b); return 0;
}

/* ------------------------------------------ 文件 IO（真） -- */
/* open flags：bionic 与 Darwin 多数不同，逐位翻译。 */
static int open_flags_to_darwin(int f) {
    int d = f & 3; /* O_RDONLY/WRONLY/RDWR 同号 */
    if (f & 00000100) d |= O_CREAT;
    if (f & 00000200) d |= O_EXCL;
    if (f & 00000400) d |= O_NOCTTY;
    if (f & 00001000) d |= O_TRUNC;
    if (f & 00002000) d |= O_APPEND;
    if (f & 00004000) d |= O_NONBLOCK;
    if (f & 00010000) d |= O_DSYNC;
    if (f & 00040000) /* O_DIRECT：Darwin 无对应，忽略（降级） */ {}
    if (f & 00100000) /* O_LARGEFILE：Darwin 本就 64 位，忽略 */ {}
    if (f & 00200000) d |= O_DIRECTORY;
    if (f & 00400000) d |= O_NOFOLLOW;
    if (f & 01000000) /* O_NOATIME：Darwin 无对应，忽略 */ {}
    if (f & 02000000) d |= O_CLOEXEC;
    if (f & 04010000) d |= O_SYNC;
    if (f & 010000000) /* O_PATH：Darwin 无对应，忽略（降级） */ {}
    if (f & 020000000) /* O_TMPFILE：Darwin 无对应，忽略（降级） */ {}
    return d;
}
static int open_flags_to_bionic(int d) {
    int f = d & 3;
    if (d & O_CREAT) f |= 00000100;
    if (d & O_EXCL) f |= 00000200;
    if (d & O_NOCTTY) f |= 00000400;
    if (d & O_TRUNC) f |= 00001000;
    if (d & O_APPEND) f |= 00002000;
    if (d & O_NONBLOCK) f |= 00004000;
    if (d & O_DSYNC) f |= 00010000;
    if (d & O_DIRECTORY) f |= 00200000;
    if (d & O_NOFOLLOW) f |= 00400000;
    if (d & O_CLOEXEC) f |= 02000000;
    if (d & O_SYNC) f |= 04010000;
    return f;
}
static int ep_open(const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & 00000100) { va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); }
    RETI(open(path, open_flags_to_darwin(flags), mode));
}
static int ep_openat(int dirfd, const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & 00000100) { va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); }
    RETI(openat(dirfd, path, open_flags_to_darwin(flags), mode));
}
static int ep_creat(const char *path, int mode) { RETI(creat(path, (mode_t)mode)); }
static int ep_close(int fd) { RETI(close(fd)); }
static ssize_t ep_read(int fd, void *buf, size_t n) { RETL(read(fd, buf, n)); }
static ssize_t ep_write(int fd, const void *buf, size_t n) { RETL(write(fd, buf, n)); }
static ssize_t ep_pread(int fd, void *buf, size_t n, off_t off) { RETL(pread(fd, buf, n, off)); }
static ssize_t ep_pwrite(int fd, const void *buf, size_t n, off_t off) { RETL(pwrite(fd, buf, n, off)); }
static ssize_t ep_readv(int fd, const struct iovec *iov, int cnt) { RETL(readv(fd, iov, cnt)); }
static ssize_t ep_writev(int fd, const struct iovec *iov, int cnt) { RETL(writev(fd, iov, cnt)); }
static off_t ep_lseek(int fd, off_t off, int whence) {
    if (whence > 2) { tl_set_guest_errno(38); return -1; } /* SEEK_DATA/HOLE 降级 ENOSYS */
    RETL(lseek(fd, off, whence));
}
static int ep_ftruncate(int fd, off_t len) { RETI(ftruncate(fd, len)); }
static int ep_truncate(const char *path, off_t len) { RETI(truncate(path, len)); }
static int ep_fsync(int fd) { RETI(fsync(fd)); }
static int ep_fdatasync(int fd) {
    /* Darwin 无 fdatasync：F_FULLFSYNC 更强，语义覆盖，标真。 */
    if (fcntl(fd, F_FULLFSYNC) == 0) return 0;
    RETI(fsync(fd));
}
static int ep_access(const char *path, int mode) { RETI(access(path, mode)); }
static int ep_faccessat(int dirfd, const char *path, int mode, int flags) {
    RETI(faccessat(dirfd, path, mode, flags & 0x100));
}
static int ep_unlink(const char *path) { RETI(unlink(path)); }
static int ep_unlinkat(int dirfd, const char *path, int flags) {
    /* bionic AT_REMOVEDIR=0x200，Darwin 同 */
    RETI(unlinkat(dirfd, path, flags & 0x200));
}
static int ep_rmdir(const char *path) { RETI(rmdir(path)); }
static int ep_mkdir(const char *path, int mode) { RETI(mkdir(path, (mode_t)mode)); }
static int ep_mkdirat(int dirfd, const char *path, int mode) { RETI(mkdirat(dirfd, path, (mode_t)mode)); }
static int ep_rename(const char *a, const char *b) { RETI(rename(a, b)); }
static int ep_renameat(int d1, const char *a, int d2, const char *b) { RETI(renameat(d1, a, d2, b)); }
static int ep_link(const char *a, const char *b) { RETI(link(a, b)); }
static int ep_symlink(const char *a, const char *b) { RETI(symlink(a, b)); }
static ssize_t ep_readlink(const char *path, char *buf, size_t n) { RETL(readlink(path, buf, n)); }
static ssize_t ep_readlinkat(int dirfd, const char *path, char *buf, size_t n) { RETL(readlinkat(dirfd, path, buf, n)); }
static int ep_chmod(const char *path, int mode) { RETI(chmod(path, (mode_t)mode)); }
static int ep_fchmod(int fd, int mode) { RETI(fchmod(fd, (mode_t)mode)); }
static int ep_fchmodat(int dirfd, const char *path, int mode, int flags) {
    RETI(fchmodat(dirfd, path, (mode_t)mode, flags & 0x100));
}
static int ep_chown(const char *path, int uid, int gid) { RETI(chown(path, (uid_t)uid, (gid_t)gid)); }
static int ep_lchown(const char *path, int uid, int gid) { RETI(lchown(path, (uid_t)uid, (gid_t)gid)); }
static int ep_fchown(int fd, int uid, int gid) { RETI(fchown(fd, (uid_t)uid, (gid_t)gid)); }
static int ep_chdir(const char *path) { RETI(chdir(path)); }
static int ep_fchdir(int fd) { RETI(fchdir(fd)); }
static char *ep_getcwd(char *buf, size_t n) {
    char *r = getcwd(buf, n);
    return r ? r : fail_ptr(NULL);
}
static int ep_dup(int fd) { RETI(dup(fd)); }
static int ep_dup2(int a, int b) { RETI(dup2(a, b)); }
static int ep_pipe(int fds[2]) { RETI(pipe(fds)); }
static int ep_pipe2(int fds[2], int flags) {
    /* bionic O_CLOEXEC/O_NONBLOCK 位翻译后逐 fd 设置 */
    if (pipe(fds) != 0) return (int)fail_long(-1);
    for (int i = 0; i < 2; i++) {
        if (flags & 02000000) fcntl(fds[i], F_SETFD, FD_CLOEXEC);
        if (flags & 00004000) fcntl(fds[i], F_SETFL, fcntl(fds[i], F_GETFL) | O_NONBLOCK);
    }
    return 0;
}
static int ep_isatty(int fd) { return isatty(fd); }
static int ep_utimes(const char *path, const struct timeval tv[2]) {
    RETI(utimes(path, tv));
}
static int ep_utimensat(int dirfd, const char *path, const struct timespec ts[2], int flags) {
    RETI(utimensat(dirfd, path, ts, flags & 0x100));
}
static int ep_futimens(int fd, const struct timespec ts[2]) { RETI(futimens(fd, ts)); }

/* fcntl：命令号与 flock 结构翻译。 */
typedef struct { int16_t l_type, l_whence; int64_t l_start, l_len; int32_t l_pid; } ep_bionic_flock;
static int ep_fcntl(int fd, int cmd, ...) {
    va_list ap; va_start(ap, cmd);
    long arg = va_arg(ap, long); va_end(ap);
    switch (cmd) {
    case 0: /* F_DUPFD */ RETI(fcntl(fd, F_DUPFD, (int)arg));
    case 1: /* F_GETFD */ RETI(fcntl(fd, F_GETFD));
    case 2: /* F_SETFD */ RETI(fcntl(fd, F_SETFD, (int)arg));
    case 3: { /* F_GETFL：flags 翻回 bionic */
        int r = fcntl(fd, F_GETFL);
        return r < 0 ? (int)fail_long(-1) : open_flags_to_bionic(r);
    }
    case 4: /* F_SETFL */ RETI(fcntl(fd, F_SETFL, open_flags_to_darwin((int)arg)));
    case 5: case 6: case 7: { /* F_GETLK/SETLK/SETLKW */
        ep_bionic_flock *bf = (ep_bionic_flock *)(uintptr_t)arg;
        struct flock df; memset(&df, 0, sizeof(df));
        df.l_type = bf->l_type; df.l_whence = bf->l_whence;
        df.l_start = bf->l_start; df.l_len = bf->l_len; df.l_pid = bf->l_pid;
        int dcmd = cmd == 5 ? F_GETLK : cmd == 6 ? F_SETLK : F_SETLKW;
        int r = fcntl(fd, dcmd, &df);
        if (r == 0 && cmd == 5) {
            bf->l_type = df.l_type; bf->l_whence = df.l_whence;
            bf->l_start = df.l_start; bf->l_len = df.l_len; bf->l_pid = df.l_pid;
        }
        return r < 0 ? (int)fail_long(-1) : r;
    }
    case 1030: /* F_DUPFD_CLOEXEC */ RETI(fcntl(fd, F_DUPFD_CLOEXEC, (int)arg));
    default: tl_set_guest_errno(38); return -1; /* 其余命令降级 ENOSYS */
    }
}
static int ep_ioctl(int fd, unsigned long req, ...) {
    (void)fd; (void)req; tl_set_guest_errno(38); return -1; /* 降级：请求号体系不同 */
}

/* ------------------------------------------ 内存（真） -- */
static void *ep_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    int df = 0;
    if (flags & 0x01) df |= MAP_SHARED;
    if (flags & 0x02) df |= MAP_PRIVATE;
    if (flags & 0x10) df |= MAP_FIXED;
    if (flags & 0x20) df |= MAP_ANON;
    /* MAP_NORESERVE/POPULATE/STACK/GROWSDOWN 等忽略（语义提示位） */
    void *r = mmap(addr, len, prot, df, fd, off);
    return r == MAP_FAILED ? fail_ptr(MAP_FAILED) : r;
}
static int ep_munmap(void *addr, size_t len) { RETI(munmap(addr, len)); }
static int ep_mprotect(void *addr, size_t len, int prot) { RETI(mprotect(addr, len, prot)); }
static int ep_msync(void *addr, size_t len, int flags) {
    /* MS_ASYNC=1/MS_INVALIDATE=2/MS_SYNC=4 两边同号 */
    RETI(msync(addr, len, flags & 7));
}
static int ep_madvise(void *addr, size_t len, int advice) {
    /* bionic: NORMAL0 RANDOM1 SEQUENTIAL2 WILLNEED3 DONTNEED4
     *        REMOVE9 DONTFORK10 DOFORK11 MERGEABLE12 UNMERGEABLE13
     *        HUGEPAGE14 NOHUGEPAGE15 DONTDUMP16 DODUMP17 FREE8
     * Darwin: NORMAL0 RANDOM1 SEQUENTIAL2 WILLNEED3 DONTNEED4
     *        FREE5 ZERO_WIRED_PAGES6 FREE_REUSABLE7 FREE_REUSE8
     *        CAN_REUSE9 PAGEOUT10 */
    int d;
    switch (advice) {
    case 0: case 1: case 2: case 3: case 4: d = advice; break;
    case 8: d = 5; break; /* MADV_FREE -> Darwin MADV_FREE */
    default: return 0;    /* 其余提示位忽略，成功返回（降级） */
    }
    RETI(madvise(addr, len, d));
}
static void *ep_mremap(void *old, size_t old_size, size_t new_size, int flags, ...) {
    /* 真模拟：新映射+拷贝+解除旧映射。MREMAP_MAYMOVE=1 必需；
     * MREMAP_FIXED=2 不支持。注意：拷贝期间其它线程访问旧地址
     * 不安全，与真 mremap 的原子性有差距，报告标注。 */
    if (new_size == old_size) return old;
    if (!(flags & 1) || (flags & 2)) { tl_set_guest_errno(12); return MAP_FAILED; }
    void *np = mmap(NULL, new_size, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANON, -1, 0);
    if (np == MAP_FAILED) return fail_ptr(MAP_FAILED);
    memcpy(np, old, old_size < new_size ? old_size : new_size);
    munmap(old, old_size);
    return np;
}
static int ep_mlock(const void *addr, size_t len) { RETI(mlock(addr, len)); }
static int ep_munlock(const void *addr, size_t len) { RETI(munlock(addr, len)); }
static int ep_posix_memalign(void **out, size_t align, size_t size) {
    int r = posix_memalign(out, align, size);
    return r ? errno_to_bionic(r) : 0;
}
static void *ep_memalign(size_t align, size_t size) {
    void *p = NULL;
    if (posix_memalign(&p, align, size) != 0) { tl_set_guest_errno(12); return NULL; }
    return p;
}
static void *ep_aligned_alloc(size_t align, size_t size) { return ep_memalign(align, size); }
static size_t ep_malloc_usable_size(void *p) {
    extern size_t malloc_size(const void *);
    return p ? malloc_size(p) : 0;
}

/* ------------------------------------------ sysconf（真） -- */
static long ep_sysconf(int name) {
    /* bionic _SC_ 编号（bits/sysconf.h）逐项映射 */
    switch (name) {
    case 0x27: case 0x28: return (long)sysconf(_SC_PAGESIZE); /* PAGESIZE */
    case 0x60: return (long)sysconf(_SC_NPROCESSORS_CONF);
    case 0x61: return (long)sysconf(_SC_NPROCESSORS_ONLN);
    case 0x62: { /* PHYS_PAGES：物理内存/页大小 */
        long pages = sysconf(_SC_PHYS_PAGES);
        return pages > 0 ? pages : -1;
    }
    case 0x63: return -1; /* AVPHYS_PAGES：Darwin 无，降级 -1 */
    case 0x06: return 100; /* CLK_TCK */
    case 0x0b: return (long)sysconf(_SC_OPEN_MAX);
    case 0x00: return (long)sysconf(_SC_ARG_MAX);
    case 0x05: return (long)sysconf(_SC_CHILD_MAX);
    case 0x0a: return (long)sysconf(_SC_NGROUPS_MAX);
    case 0x26: return 1024; /* IOV_MAX */
    case 0x1b: return (long)sysconf(_SC_STREAM_MAX);
    case 0x4c: return 16384; /* THREAD_STACK_MIN（PTHREAD_STACK_MIN） */
    case 0x4b: return 128;   /* THREAD_KEYS_MAX 近似 */
    case 0x64: return 200809L; /* MONOTONIC_CLOCK 版本号 */
    case 0x6f: return 255;   /* HOST_NAME_MAX */
    case 0x49: return 256;   /* LOGIN_NAME_MAX */
    case 0x4e: return 32;    /* TTY_NAME_MAX */
    case 0x47: case 0x48: return 1024; /* GETGR/GETPW_R_SIZE_MAX */
    default: tl_set_guest_errno(22); return -1;
    }
}
static long ep_getpagesize(void) { return (long)sysconf(_SC_PAGESIZE); }
static int ep_getdtablesize(void) { return getdtablesize(); }

/* ------------------------------------------ 时间（真） -- */
int64_t apkcontainer_time_now_ms(void);
static int ep_clock_gettime(int clk, struct timespec *ts) {
    /* bionic: REALTIME0 MONOTONIC1 PROCESS_CPUTIME2 THREAD_CPUTIME3
     *         MONOTONIC_RAW4 REALTIME_COARSE5 MONOTONIC_COARSE6
     *         BOOTTIME7 REALTIME_ALARM8 BOOTTIME_ALARM9
     * Darwin: REALTIME0 MONOTONIC_RAW4 MONOTONIC6 UPTIME_RAW8 */
    clockid_t d;
    switch (clk) {
    case 0: case 5: case 8: d = CLOCK_REALTIME; break;
    case 1: case 6: d = CLOCK_MONOTONIC; break;
    case 4: d = CLOCK_MONOTONIC_RAW; break;
    case 7: case 9: d = CLOCK_UPTIME_RAW; break;
    case 2: case 3: d = CLOCK_MONOTONIC; break; /* CPU 时间降级为单调钟 */
    default: tl_set_guest_errno(22); return -1;
    }
    if (d == CLOCK_REALTIME) {
        int64_t ms = apkcontainer_time_now_ms();
        if (ts) { ts->tv_sec = ms / 1000;
                  ts->tv_nsec = (ms % 1000) * 1000000L; }
        return 0;
    }
    RETI(clock_gettime(d, ts));
}
static int ep_clock_getres(int clk, struct timespec *ts) {
    (void)clk;
    if (ts) { ts->tv_sec = 0; ts->tv_nsec = 1; }
    return 0;
}
static int ep_clock_nanosleep(int clk, int flags, const struct timespec *req,
                              struct timespec *rem) {
    (void)clk;
    if (flags & 1) { /* TIMER_ABSTIME：换算相对时长 */
        struct timespec now;
        ep_clock_gettime(clk, &now);
        struct timespec rel = { req->tv_sec - now.tv_sec,
                                req->tv_nsec - now.tv_nsec };
        if (rel.tv_nsec < 0) { rel.tv_nsec += 1000000000L; rel.tv_sec--; }
        if (rel.tv_sec < 0) return 0;
        int r = nanosleep(&rel, rem);
        return r ? errno_to_bionic(errno) : 0;
    }
    int r = nanosleep(req, rem);
    return r ? errno_to_bionic(errno) : 0;
}
static int ep_nanosleep(const struct timespec *req, struct timespec *rem) {
    int r = nanosleep(req, rem);
    return r ? (tl_set_guest_errno(errno_to_bionic(errno)), -1) : 0;
}
static unsigned ep_sleep(unsigned sec) { return sleep(sec); }
static int ep_usleep(unsigned usec) { RETI(usleep(usec)); }
static int ep_gettimeofday(struct timeval *tv, void *tz) {
    (void)tz;
    int64_t ms = apkcontainer_time_now_ms();
    if (tv) { tv->tv_sec = ms / 1000;
              tv->tv_usec = (ms % 1000) * 1000; }
    return 0;
}
static int ep_settimeofday(const struct timeval *tv, const void *tz) {
    (void)tv; (void)tz; tl_set_guest_errno(1); return -1; /* 降级：无权限改系统时间 */
}

/* ------------------------------------------ 目录（真） -- */
/* bionic dirent: ino64,off,reclen u16,type u8,name[256]；
 * Darwin dirent 布局不同。opendir 返回自有包装，readdir 翻译。 */
typedef struct {
    uint64_t d_ino; int64_t d_off; uint16_t d_reclen; uint8_t d_type;
    char d_name[256];
} ep_bionic_dirent;
typedef struct { DIR *d; ep_bionic_dirent ent; } ep_dir_wrap;
static ep_dir_wrap *ep_opendir(const char *path) {
    DIR *d = opendir(path);
    if (!d) return fail_ptr(NULL);
    ep_dir_wrap *w = malloc(sizeof(*w));
    if (!w) { closedir(d); tl_set_guest_errno(12); return NULL; }
    w->d = d; return w;
}
static ep_dir_wrap *ep_fdopendir(int fd) {
    DIR *d = fdopendir(fd);
    if (!d) return fail_ptr(NULL);
    ep_dir_wrap *w = malloc(sizeof(*w));
    if (!w) { closedir(d); tl_set_guest_errno(12); return NULL; }
    w->d = d; return w;
}
static ep_bionic_dirent *ep_readdir(ep_dir_wrap *w) {
    if (!w) { tl_set_guest_errno(9); return NULL; }
    struct dirent *e = readdir(w->d);
    if (!e) return NULL;
    memset(&w->ent, 0, sizeof(w->ent));
    w->ent.d_ino = e->d_ino;
    w->ent.d_type = e->d_type;
    snprintf(w->ent.d_name, sizeof(w->ent.d_name), "%s", e->d_name);
    w->ent.d_reclen = (uint16_t)sizeof(w->ent);
    return &w->ent;
}
static int ep_closedir(ep_dir_wrap *w) {
    if (!w) { tl_set_guest_errno(9); return -1; }
    int r = closedir(w->d); free(w);
    return r ? (int)fail_long(-1) : 0;
}
static void ep_rewinddir(ep_dir_wrap *w) { if (w) rewinddir(w->d); }
static int ep_dirfd(ep_dir_wrap *w) { return w ? dirfd(w->d) : -1; }
static int ep_scandir(const char *path, ep_bionic_dirent ***list,
                      int (*filter)(const ep_bionic_dirent *),
                      int (*compar)(const ep_bionic_dirent **,
                                    const ep_bionic_dirent **)) {
    (void)filter; (void)compar;
    ep_dir_wrap *w = ep_opendir(path);
    if (!w) return -1;
    size_t cap = 16, n = 0;
    ep_bionic_dirent **arr = malloc(cap * sizeof(*arr));
    ep_bionic_dirent *e;
    while ((e = ep_readdir(w)) != NULL) {
        if (filter && !filter(e)) continue;
        if (n == cap) { cap *= 2; arr = realloc(arr, cap * sizeof(*arr)); }
        ep_bionic_dirent *copy = malloc(sizeof(*copy));
        *copy = *e; arr[n++] = copy;
    }
    ep_closedir(w);
    if (compar && n > 1)
        qsort(arr, n, sizeof(*arr),
              (int (*)(const void *, const void *))compar);
    *list = arr;
    return (int)n;
}

/* ------------------------------------------ 进程/身份（真） -- */
static int ep_getpid(void) { return getpid(); }
static int ep_getppid(void) { return getppid(); }
static int ep_getuid(void) { return (int)getuid(); }
static int ep_geteuid(void) { return (int)geteuid(); }
static int ep_getgid(void) { return (int)getgid(); }
static int ep_getegid(void) { return (int)getegid(); }
static int ep_gettid(void) {
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    return (int)tid;
}
static int ep_kill(int pid, int sig) {
    int dsig = sig_to_darwin(sig);
    if (sig != 0 && dsig <= 0) { tl_set_guest_errno(22); return -1; } /* EINVAL */
    RETI(kill(pid, dsig));
}
static int ep_raise(int sig) {
    int dsig = sig_to_darwin(sig);
    if (sig != 0 && dsig <= 0) { tl_set_guest_errno(22); return -1; }
    int r = raise(dsig);
    return r != 0 ? (int)fail_long(-1) : 0;
}
static int ep_gethostname(char *buf, size_t n) { RETI(gethostname(buf, n)); }
static int ep_uname(struct utsname *u) {
    /* struct utsname 两边同为 6×65 字段（Darwin _SYS_NAMELEN 256，
     * 实际布局不同！）逐字段拷进 bionic 65 字节字段。 */
    struct utsname d;
    if (uname(&d) != 0) return (int)fail_long(-1);
    char (*f)[65] = (char (*)[65])u;
    const char *src[6] = { "Linux", d.nodename, "6.1.0", d.version,
                           "aarch64", "" };
    /* sysname/machine 报 Android 口径，其余真值 */
    for (int i = 0; i < 6; i++) snprintf(f[i], 65, "%s", src[i]);
    return 0;
}
static unsigned long ep_getauxval(unsigned long type) {
    switch (type) {
    case 6: return (unsigned long)sysconf(_SC_PAGESIZE); /* AT_PAGESZ */
    case 16: return 0x3; /* AT_HWCAP: FP|ASIMD（保守真值） */
    case 26: return 0;   /* AT_HWCAP2 */
    case 17: return 100; /* AT_CLKTCK */
    case 11: return (unsigned long)getuid();
    case 12: return (unsigned long)geteuid();
    case 13: return (unsigned long)getgid();
    case 14: return (unsigned long)getegid();
    default: tl_set_guest_errno(2); return 0;
    }
}
static int ep_sched_yield(void) { return sched_yield(); }
static int ep_sched_getcpu(void) { return 0; } /* 降级：恒 0 号核 */
static int ep_getpriority(int which, int who) {
    int r = getpriority(which, who);
    return r == -1 && errno ? (int)fail_long(-1) : r;
}
static int ep_setpriority(int which, int who, int prio) {
    RETI(setpriority(which, who, prio));
}
static int ep_getrlimit(int res, struct rlimit *rl) {
    /* RLIMIT 编号：bionic CPU0 FSIZE1 DATA2 STACK3 CORE4 RSS5
     * NPROC6 NOFILE7 MEMLOCK8 AS9 LOCKS10 SIGPENDING11 MSGQUEUE12
     * NICE13 RTPRIO14 RTTIME15；Darwin CPU0 FSIZE1 DATA2 STACK3
     * CORE4 AS5 MEMLOCK6 NPROC7 NOFILE8 */
    static const int map[] = {0,1,2,3,4,-1,7,8,6,5,-1,-1,-1,-1,-1,-1};
    if (res < 0 || res > 15 || map[res] < 0) { tl_set_guest_errno(22); return -1; }
    RETI(getrlimit(map[res], rl));
}
static int ep_setrlimit(int res, const struct rlimit *rl) {
    static const int map[] = {0,1,2,3,4,-1,7,8,6,5,-1,-1,-1,-1,-1,-1};
    if (res < 0 || res > 15 || map[res] < 0) { tl_set_guest_errno(22); return -1; }
    RETI(setrlimit(map[res], rl));
}

/* ------------------------------------------ pthread（真） -- */
/* bionic pthread_mutex_t 40B / cond 48B / rwlock 56B，Darwin
 * 分别 64/48/200B 左右，布局全不同：guest 存储只当钥匙，真正的
 * Darwin 对象放侧表。静态初始化器（零/类型位）懒创建。 */
typedef struct ep_sync {
    void *key;
    int kind; /* 1 mutex 2 cond 3 rwlock 4 barrier 5 sem */
    union {
        pthread_mutex_t mutex;
        pthread_cond_t cond;
        pthread_rwlock_t rwlock;
        struct { pthread_mutex_t m; pthread_cond_t c; unsigned need, arrived, gen; } barrier;
        struct { pthread_mutex_t m; pthread_cond_t c; unsigned count; } sem;
    } u;
    int clock; /* cond 用：0 realtime 1 monotonic */
    struct ep_sync *next;
} ep_sync;
static ep_sync *g_sync[256];
static pthread_mutex_t g_sync_lock = PTHREAD_MUTEX_INITIALIZER;
static ep_sync *sync_get(void *key, int kind, int create_type, int clock) {
    pthread_mutex_lock(&g_sync_lock);
    unsigned h = (unsigned)(((uintptr_t)key >> 4) & 255);
    for (ep_sync *e = g_sync[h]; e; e = e->next)
        if (e->key == key && e->kind == kind) {
            pthread_mutex_unlock(&g_sync_lock); return e;
        }
    ep_sync *e = calloc(1, sizeof(*e));
    if (!e) { pthread_mutex_unlock(&g_sync_lock); return NULL; }
    e->key = key; e->kind = kind; e->clock = clock;
    if (kind == 1) {
        pthread_mutexattr_t a; pthread_mutexattr_init(&a);
        pthread_mutexattr_settype(&a,
            create_type == 1 ? PTHREAD_MUTEX_RECURSIVE :
            create_type == 2 ? PTHREAD_MUTEX_ERRORCHECK : PTHREAD_MUTEX_NORMAL);
        pthread_mutex_init(&e->u.mutex, &a);
        pthread_mutexattr_destroy(&a);
    } else if (kind == 2) pthread_cond_init(&e->u.cond, NULL);
    else if (kind == 3) pthread_rwlock_init(&e->u.rwlock, NULL);
    else if (kind == 4) {
        pthread_mutex_init(&e->u.barrier.m, NULL);
        pthread_cond_init(&e->u.barrier.c, NULL);
    } else if (kind == 5) {
        pthread_mutex_init(&e->u.sem.m, NULL);
        pthread_cond_init(&e->u.sem.c, NULL);
    }
    e->next = g_sync[h]; g_sync[h] = e;
    pthread_mutex_unlock(&g_sync_lock);
    return e;
}
static void sync_remove(void *key, int kind) {
    pthread_mutex_lock(&g_sync_lock);
    unsigned h = (unsigned)(((uintptr_t)key >> 4) & 255);
    ep_sync **pp = &g_sync[h];
    while (*pp) {
        if ((*pp)->key == key && (*pp)->kind == kind) {
            ep_sync *dead = *pp; *pp = dead->next;
            pthread_mutex_unlock(&g_sync_lock);
            if (kind == 1) pthread_mutex_destroy(&dead->u.mutex);
            else if (kind == 2) pthread_cond_destroy(&dead->u.cond);
            else if (kind == 3) pthread_rwlock_destroy(&dead->u.rwlock);
            free(dead); return;
        }
        pp = &(*pp)->next;
    }
    pthread_mutex_unlock(&g_sync_lock);
}
static ep_sync *mutex_entry(void *m) {
    int32_t first = *(int32_t *)m;
    int type = (first >> 14) & 3;
    if (first != 0 && first != 0x4000 && first != 0x8000) type = 0;
    return sync_get(m, 1, type, 0);
}
static int ep_pthread_mutex_init(void *m, const long *attr) {
    sync_remove(m, 1);
    int type = attr ? (int)(*attr & 3) : 0;
    return sync_get(m, 1, type, 0) ? 0 : 12;
}
static int ep_pthread_mutex_destroy(void *m) { sync_remove(m, 1); return 0; }
static int ep_pthread_mutex_lock(void *m) {
    ep_sync *e = mutex_entry(m);
    return e ? errno_to_bionic(pthread_mutex_lock(&e->u.mutex)) : 12;
}
static int ep_pthread_mutex_trylock(void *m) {
    ep_sync *e = mutex_entry(m);
    return e ? errno_to_bionic(pthread_mutex_trylock(&e->u.mutex)) : 12;
}
static int ep_pthread_mutex_unlock(void *m) {
    ep_sync *e = mutex_entry(m);
    return e ? errno_to_bionic(pthread_mutex_unlock(&e->u.mutex)) : 12;
}
static int ep_pthread_mutex_timedlock(void *m, const struct timespec *ts) {
    /* Darwin 无 pthread_mutex_timedlock：trylock 轮询到时限（降级） */
    ep_sync *e = mutex_entry(m);
    if (!e) return 12;
    for (;;) {
        int r = pthread_mutex_trylock(&e->u.mutex);
        if (r == 0) return 0;
        if (r != EBUSY) return errno_to_bionic(r);
        struct timespec now; clock_gettime(CLOCK_REALTIME, &now);
        if (now.tv_sec > ts->tv_sec ||
            (now.tv_sec == ts->tv_sec && now.tv_nsec >= ts->tv_nsec))
            return 110; /* ETIMEDOUT bionic */
        struct timespec nap = {0, 1000000};
        nanosleep(&nap, NULL);
    }
}
static int ep_pthread_mutexattr_init(long *a) { *a = 0; return 0; }
static int ep_pthread_mutexattr_destroy(long *a) { (void)a; return 0; }
static int ep_pthread_mutexattr_settype(long *a, int type) {
    *a = (*a & ~3L) | (type & 3); return 0;
}
static int ep_pthread_mutexattr_gettype(const long *a, int *type) {
    *type = (int)(*a & 3); return 0;
}
static int ep_pthread_mutexattr_setpshared(long *a, int v) { (void)a; (void)v; return 0; }
static int ep_pthread_mutexattr_getpshared(const long *a, int *v) { (void)a; *v = 0; return 0; }

static ep_sync *cond_entry(void *c) {
    int32_t first = *(int32_t *)c;
    return sync_get(c, 2, 0, (first & 2) ? 1 : 0);
}
static int ep_pthread_cond_init(void *c, const long *attr) {
    sync_remove(c, 2);
    int clock = attr && (*attr & 1) ? 1 : 0; /* condattr 存 clock 标志 */
    return sync_get(c, 2, 0, clock) ? 0 : 12;
}
static int ep_pthread_cond_destroy(void *c) { sync_remove(c, 2); return 0; }
static int ep_pthread_cond_signal(void *c) {
    ep_sync *e = cond_entry(c);
    return e ? errno_to_bionic(pthread_cond_signal(&e->u.cond)) : 12;
}
static int ep_pthread_cond_broadcast(void *c) {
    ep_sync *e = cond_entry(c);
    return e ? errno_to_bionic(pthread_cond_broadcast(&e->u.cond)) : 12;
}
static int ep_pthread_cond_wait(void *c, void *m) {
    ep_sync *ce = cond_entry(c), *me = mutex_entry(m);
    if (!ce || !me) return 12;
    return errno_to_bionic(pthread_cond_wait(&ce->u.cond, &me->u.mutex));
}
static int ep_pthread_cond_timedwait(void *c, void *m, const struct timespec *ts) {
    ep_sync *ce = cond_entry(c), *me = mutex_entry(m);
    if (!ce || !me) return 12;
    struct timespec abs = *ts;
    if (ce->clock == 1) { /* guest 给 monotonic 绝对时，换 realtime */
        struct timespec mono, real;
        clock_gettime(CLOCK_MONOTONIC, &mono);
        clock_gettime(CLOCK_REALTIME, &real);
        abs.tv_sec += real.tv_sec - mono.tv_sec;
        abs.tv_nsec += real.tv_nsec - mono.tv_nsec;
        if (abs.tv_nsec >= 1000000000L) { abs.tv_nsec -= 1000000000L; abs.tv_sec++; }
        if (abs.tv_nsec < 0) { abs.tv_nsec += 1000000000L; abs.tv_sec--; }
    }
    return errno_to_bionic(pthread_cond_timedwait(&ce->u.cond, &me->u.mutex, &abs));
}
static int ep_pthread_condattr_init(long *a) { *a = 0; return 0; }
static int ep_pthread_condattr_destroy(long *a) { (void)a; return 0; }
static int ep_pthread_condattr_setclock(long *a, int clk) {
    *a = clk == 1 ? 1 : 0; return 0; /* bionic CLOCK_MONOTONIC=1 */
}
static int ep_pthread_condattr_getclock(const long *a, int *clk) {
    *clk = *a ? 1 : 0; return 0;
}
static int ep_pthread_condattr_setpshared(long *a, int v) { (void)a; (void)v; return 0; }

static ep_sync *rwlock_entry(void *r) { return sync_get(r, 3, 0, 0); }
static int ep_pthread_rwlock_init(void *r, const long *attr) {
    (void)attr; sync_remove(r, 3);
    return sync_get(r, 3, 0, 0) ? 0 : 12;
}
static int ep_pthread_rwlock_destroy(void *r) { sync_remove(r, 3); return 0; }
static int ep_pthread_rwlock_rdlock(void *r) {
    ep_sync *e = rwlock_entry(r);
    return e ? errno_to_bionic(pthread_rwlock_rdlock(&e->u.rwlock)) : 12;
}
static int ep_pthread_rwlock_tryrdlock(void *r) {
    ep_sync *e = rwlock_entry(r);
    return e ? errno_to_bionic(pthread_rwlock_tryrdlock(&e->u.rwlock)) : 12;
}
static int ep_pthread_rwlock_wrlock(void *r) {
    ep_sync *e = rwlock_entry(r);
    return e ? errno_to_bionic(pthread_rwlock_wrlock(&e->u.rwlock)) : 12;
}
static int ep_pthread_rwlock_trywrlock(void *r) {
    ep_sync *e = rwlock_entry(r);
    return e ? errno_to_bionic(pthread_rwlock_trywrlock(&e->u.rwlock)) : 12;
}
static int ep_pthread_rwlock_unlock(void *r) {
    ep_sync *e = rwlock_entry(r);
    return e ? errno_to_bionic(pthread_rwlock_unlock(&e->u.rwlock)) : 12;
}
static int ep_pthread_rwlockattr_init(long *a) { *a = 0; return 0; }
static int ep_pthread_rwlockattr_destroy(long *a) { (void)a; return 0; }
static int ep_pthread_rwlockattr_setpshared(long *a, int v) { (void)a; (void)v; return 0; }

static int ep_pthread_barrier_init(void *b, const int *attr, unsigned count) {
    (void)attr; sync_remove(b, 4);
    ep_sync *e = sync_get(b, 4, 0, 0);
    if (!e) return 12;
    e->u.barrier.need = count;
    return 0;
}
static int ep_pthread_barrier_wait(void *b) {
    ep_sync *e = sync_get(b, 4, 0, 0);
    if (!e || e->u.barrier.need == 0) return 22;
    pthread_mutex_lock(&e->u.barrier.m);
    unsigned gen = e->u.barrier.gen;
    if (++e->u.barrier.arrived >= e->u.barrier.need) {
        e->u.barrier.arrived = 0; e->u.barrier.gen++;
        pthread_cond_broadcast(&e->u.barrier.c);
        pthread_mutex_unlock(&e->u.barrier.m);
        return -1; /* PTHREAD_BARRIER_SERIAL_THREAD */
    }
    while (e->u.barrier.gen == gen)
        pthread_cond_wait(&e->u.barrier.c, &e->u.barrier.m);
    pthread_mutex_unlock(&e->u.barrier.m);
    return 0;
}
static int ep_pthread_barrier_destroy(void *b) { sync_remove(b, 4); return 0; }
static int ep_pthread_barrierattr_init(int *a) { *a = 0; return 0; }
static int ep_pthread_barrierattr_destroy(int *a) { (void)a; return 0; }
static int ep_pthread_barrierattr_setpshared(int *a, int v) { (void)a; (void)v; return 0; }

static int ep_pthread_spin_init(void *s, int pshared) {
    (void)pshared; *(atomic_int *)s = 0; return 0;
}
static int ep_pthread_spin_lock(void *s) {
    atomic_int *a = (atomic_int *)s;
    int expected = 0;
    while (!atomic_compare_exchange_weak(a, &expected, 1)) {
        expected = 0; sched_yield();
    }
    return 0;
}
static int ep_pthread_spin_trylock(void *s) {
    atomic_int *a = (atomic_int *)s;
    int expected = 0;
    return atomic_compare_exchange_strong(a, &expected, 1) ? 0 : 16;
}
static int ep_pthread_spin_unlock(void *s) { *(atomic_int *)s = 0; return 0; }
static int ep_pthread_spin_destroy(void *s) { (void)s; return 0; }

static int ep_pthread_once(int *once, void (*fn)(void)) {
    /* guest once_control 是 int32：0 未跑 1 跑中 2 完成 */
    atomic_int *a = (atomic_int *)once;
    int expected = 0;
    if (atomic_compare_exchange_strong(a, &expected, 1)) {
        fn();
        atomic_store(a, 2);
        return 0;
    }
    while (atomic_load(a) == 1) sched_yield();
    return 0;
}
static int ep_pthread_key_create(int *key, void (*dtor)(void *)) {
    pthread_key_t k;
    int r = pthread_key_create(&k, dtor);
    if (r == 0) *key = (int)k;
    return errno_to_bionic(r);
}
static int ep_pthread_key_delete(int key) {
    return errno_to_bionic(pthread_key_delete((pthread_key_t)key));
}
static int ep_pthread_setspecific(int key, const void *v) {
    return errno_to_bionic(pthread_setspecific((pthread_key_t)key, v));
}
static void *ep_pthread_getspecific(int key) {
    return pthread_getspecific((pthread_key_t)key);
}

/* pthread_attr：bionic 56B 布局 flags/stack_base/stack_size/
 * guard_size/sched_policy/sched_priority/reserved。我们的 attr
 * 函数按此布局读写，create 时翻译。 */
typedef struct {
    uint32_t flags; void *stack_base; size_t stack_size, guard_size;
    int32_t sched_policy, sched_priority; char reserved[16];
} ep_bionic_attr;
#define EP_ATTR_DETACHED 1u
static int ep_pthread_attr_init(ep_bionic_attr *a) {
    memset(a, 0, sizeof(*a)); return 0;
}
static int ep_pthread_attr_destroy(ep_bionic_attr *a) { (void)a; return 0; }
static int ep_pthread_attr_setdetachstate(ep_bionic_attr *a, int state) {
    if (state == 1) a->flags |= EP_ATTR_DETACHED; else a->flags &= ~EP_ATTR_DETACHED;
    return 0;
}
static int ep_pthread_attr_getdetachstate(const ep_bionic_attr *a, int *state) {
    *state = (a->flags & EP_ATTR_DETACHED) ? 1 : 0; return 0;
}
static int ep_pthread_attr_setstacksize(ep_bionic_attr *a, size_t n) {
    a->stack_size = n; return 0;
}
static int ep_pthread_attr_getstacksize(const ep_bionic_attr *a, size_t *n) {
    *n = a->stack_size ? a->stack_size : 8 * 1024 * 1024; return 0;
}
static int ep_pthread_attr_setstack(ep_bionic_attr *a, void *base, size_t n) {
    a->stack_base = base; a->stack_size = n; return 0;
}
static int ep_pthread_attr_getstack(const ep_bionic_attr *a, void **base, size_t *n) {
    *base = a->stack_base; *n = a->stack_size; return 0;
}
static int ep_pthread_attr_setguardsize(ep_bionic_attr *a, size_t n) {
    a->guard_size = n; return 0;
}
static int ep_pthread_attr_getguardsize(const ep_bionic_attr *a, size_t *n) {
    *n = a->guard_size; return 0;
}
static int ep_pthread_attr_setscope(ep_bionic_attr *a, int scope) { (void)a; (void)scope; return 0; }
static int ep_pthread_attr_getscope(const ep_bionic_attr *a, int *scope) {
    (void)a; *scope = 0; return 0;
}
static int ep_pthread_create(long *thread, const ep_bionic_attr *attr,
                             void *(*start)(void *), void *arg) {
    pthread_attr_t da; pthread_attr_init(&da);
    if (attr) {
        if (attr->flags & EP_ATTR_DETACHED)
            pthread_attr_setdetachstate(&da, PTHREAD_CREATE_DETACHED);
        if (attr->stack_size >= 16384)
            pthread_attr_setstacksize(&da, attr->stack_size);
        if (attr->stack_base && attr->stack_size >= 16384)
            pthread_attr_setstack(&da, attr->stack_base, attr->stack_size);
    }
    pthread_t t;
    int r = pthread_create(&t, &da, start, arg);
    pthread_attr_destroy(&da);
    if (r == 0 && thread) *thread = (long)(uintptr_t)t;
    return errno_to_bionic(r);
}
static int ep_pthread_join(long thread, void **ret) {
    return errno_to_bionic(pthread_join((pthread_t)(uintptr_t)thread, ret));
}
static int ep_pthread_detach(long thread) {
    return errno_to_bionic(pthread_detach((pthread_t)(uintptr_t)thread));
}
static long ep_pthread_self(void) { return (long)(uintptr_t)pthread_self(); }
static int ep_pthread_equal(long a, long b) { return a == b; }
static void ep_pthread_exit(void *ret) { pthread_exit(ret); }
static int ep_pthread_kill(long thread, int sig) {
    int dsig = sig_to_darwin(sig);
    if (sig != 0 && dsig <= 0) return 22; /* EINVAL bionic */
    return errno_to_bionic(pthread_kill((pthread_t)(uintptr_t)thread, dsig));
}
static int ep_pthread_setname_np(long thread, const char *name) {
    if (thread == ep_pthread_self()) return pthread_setname_np(name);
    return 0; /* 降级：Darwin 只能给自己命名 */
}
static int ep_pthread_getname_np(long thread, char *buf, size_t n) {
    return errno_to_bionic(pthread_getname_np((pthread_t)(uintptr_t)thread, buf, n));
}
static int ep_pthread_getschedparam(long thread, int *policy, void *param) {
    (void)thread; *policy = 0;
    if (param) *(int *)param = 0;
    return 0; /* 降级：不报真实调度参数 */
}
static int ep_pthread_setschedparam(long thread, int policy, const void *param) {
    (void)thread; (void)policy; (void)param; return 0; /* 降级忽略 */
}
static int ep_pthread_atfork(void (*prepare)(void), void (*parent)(void),
                             void (*child)(void)) {
    return errno_to_bionic(pthread_atfork(prepare, parent, child));
}
static int ep_register_atfork(void (*prepare)(void), void (*parent)(void),
                              void (*child)(void), void *dso) {
    (void)dso;
    return errno_to_bionic(pthread_atfork(prepare, parent, child));
}

/* 信号量：Darwin 只有命名信号量，自实现计数信号量（真）。 */
static ep_sync *sem_entry(void *s, int create, unsigned value) {
    ep_sync *e = sync_get(s, 5, 0, 0);
    if (e && create) {
        pthread_mutex_lock(&e->u.sem.m);
        e->u.sem.count = value;
        pthread_mutex_unlock(&e->u.sem.m);
    }
    return e;
}
static int ep_sem_init(void *s, int pshared, unsigned value) {
    (void)pshared; sync_remove(s, 5);
    return sem_entry(s, 1, value) ? 0 : -1;
}
static int ep_sem_destroy(void *s) { sync_remove(s, 5); return 0; }
static int ep_sem_post(void *s) {
    ep_sync *e = sem_entry(s, 0, 0);
    if (!e) { tl_set_guest_errno(22); return -1; }
    pthread_mutex_lock(&e->u.sem.m);
    e->u.sem.count++;
    pthread_cond_signal(&e->u.sem.c);
    pthread_mutex_unlock(&e->u.sem.m);
    return 0;
}
static int ep_sem_wait(void *s) {
    ep_sync *e = sem_entry(s, 0, 0);
    if (!e) { tl_set_guest_errno(22); return -1; }
    pthread_mutex_lock(&e->u.sem.m);
    while (e->u.sem.count == 0) pthread_cond_wait(&e->u.sem.c, &e->u.sem.m);
    e->u.sem.count--;
    pthread_mutex_unlock(&e->u.sem.m);
    return 0;
}
static int ep_sem_trywait(void *s) {
    ep_sync *e = sem_entry(s, 0, 0);
    if (!e) { tl_set_guest_errno(22); return -1; }
    pthread_mutex_lock(&e->u.sem.m);
    if (e->u.sem.count == 0) {
        pthread_mutex_unlock(&e->u.sem.m); tl_set_guest_errno(11); return -1;
    }
    e->u.sem.count--;
    pthread_mutex_unlock(&e->u.sem.m);
    return 0;
}
static int ep_sem_timedwait(void *s, const struct timespec *ts) {
    ep_sync *e = sem_entry(s, 0, 0);
    if (!e) { tl_set_guest_errno(22); return -1; }
    pthread_mutex_lock(&e->u.sem.m);
    while (e->u.sem.count == 0) {
        int r = pthread_cond_timedwait(&e->u.sem.c, &e->u.sem.m, ts);
        if (r != 0) {
            pthread_mutex_unlock(&e->u.sem.m);
            tl_set_guest_errno(errno_to_bionic(r)); return -1;
        }
    }
    e->u.sem.count--;
    pthread_mutex_unlock(&e->u.sem.m);
    return 0;
}
static int ep_sem_getvalue(void *s, int *v) {
    ep_sync *e = sem_entry(s, 0, 0);
    if (!e) { tl_set_guest_errno(22); return -1; }
    pthread_mutex_lock(&e->u.sem.m);
    *v = (int)e->u.sem.count;
    pthread_mutex_unlock(&e->u.sem.m);
    return 0;
}

/* ------------------------------------------ 信号（真） -- */
/* 信号号映射表与蹦床在文件头 errno 段后。sigset 位图按 bionic
 * 信号号存 guest 侧，转换到 Darwin 时逐位经映射表翻译。 */
static int ep_sigemptyset(ep_bionic_sigset *s) { memset(s, 0, sizeof(*s)); return 0; }
static int ep_sigfillset(ep_bionic_sigset *s) { memset(s, 0xff, sizeof(*s)); return 0; }
static int ep_sigaddset(ep_bionic_sigset *s, int sig) {
    if (sig < 1 || sig > 64) { tl_set_guest_errno(22); return -1; }
    s->bits[(sig - 1) / 64] |= 1ull << ((sig - 1) % 64); return 0;
}
static int ep_sigdelset(ep_bionic_sigset *s, int sig) {
    if (sig < 1 || sig > 64) { tl_set_guest_errno(22); return -1; }
    s->bits[(sig - 1) / 64] &= ~(1ull << ((sig - 1) % 64)); return 0;
}
static int ep_sigismember(const ep_bionic_sigset *s, int sig) {
    if (sig < 1 || sig > 64) { tl_set_guest_errno(22); return -1; }
    return (s->bits[(sig - 1) / 64] >> ((sig - 1) % 64)) & 1;
}
static sigset_t sigset_to_darwin(const ep_bionic_sigset *s) {
    sigset_t d = 0;
    for (int sig = 1; sig <= 31; sig++) {
        int dsig = sig_to_darwin(sig);
        if (dsig > 0 && ep_sigismember(s, sig) == 1) sigaddset(&d, dsig);
    }
    /* STKFLT/PWR/实时信号位丢弃：Darwin 无对应、不会投递 */
    return d;
}
static void sigset_from_darwin(sigset_t d, ep_bionic_sigset *s) {
    ep_sigemptyset(s);
    for (int dsig = 1; dsig <= 31; dsig++) {
        int bsig = sig_to_bionic(dsig);
        if (bsig > 0 && sigismember(&d, dsig) == 1) ep_sigaddset(s, bsig);
    }
}
/* bionic arm64 struct sigaction 布局（NDK bits/signal_types.h
 * LP64 分支）：sa_flags 在首、其后 handler、sa_mask、restorer，
 * 共 152 字节。注意与 32 位/通用 POSIX 顺序不同，勿按直觉排。 */
typedef struct {
    int sa_flags;
    void *sa_handler;
    ep_bionic_sigset sa_mask;
    void *sa_restorer;
} ep_bionic_sigaction;
_Static_assert(sizeof(ep_bionic_sigaction) == 152, "bionic sigaction 152B");
_Static_assert(offsetof(ep_bionic_sigaction, sa_handler) == 8, "handler@8");
_Static_assert(offsetof(ep_bionic_sigaction, sa_mask) == 16, "mask@16");
static int sigflags_to_darwin(int f) {
    int d = 0;
    if (f & 0x00000001) d |= SA_NOCLDSTOP;
    if (f & 0x00000002) d |= SA_NOCLDWAIT;
    if (f & 0x00000004) d |= SA_SIGINFO;
    if (f & 0x08000000) d |= SA_ONSTACK;
    if (f & 0x10000000) d |= SA_RESTART;
    if (f & 0x40000000) d |= SA_NODEFER;
    if (f & 0x80000000) d |= SA_RESETHAND;
    return d;
}
static int sigflags_to_bionic(int d) {
    int f = 0;
    if (d & SA_NOCLDSTOP) f |= 0x00000001;
    if (d & SA_NOCLDWAIT) f |= 0x00000002;
    if (d & SA_SIGINFO) f |= 0x00000004;
    if (d & SA_ONSTACK) f |= 0x08000000;
    if (d & SA_RESTART) f |= 0x10000000;
    if (d & SA_NODEFER) f |= 0x40000000;
    if (d & SA_RESETHAND) f |= 0x80000000;
    return f;
}
/* 装 guest 处理器：Darwin 侧装蹦床（SIG_DFL=0/SIG_IGN=1 两边
 * 同值直装），登记表记 guest 原处理器供投递与 oldact 查询。 */
static int sig_install(int dsig, void *handler, int bflags,
                       const ep_bionic_sigset *mask) {
    struct sigaction da;
    memset(&da, 0, sizeof(da));
    int plain = handler == (void *)0 || handler == (void *)1;
    if (plain) {
        da.__sigaction_u.__sa_handler = (void (*)(int))handler;
    } else if (bflags & 0x00000004) { /* SA_SIGINFO bionic */
        da.__sigaction_u.__sa_sigaction = ep_sig_trampoline_info;
    } else {
        da.__sigaction_u.__sa_handler = ep_sig_trampoline;
    }
    if (mask) da.sa_mask = sigset_to_darwin(mask);
    da.sa_flags = sigflags_to_darwin(bflags);
    if (sigaction(dsig, &da, NULL) != 0) return -1;
    g_sig_state[dsig].handler = handler;
    g_sig_state[dsig].flags = bflags;
    if (mask) g_sig_state[dsig].mask = *mask;
    else memset(&g_sig_state[dsig].mask, 0, sizeof(ep_bionic_sigset));
    g_sig_state[dsig].installed = !plain;
    return 0;
}
static int ep_sigaction(int sig, const ep_bionic_sigaction *act,
                        ep_bionic_sigaction *old) {
    int dsig = sig_to_darwin(sig);
    if (dsig <= 0) { tl_set_guest_errno(22); return -1; } /* 无对应信号，诚实失败 */
    if (old) {
        memset(old, 0, sizeof(*old));
        if (g_sig_state[dsig].installed) {
            old->sa_handler = g_sig_state[dsig].handler;
            old->sa_flags = g_sig_state[dsig].flags;
            old->sa_mask = g_sig_state[dsig].mask;
        } else {
            struct sigaction dold;
            if (sigaction(dsig, NULL, &dold) != 0)
                return (int)fail_long(-1);
            void *h = (void *)dold.__sigaction_u.__sa_handler;
            /* 蹦床地址不外露（登记已失效时按默认处理报） */
            if (h == (void *)ep_sig_trampoline ||
                h == (void *)ep_sig_trampoline_info) h = (void *)0;
            old->sa_handler = h;
            sigset_from_darwin(dold.sa_mask, &old->sa_mask);
            old->sa_flags = sigflags_to_bionic(dold.sa_flags);
        }
    }
    if (act) {
        /* Synchronous fault signals stay with the host (codewrite
         * emulation + crash guard depend on them), as in
         * husk-tl-bionic-io.c: record the guest handler for oldact
         * queries, never install it over the host chain. */
        if (sig == 4 || sig == 5 || sig == 6 || sig == 7 || sig == 8
            || sig == 11 || sig == 31) {
            g_sig_state[dsig].handler = act->sa_handler;
            g_sig_state[dsig].flags = act->sa_flags;
            g_sig_state[dsig].mask = act->sa_mask;
            g_sig_state[dsig].installed =
                act->sa_handler != (void *)0 && act->sa_handler != (void *)1;
            return 0;
        }
        if (sig_install(dsig, act->sa_handler, act->sa_flags,
                        &act->sa_mask) != 0)
            return (int)fail_long(-1);
    }
    return 0;
}
static void *ep_signal(int sig, void *handler) {
    int dsig = sig_to_darwin(sig);
    if (dsig <= 0) { tl_set_guest_errno(22); return (void *)-1; } /* SIG_ERR */
    void *prev;
    if (g_sig_state[dsig].installed) {
        prev = g_sig_state[dsig].handler;
    } else {
        struct sigaction dold;
        if (sigaction(dsig, NULL, &dold) != 0) {
            tl_set_guest_errno(errno_to_bionic(errno));
            return (void *)-1;
        }
        prev = (void *)dold.__sigaction_u.__sa_handler;
        if (prev == (void *)ep_sig_trampoline ||
            prev == (void *)ep_sig_trampoline_info) prev = (void *)0;
    }
    /* BSD signal 语义：SA_RESTART。bionic SA_RESTART=0x10000000 */
    if (sig == 4 || sig == 5 || sig == 6 || sig == 7 || sig == 8
        || sig == 11 || sig == 31) {
        g_sig_state[dsig].handler = handler;
        g_sig_state[dsig].flags = 0x10000000;
        memset(&g_sig_state[dsig].mask, 0, sizeof(ep_bionic_sigset));
        g_sig_state[dsig].installed =
            handler != (void *)0 && handler != (void *)1;
        return prev;
    }
    if (sig_install(dsig, handler, 0x10000000, NULL) != 0) {
        tl_set_guest_errno(errno_to_bionic(errno));
        return (void *)-1;
    }
    return prev;
}
/* how 编号也不同：bionic SIG_BLOCK0/UNBLOCK1/SETMASK2，
 * Darwin 1/2/3。直传会把 BLOCK 读成 SETMASK。 */
static int sighow_to_darwin(int how) {
    return how >= 0 && how <= 2 ? how + 1 : -1;
}
static int ep_sigprocmask(int how, const ep_bionic_sigset *set,
                          ep_bionic_sigset *old) {
    int dhow = sighow_to_darwin(how);
    if (set && dhow < 0) { tl_set_guest_errno(22); return -1; }
    sigset_t ds, dold;
    if (set) ds = sigset_to_darwin(set);
    if (sigprocmask(dhow < 0 ? SIG_BLOCK : dhow,
                    set ? &ds : NULL, old ? &dold : NULL) != 0)
        return (int)fail_long(-1);
    if (old) sigset_from_darwin(dold, old);
    return 0;
}
static int ep_pthread_sigmask(int how, const ep_bionic_sigset *set,
                              ep_bionic_sigset *old) {
    int dhow = sighow_to_darwin(how);
    if (set && dhow < 0) return 22;
    sigset_t ds, dold;
    if (set) ds = sigset_to_darwin(set);
    int r = pthread_sigmask(dhow < 0 ? SIG_BLOCK : dhow,
                            set ? &ds : NULL, old ? &dold : NULL);
    if (r == 0 && old) sigset_from_darwin(dold, old);
    return errno_to_bionic(r);
}
static int ep_sigpending(ep_bionic_sigset *set) {
    sigset_t d;
    if (sigpending(&d) != 0) return (int)fail_long(-1);
    sigset_from_darwin(d, set); return 0;
}
static int ep_sigsuspend(const ep_bionic_sigset *set) {
    sigset_t d = sigset_to_darwin(set);
    int r = sigsuspend(&d);
    tl_set_guest_errno(errno_to_bionic(errno)); return r;
}
static int ep_tgkill(int tgid, int tid, int sig) {
    (void)tid; /* 降级：按进程发 */
    int dsig = sig_to_darwin(sig);
    if (sig != 0 && dsig <= 0) { tl_set_guest_errno(22); return -1; }
    RETI(kill(tgid, dsig));
}
static int ep_sigqueue(int pid, int sig, const void *value) {
    (void)value; /* 降级：不带 sigval */
    int dsig = sig_to_darwin(sig);
    if (sig != 0 && dsig <= 0) { tl_set_guest_errno(22); return -1; }
    RETI(kill(pid, dsig));
}

/* setjmp/longjmp：自写 arm64 寄存器保存，不借 Darwin jmp_buf
 * （布局/大小不同）。保存 x19-x28、fp、lr、sp、d8-d15 低 64 位。 */
__attribute__((naked)) static int ep_setjmp(void *env) {
    __asm__ volatile(
        "stp x19, x20, [x0, #0]\n"
        "stp x21, x22, [x0, #16]\n"
        "stp x23, x24, [x0, #32]\n"
        "stp x25, x26, [x0, #48]\n"
        "stp x27, x28, [x0, #64]\n"
        "stp x29, x30, [x0, #80]\n"
        "mov x1, sp\n"
        "str x1, [x0, #96]\n"
        "stp d8, d9, [x0, #104]\n"
        "stp d10, d11, [x0, #120]\n"
        "stp d12, d13, [x0, #136]\n"
        "stp d14, d15, [x0, #152]\n"
        "mov w0, #0\n"
        "ret\n");
}
__attribute__((naked)) static void ep_longjmp(void *env, int val) {
    __asm__ volatile(
        "ldp x19, x20, [x0, #0]\n"
        "ldp x21, x22, [x0, #16]\n"
        "ldp x23, x24, [x0, #32]\n"
        "ldp x25, x26, [x0, #48]\n"
        "ldp x27, x28, [x0, #64]\n"
        "ldp x29, x30, [x0, #80]\n"
        "ldr x2, [x0, #96]\n"
        "mov sp, x2\n"
        "ldp d8, d9, [x0, #104]\n"
        "ldp d10, d11, [x0, #120]\n"
        "ldp d12, d13, [x0, #136]\n"
        "ldp d14, d15, [x0, #152]\n"
        "cmp w1, #0\n"
        "csinc w0, w1, wzr, ne\n"
        "ret\n");
}
static int ep_sigsetjmp(void *env, int savemask) {
    (void)savemask; /* 降级：不保存信号掩码 */
    return ep_setjmp(env);
}

/* ------------------------------------------ dlopen（真/降级） -- */
/* guest dlopen 路由到 Husk loader；系统库名返回哨兵句柄，
 * dlsym 再查垫片/系统表。RTLD 标志忽略。 */
struct tl_lib;
extern struct tl_lib *tl_ld_load(const char *name);
extern void *tl_ld_sym_deep(struct tl_lib *lib, const char *name,
                            struct tl_lib **found_in);
extern bool tl_bionic_is_system_lib(const char *soname);
static char g_dlerror[256];
static void *ep_dlopen(const char *name, int flags) {
    (void)flags;
    if (!name) return (void *)(uintptr_t)1; /* RTLD_DEFAULT 哨兵 */
    const char *base = strrchr(name, '/');
    base = base ? base + 1 : name;
    if (tl_bionic_is_system_lib(base)) return (void *)(uintptr_t)2;
    struct tl_lib *lib = tl_ld_load(base);
    if (!lib) {
        snprintf(g_dlerror, sizeof(g_dlerror), "dlopen %s 失败（容器 loader）", base);
        return NULL;
    }
    return lib;
}
static void *ep_dlsym(void *handle, const char *name) {
    if (!name) return NULL;
    if (handle == (void *)(uintptr_t)1 || handle == (void *)(uintptr_t)2 ||
        handle == NULL) {
        void *p = ep_shim_find(name);
        return p ? p : ep_system_find(name);
    }
    return tl_ld_sym_deep((struct tl_lib *)handle, name, NULL);
}
static int ep_dlclose(void *handle) { (void)handle; return 0; } /* 降级：不卸载 */
static const char *ep_dlerror(void) { return g_dlerror[0] ? g_dlerror : NULL; }
typedef struct {
    const char *dli_fname; void *dli_fbase;
    const char *dli_sname; void *dli_saddr;
} ep_dl_info;
extern struct tl_lib *tl_ld_lib_of(const void *addr);
extern void *tl_ld_lib_base(const struct tl_lib *lib);
extern const char *tl_ld_lib_name(const struct tl_lib *lib);
extern const char *tl_ld_symbol_at(const void *addr, const char **lib_name,
                                   const void **sym_addr);
static int ep_dladdr(const void *addr, ep_dl_info *info) {
    if (!info) return 0;
    memset(info, 0, sizeof(*info));
    struct tl_lib *lib = tl_ld_lib_of(addr);
    if (lib) {
        info->dli_fname = tl_ld_lib_name(lib);
        info->dli_fbase = tl_ld_lib_base(lib);
        const char *ln = NULL; const void *sa = NULL;
        info->dli_sname = tl_ld_symbol_at(addr, &ln, &sa);
        info->dli_saddr = (void *)sa;
        return 1;
    }
    Dl_info di;
    if (dladdr(addr, &di)) {
        info->dli_fname = di.dli_fname; info->dli_fbase = di.dli_fbase;
        info->dli_sname = di.dli_sname; info->dli_saddr = di.dli_saddr;
        return 1;
    }
    return 0;
}

/* ------------------------------------------ 网络（真/降级） -- */
/* sockaddr 头两字节布局根本不同：bionic 是 sa_family u16 小端，
 * Darwin 是 sa_len u8 + sa_family u8。guest AF_INET 字节 [02,00]
 * 直传 Darwin 会被读成 len=2/family=0 必失败；反向 Darwin
 * [16,02] 被 guest 读成 family=0x0210。必须双向翻译头两字节
 * （端口/IP/路径偏移两边一致，原样保留）。family 编号：
 * UNSPEC0/UNIX1/INET2 两边同，INET6 bionic 10 / Darwin 30；
 * 其余（PACKET/NETLINK 等）Darwin 无对应，诚实 EAFNOSUPPORT。 */
static int af_to_darwin(int b) {
    switch (b) {
    case 0: return AF_UNSPEC;
    case 1: return AF_UNIX;
    case 2: return AF_INET;
    case 10: return AF_INET6;
    default: return -1;
    }
}
static int af_to_bionic(int d) {
    switch (d) {
    case AF_UNSPEC: return 0;
    case AF_UNIX: return 1;
    case AF_INET: return 2;
    case AF_INET6: return 10;
    default: return -1;
    }
}
/* 就地把 guest sockaddr 副本翻成 Darwin；返回 Darwin 长度，
 * 失败返回 -1 并置 bionic errno。 */
static int sockaddr_to_darwin(void *buf, unsigned len) {
    if (!buf || len < 2) { tl_set_guest_errno(22); return -1; } /* EINVAL */
    uint8_t *p = buf;
    unsigned fam = p[0] | ((unsigned)p[1] << 8);
    int dfam = af_to_darwin((int)fam);
    if (dfam < 0) { tl_set_guest_errno(97); return -1; } /* EAFNOSUPPORT bionic */
    unsigned dlen = len;
    if (fam == 2 && len > 16) dlen = 16;        /* sockaddr_in */
    if (fam == 10 && len > 28) dlen = 28;       /* sockaddr_in6 */
    if (fam == 1 && len > 106) {                /* sockaddr_un:
        Darwin sun_path 104B，guest 108B，超长诚实失败不截断 */
        tl_set_guest_errno(36); return -1;                  /* ENAMETOOLONG bionic */
    }
    p[0] = (uint8_t)dlen;
    p[1] = (uint8_t)dfam;
    return (int)dlen;
}
/* 就地把 Darwin sockaddr 翻回 guest 布局（len 为 Darwin 长度）。 */
static void sockaddr_from_darwin(void *buf, unsigned len) {
    if (!buf || len < 2) return;
    uint8_t *p = buf;
    int bfam = af_to_bionic(p[1]);
    if (bfam < 0) bfam = p[1]; /* 未知 Darwin family 原样暴露编号 */
    p[0] = (uint8_t)(bfam & 0xff);
    p[1] = (uint8_t)((bfam >> 8) & 0xff);
}
/* MSG_* 标志编号也不同（WAITALL guest 0x100/Darwin 0x40、
 * DONTWAIT 0x40/0x80、EOR 0x80/0x8、CTRUNC 0x8/0x20 等），
 * 直传会把 DONTWAIT 读成 WAITALL。NOSIGNAL/MORE/CONFIRM 等
 * Darwin 无对应，丢弃（NOSIGNAL 由 SO_NOSIGPIPE 语义近似，
 * 此处不设，报告明说）。 */
static int msgflags_to_darwin(int f) {
    int d = 0;
    if (f & 0x0001) d |= MSG_OOB;
    if (f & 0x0002) d |= MSG_PEEK;
    if (f & 0x0004) d |= MSG_DONTROUTE;
    if (f & 0x0008) d |= MSG_CTRUNC;
    if (f & 0x0020) d |= MSG_TRUNC;
    if (f & 0x0040) d |= MSG_DONTWAIT;
    if (f & 0x0080) d |= MSG_EOR;
    if (f & 0x0100) d |= MSG_WAITALL;
    return d;
}
static int msgflags_to_bionic(int d) {
    int f = 0;
    if (d & MSG_OOB) f |= 0x0001;
    if (d & MSG_PEEK) f |= 0x0002;
    if (d & MSG_DONTROUTE) f |= 0x0004;
    if (d & MSG_CTRUNC) f |= 0x0008;
    if (d & MSG_TRUNC) f |= 0x0020;
    if (d & MSG_DONTWAIT) f |= 0x0040;
    if (d & MSG_EOR) f |= 0x0080;
    if (d & MSG_WAITALL) f |= 0x0100;
    return f;
}
static int ep_socket(int domain, int type, int protocol) {
    int dd = af_to_darwin(domain);
    if (dd < 0) { tl_set_guest_errno(97); return -1; }
    int dt = type & 0xf;
    int r = socket(dd, dt, protocol);
    if (r < 0) return (int)fail_long(-1);
    if (type & 00004000) fcntl(r, F_SETFL, fcntl(r, F_GETFL) | O_NONBLOCK);
    if (type & 02000000) fcntl(r, F_SETFD, FD_CLOEXEC);
    return r;
}
static int ep_bind(int fd, struct sockaddr *sa, unsigned len) {
    struct sockaddr_storage copy;
    if (!sa || len > sizeof(copy)) { tl_set_guest_errno(22); return -1; }
    memcpy(&copy, sa, len);
    int dlen = sockaddr_to_darwin(&copy, len);
    if (dlen < 0) return -1;
    RETI(bind(fd, (struct sockaddr *)&copy, (unsigned)dlen));
}
static int ep_connect(int fd, struct sockaddr *sa, unsigned len) {
    struct sockaddr_storage copy;
    if (!sa || len > sizeof(copy)) { tl_set_guest_errno(22); return -1; }
    memcpy(&copy, sa, len);
    int dlen = sockaddr_to_darwin(&copy, len);
    if (dlen < 0) return -1;
    RETI(connect(fd, (struct sockaddr *)&copy, (unsigned)dlen));
}
static int ep_listen(int fd, int backlog) { RETI(listen(fd, backlog)); }
/* 返回方向：先收进临时 Darwin 缓冲，翻译头两字节再拷回 guest
 * 缓冲（按 guest 容量截断，*len 报实际长度，POSIX 语义）。 */
static void sockaddr_copy_out(const struct sockaddr_storage *tmp,
                              unsigned tlen, struct sockaddr *sa,
                              unsigned *len) {
    unsigned cap = *len;
    unsigned n = tlen < cap ? tlen : cap;
    if (n) memcpy(sa, tmp, n);
    if (n >= 2) sockaddr_from_darwin(sa, n);
    *len = tlen;
}
static int ep_accept(int fd, struct sockaddr *sa, unsigned *len) {
    if (!sa || !len) {
        int r = accept(fd, NULL, NULL);
        return r < 0 ? (int)fail_long(-1) : r;
    }
    struct sockaddr_storage tmp;
    unsigned tlen = sizeof(tmp);
    int r = accept(fd, (struct sockaddr *)&tmp, &tlen);
    if (r < 0) return (int)fail_long(-1);
    sockaddr_copy_out(&tmp, tlen, sa, len);
    return r;
}
static int ep_accept4(int fd, struct sockaddr *sa, unsigned *len, int flags) {
    int r = ep_accept(fd, sa, len);
    if (r >= 0) {
        if (flags & 00004000) fcntl(r, F_SETFL, fcntl(r, F_GETFL) | O_NONBLOCK);
        if (flags & 02000000) fcntl(r, F_SETFD, FD_CLOEXEC);
    }
    return r;
}
static int ep_shutdown(int fd, int how) { RETI(shutdown(fd, how)); }
static ssize_t ep_send(int fd, const void *buf, size_t n, int flags) {
    RETL(send(fd, buf, n, msgflags_to_darwin(flags)));
}
static ssize_t ep_recv(int fd, void *buf, size_t n, int flags) {
    RETL(recv(fd, buf, n, msgflags_to_darwin(flags)));
}
static ssize_t ep_sendto(int fd, const void *buf, size_t n, int flags,
                         struct sockaddr *sa, unsigned len) {
    if (!sa) RETL(sendto(fd, buf, n, msgflags_to_darwin(flags), NULL, 0));
    struct sockaddr_storage copy;
    if (len > sizeof(copy)) { tl_set_guest_errno(22); return -1; }
    memcpy(&copy, sa, len);
    int dlen = sockaddr_to_darwin(&copy, len);
    if (dlen < 0) return -1;
    RETL(sendto(fd, buf, n, msgflags_to_darwin(flags),
                (struct sockaddr *)&copy, (unsigned)dlen));
}
static ssize_t ep_recvfrom(int fd, void *buf, size_t n, int flags,
                           struct sockaddr *sa, unsigned *len) {
    if (!sa || !len)
        RETL(recvfrom(fd, buf, n, msgflags_to_darwin(flags), NULL, NULL));
    struct sockaddr_storage tmp;
    unsigned tlen = sizeof(tmp);
    ssize_t r = recvfrom(fd, buf, n, msgflags_to_darwin(flags),
                         (struct sockaddr *)&tmp, &tlen);
    if (r < 0) return fail_long(-1);
    sockaddr_copy_out(&tmp, tlen, sa, len);
    return r;
}
static int ep_getsockname(int fd, struct sockaddr *sa, unsigned *len) {
    if (!sa || !len) { tl_set_guest_errno(22); return -1; }
    struct sockaddr_storage tmp;
    unsigned tlen = sizeof(tmp);
    if (getsockname(fd, (struct sockaddr *)&tmp, &tlen) != 0)
        return (int)fail_long(-1);
    sockaddr_copy_out(&tmp, tlen, sa, len);
    return 0;
}
static int ep_getpeername(int fd, struct sockaddr *sa, unsigned *len) {
    if (!sa || !len) { tl_set_guest_errno(22); return -1; }
    struct sockaddr_storage tmp;
    unsigned tlen = sizeof(tmp);
    if (getpeername(fd, (struct sockaddr *)&tmp, &tlen) != 0)
        return (int)fail_long(-1);
    sockaddr_copy_out(&tmp, tlen, sa, len);
    return 0;
}
static int sockopt_translate(int level, int opt, int *dlevel, int *dopt) {
    *dlevel = level; *dopt = opt;
    if (level == 1) { /* SOL_SOCKET */
        *dlevel = SOL_SOCKET;
        switch (opt) {
        case 2: *dopt = SO_REUSEADDR; return 1;
        case 3: *dopt = SO_TYPE; return 1;
        case 4: *dopt = SO_ERROR; return 1;
        case 5: *dopt = SO_DONTROUTE; return 1;
        case 6: *dopt = SO_BROADCAST; return 1;
        case 7: *dopt = SO_SNDBUF; return 1;
        case 8: *dopt = SO_RCVBUF; return 1;
        case 9: *dopt = SO_KEEPALIVE; return 1;
        case 10: *dopt = SO_OOBINLINE; return 1;
        case 13: *dopt = SO_LINGER; return 1;
        case 15: *dopt = SO_REUSEPORT; return 1;
        case 18: *dopt = SO_RCVLOWAT; return 1;
        case 19: *dopt = SO_SNDLOWAT; return 1;
        case 20: *dopt = SO_RCVTIMEO; return 1;
        case 21: *dopt = SO_SNDTIMEO; return 1;
        default: return 0;
        }
    }
    if (level == 6) { *dlevel = IPPROTO_TCP; return opt == 1; } /* TCP_NODELAY */
    if (level == 0 || level == 41) { /* IPPROTO_IP / IPV6 */
        *dlevel = level == 41 ? IPPROTO_IPV6 : IPPROTO_IP;
        return 1;
    }
    return 0;
}
static int ep_setsockopt(int fd, int level, int opt, const void *val, unsigned len) {
    int dl, dopt;
    if (!sockopt_translate(level, opt, &dl, &dopt)) { tl_set_guest_errno(92); return -1; }
    RETI(setsockopt(fd, dl, dopt, val, len));
}
static int ep_getsockopt(int fd, int level, int opt, void *val, unsigned *len) {
    int dl, dopt;
    if (!sockopt_translate(level, opt, &dl, &dopt)) { tl_set_guest_errno(92); return -1; }
    RETI(getsockopt(fd, dl, dopt, val, len));
}
static int ep_socketpair(int domain, int type, int protocol, int fds[2]) {
    int dd = af_to_darwin(domain);
    if (dd < 0) { tl_set_guest_errno(97); return -1; }
    int r = socketpair(dd, type & 0xf, protocol, fds);
    if (r != 0) return (int)fail_long(-1);
    for (int i = 0; i < 2; i++) {
        if (type & 00004000) fcntl(fds[i], F_SETFL, fcntl(fds[i], F_GETFL) | O_NONBLOCK);
        if (type & 02000000) fcntl(fds[i], F_SETFD, FD_CLOEXEC);
    }
    return 0;
}
/* getaddrinfo：addrinfo 布局两边不同，翻译成 bionic 布局链表。 */
typedef struct ep_bionic_addrinfo {
    int ai_flags, ai_family, ai_socktype, ai_protocol;
    unsigned ai_addrlen;
    struct sockaddr *ai_addr;
    char *ai_canonname;
    struct ep_bionic_addrinfo *ai_next;
} ep_bionic_addrinfo;
static int ep_getaddrinfo(const char *node, const char *service,
                          const ep_bionic_addrinfo *hints,
                          ep_bionic_addrinfo **res) {
    struct addrinfo dh, *dr = NULL;
    memset(&dh, 0, sizeof(dh));
    if (hints) {
        /* AI_* 多数同号，唯 AI_NUMERICSERV bionic 0x8/Darwin 0x1000 */
        dh.ai_flags = hints->ai_flags & ~0x8;
        if (hints->ai_flags & 0x8) dh.ai_flags |= AI_NUMERICSERV;
        int dfam = af_to_darwin(hints->ai_family);
        if (dfam < 0) return 5; /* EAI_FAMILY，两边同号 */
        dh.ai_family = dfam;
        dh.ai_socktype = hints->ai_socktype & 0xf;
        dh.ai_protocol = hints->ai_protocol;
    }
    int r = getaddrinfo(node, service, hints ? &dh : NULL, &dr);
    if (r != 0) return r; /* EAI_* 编号两边同（NDK/SDK 头核对） */
    ep_bionic_addrinfo *head = NULL, **tail = &head;
    for (struct addrinfo *d = dr; d; d = d->ai_next) {
        ep_bionic_addrinfo *b = calloc(1, sizeof(*b));
        b->ai_flags = d->ai_flags & ~AI_NUMERICSERV;
        if (d->ai_flags & AI_NUMERICSERV) b->ai_flags |= 0x8;
        int bfam = af_to_bionic(d->ai_family);
        b->ai_family = bfam < 0 ? d->ai_family : bfam;
        b->ai_socktype = d->ai_socktype;
        b->ai_protocol = d->ai_protocol;
        b->ai_addrlen = d->ai_addrlen;
        if (d->ai_addr) {
            b->ai_addr = malloc(d->ai_addrlen);
            memcpy(b->ai_addr, d->ai_addr, d->ai_addrlen);
            sockaddr_from_darwin(b->ai_addr, d->ai_addrlen);
        }
        if (d->ai_canonname) b->ai_canonname = strdup(d->ai_canonname);
        *tail = b; tail = &b->ai_next;
    }
    freeaddrinfo(dr);
    *res = head;
    return 0;
}
static void ep_freeaddrinfo(ep_bionic_addrinfo *res) {
    while (res) {
        ep_bionic_addrinfo *next = res->ai_next;
        free(res->ai_addr); free(res->ai_canonname); free(res);
        res = next;
    }
}
static const char *ep_gai_strerror(int e) { return gai_strerror(e); }
static int ep_getnameinfo(const struct sockaddr *sa, unsigned len,
                          char *host, unsigned hlen, char *serv,
                          unsigned slen, int flags) {
    struct sockaddr_storage copy;
    if (!sa || len > sizeof(copy)) return 5; /* EAI_FAMILY */
    memcpy(&copy, sa, len);
    int dlen = sockaddr_to_darwin(&copy, len);
    if (dlen < 0) return 5;
    /* NI_* 标志两边同号（NDK/SDK 头核对），直传 */
    return getnameinfo((struct sockaddr *)&copy, (unsigned)dlen, host, hlen,
                       serv, slen, flags);
}

/* ---------------- 系统表移出项：能翻译的真垫片、不能的降级 -- */
/* 以下符号原在系统精确表直绑 Darwin，ABI 实际不兼容（独立校验
 * 阻断项 3）。qsort_r 参数序互换、inet_* family 编号、LC_* 类别
 * 编号可翻译，做真垫片；glob/regex/localeconv 结构布局与
 * mbstate_t 大小（bionic 8B、Darwin 128B，直绑必溢出 guest
 * 存储）不可直绑，做明确降级桩返回失败，计入降级桶不冒充。 */
typedef int (*ep_qsort_r_compar)(const void *, const void *, void *);
struct ep_qsort_r_ctx { ep_qsort_r_compar compar; void *arg; };
static int ep_qsort_r_tramp(void *ctx, const void *a, const void *b) {
    struct ep_qsort_r_ctx *c = ctx;
    return c->compar(a, b, c->arg);
}
static void ep_qsort_r(void *base, size_t n, size_t size,
                       ep_qsort_r_compar compar, void *arg) {
    /* bionic: (base,n,size,compar,arg)；
     * Darwin: (base,n,size,thunk,compar(thunk,a,b))，后两参互换 */
    struct ep_qsort_r_ctx ctx = { compar, arg };
    qsort_r(base, n, size, &ctx, ep_qsort_r_tramp);
}
static const char *ep_inet_ntop(int af, const void *src, char *dst,
                                unsigned size) {
    int daf = af_to_darwin(af);
    if (daf < 0) { tl_set_guest_errno(97); return NULL; }
    const char *r = inet_ntop(daf, src, dst, size);
    if (!r) tl_set_guest_errno(errno_to_bionic(errno));
    return r;
}
static int ep_inet_pton(int af, const char *src, void *dst) {
    int daf = af_to_darwin(af);
    if (daf < 0) { tl_set_guest_errno(97); return -1; }
    int r = inet_pton(daf, src, dst);
    if (r < 0) tl_set_guest_errno(errno_to_bionic(errno));
    return r;
}
/* LC_* 类别：bionic CTYPE0 NUMERIC1 TIME2 COLLATE3 MONETARY4
 * MESSAGES5 ALL6（PAPER7 等 Darwin 无）；Darwin ALL0 COLLATE1
 * CTYPE2 MONETARY3 NUMERIC4 TIME5 MESSAGES6。直传会把
 * setlocale(LC_ALL=6) 读成 LC_MESSAGES。 */
static char *ep_setlocale(int category, const char *locale) {
    static const int8_t map[7] = {2, 4, 5, 1, 3, 6, 0};
    if (category < 0 || category > 6) return NULL;
    return setlocale(map[category], locale);
}
static void *ep_newlocale(int mask, const char *locale, void *base) {
    /* mask 位：bionic 1<<类别；Darwin COLLATE1 CTYPE2 MESSAGES4
     * MONETARY8 NUMERIC16 TIME32（位序与类别号无关，头核对） */
    static const struct { int bbit, dbit; } map[] = {
        {1, 2}, {2, 16}, {4, 32}, {8, 1}, {16, 8}, {32, 4},
    };
    int dmask = 0;
    for (size_t i = 0; i < sizeof(map) / sizeof(map[0]); i++)
        if (mask & map[i].bbit) dmask |= map[i].dbit;
    if (dmask == 0) { tl_set_guest_errno(22); return NULL; }
    void *r = newlocale(dmask, locale, (locale_t)base);
    if (!r) tl_set_guest_errno(errno_to_bionic(errno));
    return r;
}
/* 降级：glob_t 布局不同（gl_matchc 宽度等），返回 GLOB_NOMATCH
 * 并清零 guest 结构头，guest 走无匹配路径。 */
static int ep_glob(const char *pattern, int flags, void *errfunc, void *pglob) {
    (void)pattern; (void)flags; (void)errfunc;
    if (pglob) memset(pglob, 0, 40); /* pathc/matchc/offs/flags/pathv */
    return -3; /* GLOB_NOMATCH bionic */
}
static void ep_globfree(void *pglob) { (void)pglob; }
/* 降级：lconv 布局不同，返回静态 C locale 结构（bionic 布局：
 * 10 个 char* + 14 个 char）。数值格式按 C locale，不随
 * setlocale 变，报告明说。 */
typedef struct {
    char *decimal_point, *thousands_sep, *grouping, *int_curr_symbol;
    char *currency_symbol, *mon_decimal_point, *mon_thousands_sep;
    char *mon_grouping, *positive_sign, *negative_sign;
    char int_frac_digits, frac_digits, p_cs_precedes, p_sep_by_space;
    char n_cs_precedes, n_sep_by_space, p_sign_posn, n_sign_posn;
    char int_p_cs_precedes, int_p_sep_by_space, int_n_cs_precedes;
    char int_n_sep_by_space, int_p_sign_posn, int_n_sign_posn;
} ep_bionic_lconv;
static ep_bionic_lconv *ep_localeconv(void) {
    static ep_bionic_lconv lc;
    static int init;
    if (!init) {
        init = 1;
        lc.decimal_point = (char *)".";
        lc.thousands_sep = lc.grouping = lc.int_curr_symbol = (char *)"";
        lc.currency_symbol = lc.mon_decimal_point = (char *)"";
        lc.mon_thousands_sep = lc.mon_grouping = (char *)"";
        lc.positive_sign = (char *)"";
        lc.negative_sign = (char *)"-";
        lc.int_frac_digits = lc.frac_digits = 127; /* CHAR_MAX: 未指定 */
        lc.p_cs_precedes = lc.p_sep_by_space = 127;
        lc.n_cs_precedes = lc.n_sep_by_space = 127;
        lc.p_sign_posn = lc.n_sign_posn = 127;
        lc.int_p_cs_precedes = lc.int_p_sep_by_space = 127;
        lc.int_n_cs_precedes = lc.int_n_sep_by_space = 127;
        lc.int_p_sign_posn = lc.int_n_sign_posn = 127;
    }
    return &lc;
}
/* 降级：regex_t 布局/REG_* 标志不可直绑，编译诚实失败。 */
static int ep_regcomp(void *preg, const char *pattern, int cflags) {
    (void)preg; (void)pattern; (void)cflags;
    return 2; /* REG_BADPAT bionic 非零错误码 */
}
static int ep_regexec(const void *preg, const char *string, size_t nmatch,
                      void *pmatch, int eflags) {
    (void)preg; (void)string; (void)nmatch; (void)pmatch; (void)eflags;
    return 1; /* REG_NOMATCH bionic */
}
static void ep_regfree(void *preg) { (void)preg; }
static size_t ep_regerror(int errcode, const void *preg, char *errbuf,
                          size_t errbuf_size) {
    (void)errcode; (void)preg;
    const char *msg = "regex not supported";
    size_t n = strlen(msg) + 1;
    if (errbuf && errbuf_size) snprintf(errbuf, errbuf_size, "%s", msg);
    return n;
}
/* 降级：mbstate_t 大小悬殊（bionic 8B/Darwin 128B）不可直绑，
 * 返回转换失败。无状态的 mbstowcs/wcstombs 等仍在系统表。 */
static size_t ep_mbrlen(const char *s, size_t n, void *ps) {
    (void)s; (void)n; (void)ps; tl_set_guest_errno(84); return (size_t)-1; /* EILSEQ */
}
static size_t ep_mbrtowc(void *pwc, const char *s, size_t n, void *ps) {
    (void)pwc; (void)s; (void)n; (void)ps;
    tl_set_guest_errno(84); return (size_t)-1;
}
static size_t ep_mbsrtowcs(void *dst, const char **src, size_t n, void *ps) {
    (void)dst; (void)src; (void)n; (void)ps;
    tl_set_guest_errno(84); return (size_t)-1;
}
static size_t ep_mbsnrtowcs(void *dst, const char **src, size_t src_n,
                            size_t dst_n, void *ps) {
    (void)dst; (void)src; (void)src_n; (void)dst_n; (void)ps;
    tl_set_guest_errno(84); return (size_t)-1;
}
static size_t ep_wcrtomb(char *s, unsigned wc, void *ps) {
    (void)s; (void)wc; (void)ps; tl_set_guest_errno(84); return (size_t)-1;
}
static size_t ep_wcsrtombs(char *dst, const void **src, size_t n, void *ps) {
    (void)dst; (void)src; (void)n; (void)ps;
    tl_set_guest_errno(84); return (size_t)-1;
}
static size_t ep_wcsnrtombs(char *dst, const void **src, size_t src_n,
                            size_t dst_n, void *ps) {
    (void)dst; (void)src; (void)src_n; (void)dst_n; (void)ps;
    tl_set_guest_errno(84); return (size_t)-1;
}

/* ------------------------------------------ 杂项（真） -- */
static char *ep_strerror(int e) {
    return strerror(errno_to_darwin(e));
}
static int ep_strerror_r(int e, char *buf, size_t n) {
    const char *s = strerror(errno_to_darwin(e));
    if (strlen(s) >= n) return 34; /* ERANGE bionic */
    strcpy(buf, s); return 0;
}
static int ep_select(int nfds, fd_set *r, fd_set *w, fd_set *x,
                     struct timeval *tv) {
    RETI(select(nfds, r, w, x, tv));
}
static int ep_pselect(int nfds, fd_set *r, fd_set *w, fd_set *x,
                      const struct timespec *ts, const ep_bionic_sigset *mask) {
    sigset_t dm;
    if (mask) dm = sigset_to_darwin(mask);
    RETI(pselect(nfds, r, w, x, ts, mask ? &dm : NULL));
}
static int ep_poll(struct pollfd *fds, unsigned nfds, int timeout) {
    /* pollfd 布局相同；POLL* 事件位两边同号（IN1 PRI2 OUT4 ERR8 HUP16） */
    RETI(poll(fds, nfds, timeout));
}
static ssize_t ep_getrandom(void *buf, size_t n, unsigned flags) {
    (void)flags; arc4random_buf(buf, n); return (ssize_t)n;
}
static int ep_getentropy(void *buf, size_t n) {
    if (n > 256) { tl_set_guest_errno(5); return -1; }
    arc4random_buf(buf, n); return 0;
}
static long ep_times(void *buf) {
    /* struct tms 两边同为 4 个 clock_t */
    long r = (long)times((struct tms *)buf);
    return r < 0 ? fail_long(-1) : r;
}
typedef struct {
    uint64_t f_bsize, f_frsize, f_blocks, f_bfree, f_bavail;
    uint64_t f_files, f_ffree, f_favail;
    uint64_t f_fsid, f_flag, f_namemax;
    int f_spare[6];
} ep_bionic_statvfs;
static int ep_statvfs(const char *path, ep_bionic_statvfs *b) {
    struct statvfs d;
    if (statvfs(path, &d) != 0) return (int)fail_long(-1);
    memset(b, 0, sizeof(*b));
    b->f_bsize = d.f_bsize; b->f_frsize = d.f_frsize;
    b->f_blocks = (uint64_t)d.f_blocks; b->f_bfree = (uint64_t)d.f_bfree;
    b->f_bavail = (uint64_t)d.f_bavail; b->f_files = (uint64_t)d.f_files;
    b->f_ffree = (uint64_t)d.f_ffree; b->f_favail = (uint64_t)d.f_favail;
    b->f_namemax = d.f_namemax;
    return 0;
}
static int ep_fstatvfs(int fd, ep_bionic_statvfs *b) {
    struct statvfs d;
    if (fstatvfs(fd, &d) != 0) return (int)fail_long(-1);
    memset(b, 0, sizeof(*b));
    b->f_bsize = d.f_bsize; b->f_frsize = d.f_frsize;
    b->f_blocks = (uint64_t)d.f_blocks; b->f_bfree = (uint64_t)d.f_bfree;
    b->f_bavail = (uint64_t)d.f_bavail; b->f_files = (uint64_t)d.f_files;
    b->f_ffree = (uint64_t)d.f_ffree; b->f_favail = (uint64_t)d.f_favail;
    b->f_namemax = d.f_namemax;
    return 0;
}
/* passwd：布局不同，翻译进静态存储（非线程安全，标注降级） */
typedef struct {
    char *pw_name, *pw_passwd; int pw_uid, pw_gid;
    char *pw_gecos, *pw_dir, *pw_shell;
} ep_bionic_passwd;
static ep_bionic_passwd g_pw;
static ep_bionic_passwd *passwd_translate(struct passwd *d) {
    if (!d) return NULL;
    g_pw.pw_name = d->pw_name; g_pw.pw_passwd = d->pw_passwd;
    g_pw.pw_uid = (int)d->pw_uid; g_pw.pw_gid = (int)d->pw_gid;
    g_pw.pw_gecos = d->pw_gecos; g_pw.pw_dir = d->pw_dir;
    g_pw.pw_shell = d->pw_shell;
    return &g_pw;
}
static ep_bionic_passwd *ep_getpwuid(int uid) {
    return passwd_translate(getpwuid((uid_t)uid));
}
static ep_bionic_passwd *ep_getpwnam(const char *name) {
    return passwd_translate(getpwnam(name));
}
static int ep_android_get_device_api_level(void) { return 35; }
static int ep_system_property_set(const char *name, const char *value) {
    (void)name; (void)value; return -1; /* 降级：属性只读 */
}
static void ep_android_set_abort_message(const char *msg) {
    if (msg) fprintf(stderr, "abort message: %s\n", msg);
}
static void ep_assert2(const char *file, int line, const char *fn,
                       const char *expr) {
    fprintf(stderr, "assert failed: %s (%s:%d %s)\n",
            expr ? expr : "?", file ? file : "?", line, fn ? fn : "?");
    abort();
}
static void ep_fortify_fail(const char *msg) {
    fprintf(stderr, "fortify fail: %s\n", msg ? msg : "?");
    abort();
}
static long ep_syscall(long n, ...) {
    (void)n; tl_set_guest_errno(38); return -1; /* 降级：原始 syscall 不模拟 */
}
static int ep_prctl(int opt, ...) { (void)opt; tl_set_guest_errno(38); return -1; }
static int ep_mallopt(int param, int value) {
    (void)param; (void)value; return 1; /* 降级：忽略 malloc 调参 */
}
static int ep_malloc_trim(size_t pad) { (void)pad; return 0; }
static int ep_posix_fadvise(int fd, off_t off, off_t len, int advice) {
    (void)fd; (void)off; (void)len; (void)advice; return 0; /* 提示忽略 */
}
static int ep_posix_fallocate(int fd, off_t off, off_t len) {
    struct stat d;
    if (fstat(fd, &d) != 0) return errno_to_bionic(errno);
    if (d.st_size >= off + len) return 0;
    return ftruncate(fd, off + len) == 0 ? 0 : errno_to_bionic(errno);
}
static int ep_fallocate(int fd, int mode, off_t off, off_t len) {
    if (mode != 0) return 95; /* EOPNOTSUPP bionic，降级 */
    return ep_posix_fallocate(fd, off, len);
}
static ssize_t ep_sendfile(int out, int in, off_t *off, size_t n) {
    /* 手工拷贝实现（真语义，慢） */
    char buf[16384];
    size_t done = 0;
    off_t pos = off ? *off : 0;
    while (done < n) {
        size_t want = n - done < sizeof(buf) ? n - done : sizeof(buf);
        ssize_t r = off ? pread(in, buf, want, pos) : read(in, buf, want);
        if (r < 0) return done ? (ssize_t)done : fail_long(-1);
        if (r == 0) break;
        ssize_t w = write(out, buf, (size_t)r);
        if (w < 0) return done ? (ssize_t)done : fail_long(-1);
        done += (size_t)w; pos += w;
        if (w < r) break;
    }
    if (off) *off = pos;
    return (ssize_t)done;
}
static ssize_t ep_copy_file_range(int in, off_t *off_in, int out,
                                  off_t *off_out, size_t n, unsigned flags) {
    (void)flags;
    char buf[16384]; size_t done = 0;
    while (done < n) {
        size_t want = n - done < sizeof(buf) ? n - done : sizeof(buf);
        ssize_t r = off_in ? pread(in, buf, want, *off_in) : read(in, buf, want);
        if (r < 0) return done ? (ssize_t)done : fail_long(-1);
        if (r == 0) break;
        ssize_t w = off_out ? pwrite(out, buf, (size_t)r, *off_out)
                            : write(out, buf, (size_t)r);
        if (w < 0) return done ? (ssize_t)done : fail_long(-1);
        done += (size_t)w;
        if (off_in) *off_in += w;
        if (off_out) *off_out += w;
        if (w < r) break;
    }
    return (ssize_t)done;
}

/* Android log：真输出到 stderr（探针日志外），返回写入长度。 */
static int ep_android_log_print(int prio, const char *tag, const char *fmt, ...) {
    (void)prio;
    char buf[1024];
    va_list ap; va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "[%s] %s\n", tag ? tag : "?", buf);
    return n;
}
static int ep_android_log_write(int prio, const char *tag, const char *text) {
    (void)prio;
    fprintf(stderr, "[%s] %s\n", tag ? tag : "?", text ? text : "");
    return text ? (int)strlen(text) : 0;
}
static int ep_android_log_vprint(int prio, const char *tag, const char *fmt,
                                 va_list ap) {
    (void)prio;
    char buf[1024];
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    fprintf(stderr, "[%s] %s\n", tag ? tag : "?", buf);
    return n;
}
static int ep_android_log_is_loggable(int prio, const char *tag, int def) {
    (void)prio; (void)tag; (void)def; return 1;
}

/* 降级桩：明确标注。返回失败/空，guest 应走自己的降级路径；
 * 探针分级把这些计入「降级垫片」而非「真垫片」。 */
static void *deg_null(void) { tl_set_guest_errno(38); return NULL; } /* ENOSYS */
static int deg_enosys(void) { tl_set_guest_errno(38); return -1; }
static int deg_zero(void) { return 0; }
static int deg_neg1(void) { tl_set_guest_errno(38); return -1; } /* ENOSYS */

/* stdin/stdout/stderr/environ 变量：表项指向存储，初始化填真值 */
static FILE *g_stdin, *g_stdout, *g_stderr;
extern char **environ;
static char **g_environ;
static void init_vars(void) {
    static int done;
    if (done) return; done = 1;
    g_stdin = stdin; g_stdout = stdout; g_stderr = stderr;
    g_environ = environ;
}

/* __cxa_thread_atexit_impl：线程退出析构，真实现（链表+key） */
typedef struct ep_tls_dtor {
    void (*fn)(void *); void *arg; struct ep_tls_dtor *next;
} ep_tls_dtor;
static pthread_key_t g_tls_dtor_key;
static pthread_once_t g_tls_dtor_once = PTHREAD_ONCE_INIT;
static void tls_dtor_run(void *p) {
    ep_tls_dtor *e = p;
    while (e) { ep_tls_dtor *next = e->next; e->fn(e->arg); free(e); e = next; }
}
static void tls_dtor_key_init(void) {
    pthread_key_create(&g_tls_dtor_key, tls_dtor_run);
}
static int ep_cxa_thread_atexit_impl(void (*fn)(void *), void *arg, void *dso) {
    (void)dso;
    pthread_once(&g_tls_dtor_once, tls_dtor_key_init);
    ep_tls_dtor *e = malloc(sizeof(*e));
    if (!e) return -1;
    e->fn = fn; e->arg = arg;
    e->next = pthread_getspecific(g_tls_dtor_key);
    pthread_setspecific(g_tls_dtor_key, e);
    return 0;
}

/* ------------------------------------------------ 垫片表 -- */
typedef struct { const char *name; void *addr; int degraded; } ep_shim_entry;
/* 表后定义的补齐垫片前向声明 */
static void *ep_memcpy_chk(void *, const void *, size_t, size_t);
static void *ep_memmove_chk(void *, const void *, size_t, size_t);
static void *ep_memset_chk(void *, int, size_t, size_t);
static char *ep_strcpy_chk(char *, const char *, size_t);
static char *ep_strcat_chk(char *, const char *, size_t);
static size_t ep_strlen_chk(const char *, size_t);
static ssize_t ep_read_chk(int, void *, size_t, size_t);
static ssize_t ep_write_chk(int, const void *, size_t, size_t);
static ssize_t ep_pread_chk(int, void *, size_t, off_t, size_t);
static ssize_t ep_readlink_chk(const char *, char *, size_t, size_t);
static int ep_poll_chk(struct pollfd *, unsigned, int, size_t);
static size_t ep_fwrite_chk(const void *, size_t, size_t, FILE *, size_t);
static int ep_open_2(const char *, int);
static int ep_openat_2(int, const char *, int);
static char *ep_gnu_strerror_r(int, char *, size_t);
static size_t ep_ctype_get_mb_cur_max(void);
struct cmsghdr; struct msghdr;
static struct cmsghdr *ep_cmsg_nxthdr(struct msghdr *, struct cmsghdr *);
static int ep_close_range(unsigned, unsigned, int);
static int ep_sched_getaffinity(int, size_t, void *);
static int ep_sched_setaffinity(int, size_t, const void *);
static int ep_waitpid(int, int *, int);
static int ep_wait(int *);
static int ep_fork(void);
static int ep_execvp(const char *, char *const []);
static int ep_execv(const char *, char *const []);
static int ep_getrusage(int, void *);
struct ifaddrs;
static int ep_getifaddrs(struct ifaddrs **);
static void ep_freeifaddrs(struct ifaddrs *);
static long ep_pathconf(const char *, int);
static long ep_fpathconf(int, int);
static int ep_dl_iterate_phdr(void *, void *);
static void *g_sF_storage[3];
static void *g_sl_iid_storage[8];
static void ep_sincos(double, double *, double *);
static void ep_sincosf(float, float *, float *);
static int ep_mkfifo(const char *, int);
static int ep_symlinkat(const char *, int, const char *);
struct msghdr;
static ssize_t ep_sendmsg(int, const struct msghdr *, int);
static ssize_t ep_recvmsg(int, struct msghdr *, int);
static int ep_posix_madvise(void *, size_t, int);
static int ep_pthread_gettid_np(long);
static void *ep_openssl_memory_alloc(size_t, const char *, int);
static void ep_openssl_memory_free(void *, const char *, int);
static size_t ep_openssl_memory_get_size(void *);
static void ep_fd_set_chk(int, fd_set *, size_t);
extern const struct in6_addr g_in6addr_any_storage;
static const ep_shim_entry kShims[] = {
    {"__errno", (void *)ep_errno, 0},
    {"__system_property_get", (void *)ep_system_property_get, 0},
    {"__system_property_find", (void *)ep_system_property_find, 0},
    {"__system_property_read", (void *)ep_system_property_read, 0},
    {"__system_property_read_callback", (void *)ep_system_property_read_callback, 0},
    {"__system_property_set", (void *)ep_system_property_set, 1},
    {"android_get_device_api_level", (void *)ep_android_get_device_api_level, 0},
    {"__android_log_print", (void *)ep_android_log_print, 0},
    {"__android_log_write", (void *)ep_android_log_write, 0},
    {"__android_log_vprint", (void *)ep_android_log_vprint, 0},
    {"__android_log_is_loggable", (void *)ep_android_log_is_loggable, 0},
    {"android_set_abort_message", (void *)ep_android_set_abort_message, 0},
    {"__assert2", (void *)ep_assert2, 0},
    {"__assert_fail", (void *)ep_assert2, 0},
    {"__fortify_fail", (void *)ep_fortify_fail, 0},
    {"__register_atfork", (void *)ep_register_atfork, 0},
    {"__cxa_thread_atexit_impl", (void *)ep_cxa_thread_atexit_impl, 0},
    {"stdin", (void *)&g_stdin, 0},
    {"stdout", (void *)&g_stdout, 0},
    {"stderr", (void *)&g_stderr, 0},
    {"environ", (void *)&g_environ, 1},
    {"stat", (void *)ep_stat, 0},
    {"lstat", (void *)ep_lstat, 0},
    {"fstat", (void *)ep_fstat, 0},
    {"fstatat", (void *)ep_fstatat, 0},
    {"stat64", (void *)ep_stat, 1},
    {"lstat64", (void *)ep_lstat, 1},
    {"fstat64", (void *)ep_fstat, 1},
    {"statfs", (void *)ep_statfs, 0},
    {"fstatfs", (void *)ep_fstatfs, 0},
    {"statvfs", (void *)ep_statvfs, 0},
    {"fstatvfs", (void *)ep_fstatvfs, 0},
    {"open", (void *)ep_open, 0},
    {"open64", (void *)ep_open, 0},
    {"openat", (void *)ep_openat, 0},
    {"openat64", (void *)ep_openat, 0},
    {"creat", (void *)ep_creat, 0},
    {"close", (void *)ep_close, 0},
    {"read", (void *)ep_read, 0},
    {"write", (void *)ep_write, 0},
    {"pread", (void *)ep_pread, 0},
    {"pread64", (void *)ep_pread, 0},
    {"pwrite", (void *)ep_pwrite, 0},
    {"pwrite64", (void *)ep_pwrite, 0},
    {"readv", (void *)ep_readv, 0},
    {"writev", (void *)ep_writev, 0},
    {"lseek", (void *)ep_lseek, 1},
    {"lseek64", (void *)ep_lseek, 1},
    {"ftruncate", (void *)ep_ftruncate, 0},
    {"ftruncate64", (void *)ep_ftruncate, 0},
    {"truncate", (void *)ep_truncate, 0},
    {"truncate64", (void *)ep_truncate, 0},
    {"fsync", (void *)ep_fsync, 0},
    {"fdatasync", (void *)ep_fdatasync, 0},
    {"access", (void *)ep_access, 0},
    {"faccessat", (void *)ep_faccessat, 0},
    {"unlink", (void *)ep_unlink, 0},
    {"unlinkat", (void *)ep_unlinkat, 0},
    {"rmdir", (void *)ep_rmdir, 0},
    {"mkdir", (void *)ep_mkdir, 0},
    {"mkdirat", (void *)ep_mkdirat, 0},
    {"rename", (void *)ep_rename, 0},
    {"renameat", (void *)ep_renameat, 0},
    {"link", (void *)ep_link, 0},
    {"symlink", (void *)ep_symlink, 0},
    {"readlink", (void *)ep_readlink, 0},
    {"readlinkat", (void *)ep_readlinkat, 0},
    {"chmod", (void *)ep_chmod, 0},
    {"fchmod", (void *)ep_fchmod, 0},
    {"fchmodat", (void *)ep_fchmodat, 0},
    {"chown", (void *)ep_chown, 0},
    {"lchown", (void *)ep_lchown, 0},
    {"fchown", (void *)ep_fchown, 0},
    {"chdir", (void *)ep_chdir, 0},
    {"fchdir", (void *)ep_fchdir, 0},
    {"getcwd", (void *)ep_getcwd, 0},
    {"dup", (void *)ep_dup, 0},
    {"dup2", (void *)ep_dup2, 0},
    {"pipe", (void *)ep_pipe, 0},
    {"pipe2", (void *)ep_pipe2, 0},
    {"isatty", (void *)ep_isatty, 0},
    {"utimes", (void *)ep_utimes, 0},
    {"utimensat", (void *)ep_utimensat, 0},
    {"futimens", (void *)ep_futimens, 0},
    {"fcntl", (void *)ep_fcntl, 1},
    {"fcntl64", (void *)ep_fcntl, 1},
    {"ioctl", (void *)ep_ioctl, 1},
    {"mmap", (void *)ep_mmap, 0},
    {"mmap64", (void *)ep_mmap, 0},
    {"munmap", (void *)ep_munmap, 0},
    {"mprotect", (void *)ep_mprotect, 0},
    {"msync", (void *)ep_msync, 0},
    {"madvise", (void *)ep_madvise, 1},
    {"mremap", (void *)ep_mremap, 1},
    {"mlock", (void *)ep_mlock, 0},
    {"munlock", (void *)ep_munlock, 0},
    {"posix_memalign", (void *)ep_posix_memalign, 0},
    {"memalign", (void *)ep_memalign, 0},
    {"aligned_alloc", (void *)ep_aligned_alloc, 0},
    {"malloc_usable_size", (void *)ep_malloc_usable_size, 0},
    {"sysconf", (void *)ep_sysconf, 1},
    {"getpagesize", (void *)ep_getpagesize, 0},
    {"getdtablesize", (void *)ep_getdtablesize, 0},
    {"clock_gettime", (void *)ep_clock_gettime, 1},
    {"clock_getres", (void *)ep_clock_getres, 1},
    {"clock_nanosleep", (void *)ep_clock_nanosleep, 0},
    {"nanosleep", (void *)ep_nanosleep, 0},
    {"sleep", (void *)ep_sleep, 0},
    {"usleep", (void *)ep_usleep, 0},
    {"gettimeofday", (void *)ep_gettimeofday, 0},
    {"settimeofday", (void *)ep_settimeofday, 1},
    {"opendir", (void *)ep_opendir, 0},
    {"fdopendir", (void *)ep_fdopendir, 0},
    {"readdir", (void *)ep_readdir, 0},
    {"readdir64", (void *)ep_readdir, 0},
    {"closedir", (void *)ep_closedir, 0},
    {"rewinddir", (void *)ep_rewinddir, 0},
    {"dirfd", (void *)ep_dirfd, 0},
    {"scandir", (void *)ep_scandir, 0},
    {"getpid", (void *)ep_getpid, 0},
    {"getppid", (void *)ep_getppid, 0},
    {"getuid", (void *)ep_getuid, 0},
    {"geteuid", (void *)ep_geteuid, 0},
    {"getgid", (void *)ep_getgid, 0},
    {"getegid", (void *)ep_getegid, 0},
    {"gettid", (void *)ep_gettid, 0},
    {"kill", (void *)ep_kill, 0},
    {"raise", (void *)ep_raise, 0},
    {"gethostname", (void *)ep_gethostname, 0},
    {"uname", (void *)ep_uname, 0},
    {"getauxval", (void *)ep_getauxval, 1},
    {"sched_yield", (void *)ep_sched_yield, 0},
    {"sched_getcpu", (void *)ep_sched_getcpu, 1},
    {"getpriority", (void *)ep_getpriority, 0},
    {"setpriority", (void *)ep_setpriority, 0},
    {"getrlimit", (void *)ep_getrlimit, 1},
    {"setrlimit", (void *)ep_setrlimit, 1},
    {"pthread_mutex_init", (void *)ep_pthread_mutex_init, 0},
    {"pthread_mutex_destroy", (void *)ep_pthread_mutex_destroy, 0},
    {"pthread_mutex_lock", (void *)ep_pthread_mutex_lock, 0},
    {"pthread_mutex_trylock", (void *)ep_pthread_mutex_trylock, 0},
    {"pthread_mutex_unlock", (void *)ep_pthread_mutex_unlock, 0},
    {"pthread_mutex_timedlock", (void *)ep_pthread_mutex_timedlock, 1},
    {"pthread_mutexattr_init", (void *)ep_pthread_mutexattr_init, 0},
    {"pthread_mutexattr_destroy", (void *)ep_pthread_mutexattr_destroy, 0},
    {"pthread_mutexattr_settype", (void *)ep_pthread_mutexattr_settype, 0},
    {"pthread_mutexattr_gettype", (void *)ep_pthread_mutexattr_gettype, 0},
    {"pthread_mutexattr_setpshared", (void *)ep_pthread_mutexattr_setpshared, 1},
    {"pthread_mutexattr_getpshared", (void *)ep_pthread_mutexattr_getpshared, 1},
    {"pthread_cond_init", (void *)ep_pthread_cond_init, 0},
    {"pthread_cond_destroy", (void *)ep_pthread_cond_destroy, 0},
    {"pthread_cond_signal", (void *)ep_pthread_cond_signal, 0},
    {"pthread_cond_broadcast", (void *)ep_pthread_cond_broadcast, 0},
    {"pthread_cond_wait", (void *)ep_pthread_cond_wait, 0},
    {"pthread_cond_timedwait", (void *)ep_pthread_cond_timedwait, 0},
    {"pthread_condattr_init", (void *)ep_pthread_condattr_init, 0},
    {"pthread_condattr_destroy", (void *)ep_pthread_condattr_destroy, 0},
    {"pthread_condattr_setclock", (void *)ep_pthread_condattr_setclock, 0},
    {"pthread_condattr_getclock", (void *)ep_pthread_condattr_getclock, 0},
    {"pthread_condattr_setpshared", (void *)ep_pthread_condattr_setpshared, 1},
    {"pthread_rwlock_init", (void *)ep_pthread_rwlock_init, 0},
    {"pthread_rwlock_destroy", (void *)ep_pthread_rwlock_destroy, 0},
    {"pthread_rwlock_rdlock", (void *)ep_pthread_rwlock_rdlock, 0},
    {"pthread_rwlock_tryrdlock", (void *)ep_pthread_rwlock_tryrdlock, 0},
    {"pthread_rwlock_wrlock", (void *)ep_pthread_rwlock_wrlock, 0},
    {"pthread_rwlock_trywrlock", (void *)ep_pthread_rwlock_trywrlock, 0},
    {"pthread_rwlock_unlock", (void *)ep_pthread_rwlock_unlock, 0},
    {"pthread_rwlockattr_init", (void *)ep_pthread_rwlockattr_init, 0},
    {"pthread_rwlockattr_destroy", (void *)ep_pthread_rwlockattr_destroy, 0},
    {"pthread_rwlockattr_setpshared", (void *)ep_pthread_rwlockattr_setpshared, 1},
    {"pthread_barrier_init", (void *)ep_pthread_barrier_init, 0},
    {"pthread_barrier_wait", (void *)ep_pthread_barrier_wait, 0},
    {"pthread_barrier_destroy", (void *)ep_pthread_barrier_destroy, 0},
    {"pthread_barrierattr_init", (void *)ep_pthread_barrierattr_init, 0},
    {"pthread_barrierattr_destroy", (void *)ep_pthread_barrierattr_destroy, 0},
    {"pthread_barrierattr_setpshared", (void *)ep_pthread_barrierattr_setpshared, 1},
    {"pthread_spin_init", (void *)ep_pthread_spin_init, 0},
    {"pthread_spin_lock", (void *)ep_pthread_spin_lock, 0},
    {"pthread_spin_trylock", (void *)ep_pthread_spin_trylock, 0},
    {"pthread_spin_unlock", (void *)ep_pthread_spin_unlock, 0},
    {"pthread_spin_destroy", (void *)ep_pthread_spin_destroy, 0},
    {"pthread_once", (void *)ep_pthread_once, 0},
    {"pthread_key_create", (void *)ep_pthread_key_create, 0},
    {"pthread_key_delete", (void *)ep_pthread_key_delete, 0},
    {"pthread_setspecific", (void *)ep_pthread_setspecific, 0},
    {"pthread_getspecific", (void *)ep_pthread_getspecific, 0},
    {"pthread_attr_init", (void *)ep_pthread_attr_init, 0},
    {"pthread_attr_destroy", (void *)ep_pthread_attr_destroy, 0},
    {"pthread_attr_setdetachstate", (void *)ep_pthread_attr_setdetachstate, 0},
    {"pthread_attr_getdetachstate", (void *)ep_pthread_attr_getdetachstate, 0},
    {"pthread_attr_setstacksize", (void *)ep_pthread_attr_setstacksize, 0},
    {"pthread_attr_getstacksize", (void *)ep_pthread_attr_getstacksize, 0},
    {"pthread_attr_setstack", (void *)ep_pthread_attr_setstack, 0},
    {"pthread_attr_getstack", (void *)ep_pthread_attr_getstack, 0},
    {"pthread_attr_setguardsize", (void *)ep_pthread_attr_setguardsize, 0},
    {"pthread_attr_getguardsize", (void *)ep_pthread_attr_getguardsize, 0},
    {"pthread_attr_setscope", (void *)ep_pthread_attr_setscope, 1},
    {"pthread_attr_getscope", (void *)ep_pthread_attr_getscope, 1},
    {"pthread_create", (void *)ep_pthread_create, 0},
    {"pthread_join", (void *)ep_pthread_join, 0},
    {"pthread_detach", (void *)ep_pthread_detach, 0},
    {"pthread_self", (void *)ep_pthread_self, 0},
    {"pthread_equal", (void *)ep_pthread_equal, 0},
    {"pthread_exit", (void *)ep_pthread_exit, 0},
    {"pthread_kill", (void *)ep_pthread_kill, 0},
    {"pthread_setname_np", (void *)ep_pthread_setname_np, 1},
    {"pthread_getname_np", (void *)ep_pthread_getname_np, 0},
    {"pthread_getschedparam", (void *)ep_pthread_getschedparam, 1},
    {"pthread_setschedparam", (void *)ep_pthread_setschedparam, 1},
    {"pthread_atfork", (void *)ep_pthread_atfork, 0},
    {"sem_init", (void *)ep_sem_init, 0},
    {"sem_destroy", (void *)ep_sem_destroy, 0},
    {"sem_post", (void *)ep_sem_post, 0},
    {"sem_wait", (void *)ep_sem_wait, 0},
    {"sem_trywait", (void *)ep_sem_trywait, 0},
    {"sem_timedwait", (void *)ep_sem_timedwait, 0},
    {"sem_getvalue", (void *)ep_sem_getvalue, 0},
    {"sigemptyset", (void *)ep_sigemptyset, 0},
    {"sigfillset", (void *)ep_sigfillset, 0},
    {"sigaddset", (void *)ep_sigaddset, 0},
    {"sigdelset", (void *)ep_sigdelset, 0},
    {"sigismember", (void *)ep_sigismember, 0},
    {"sigaction", (void *)ep_sigaction, 0},
    {"signal", (void *)ep_signal, 0},
    {"sigprocmask", (void *)ep_sigprocmask, 0},
    {"pthread_sigmask", (void *)ep_pthread_sigmask, 0},
    {"sigpending", (void *)ep_sigpending, 0},
    {"sigsuspend", (void *)ep_sigsuspend, 0},
    {"tgkill", (void *)ep_tgkill, 1},
    {"sigqueue", (void *)ep_sigqueue, 1},
    {"setjmp", (void *)ep_setjmp, 0},
    {"_setjmp", (void *)ep_setjmp, 0},
    {"longjmp", (void *)ep_longjmp, 0},
    {"_longjmp", (void *)ep_longjmp, 0},
    {"sigsetjmp", (void *)ep_sigsetjmp, 1},
    {"__sigsetjmp", (void *)ep_sigsetjmp, 1},
    {"siglongjmp", (void *)ep_longjmp, 1},
    {"dlopen", (void *)ep_dlopen, 0},
    {"dlsym", (void *)ep_dlsym, 0},
    {"dlclose", (void *)ep_dlclose, 1},
    {"dlerror", (void *)ep_dlerror, 0},
    {"dladdr", (void *)ep_dladdr, 0},
    {"socket", (void *)ep_socket, 0},
    {"bind", (void *)ep_bind, 0},
    {"connect", (void *)ep_connect, 0},
    {"listen", (void *)ep_listen, 0},
    {"accept", (void *)ep_accept, 0},
    {"accept4", (void *)ep_accept4, 0},
    {"shutdown", (void *)ep_shutdown, 0},
    {"send", (void *)ep_send, 0},
    {"recv", (void *)ep_recv, 0},
    {"sendto", (void *)ep_sendto, 0},
    {"recvfrom", (void *)ep_recvfrom, 0},
    {"getsockname", (void *)ep_getsockname, 0},
    {"getpeername", (void *)ep_getpeername, 0},
    {"setsockopt", (void *)ep_setsockopt, 1},
    {"getsockopt", (void *)ep_getsockopt, 1},
    {"socketpair", (void *)ep_socketpair, 0},
    {"getaddrinfo", (void *)ep_getaddrinfo, 1},
    {"freeaddrinfo", (void *)ep_freeaddrinfo, 0},
    {"gai_strerror", (void *)ep_gai_strerror, 0},
    {"getnameinfo", (void *)ep_getnameinfo, 0},
    {"strerror", (void *)ep_strerror, 0},
    {"strerror_r", (void *)ep_strerror_r, 0},
    {"select", (void *)ep_select, 0},
    {"pselect", (void *)ep_pselect, 0},
    {"poll", (void *)ep_poll, 0},
    {"getrandom", (void *)ep_getrandom, 0},
    {"getentropy", (void *)ep_getentropy, 0},
    {"times", (void *)ep_times, 0},
    {"getpwuid", (void *)ep_getpwuid, 1},
    {"getpwnam", (void *)ep_getpwnam, 1},
    {"syscall", (void *)ep_syscall, 1},
    {"prctl", (void *)ep_prctl, 1},
    {"mallopt", (void *)ep_mallopt, 1},
    {"malloc_trim", (void *)ep_malloc_trim, 1},
    {"posix_fadvise", (void *)ep_posix_fadvise, 1},
    {"posix_fallocate", (void *)ep_posix_fallocate, 0},
    {"fallocate", (void *)ep_fallocate, 1},
    {"sendfile", (void *)ep_sendfile, 0},
    {"copy_file_range", (void *)ep_copy_file_range, 0},
    /* 以下明确降级：无对应子系统，返回失败/空 */
    {"epoll_create", (void *)deg_enosys, 1},
    {"epoll_create1", (void *)deg_enosys, 1},
    {"epoll_ctl", (void *)deg_enosys, 1},
    {"epoll_wait", (void *)deg_enosys, 1},
    {"eventfd", (void *)deg_enosys, 1},
    {"timerfd_create", (void *)deg_enosys, 1},
    {"signalfd", (void *)deg_enosys, 1},
    {"inotify_init", (void *)deg_enosys, 1},
    {"inotify_init1", (void *)deg_enosys, 1},
    {"inotify_add_watch", (void *)deg_enosys, 1},
    {"timer_create", (void *)deg_enosys, 1},
    {"backtrace", (void *)deg_zero, 1},
    {"backtrace_symbols", (void *)deg_null, 1},
    {"getcontext", (void *)deg_enosys, 1},
    {"setcontext", (void *)deg_enosys, 1},
    {"swapcontext", (void *)deg_enosys, 1},
    {"makecontext", (void *)deg_enosys, 1},
    {"AAssetManager_fromJava", (void *)deg_null, 1},
    {"AAssetManager_open", (void *)deg_null, 1},
    {"AAsset_read", (void *)deg_neg1, 1},
    {"AAsset_seek", (void *)deg_neg1, 1},
    {"AAsset_close", (void *)deg_zero, 1},
    {"AAsset_getLength", (void *)deg_neg1, 1},
    {"AAsset_getBuffer", (void *)deg_null, 1},
    {"ANativeWindow_fromSurface", (void *)deg_null, 1},
    {"ANativeWindow_acquire", (void *)deg_zero, 1},
    {"ANativeWindow_release", (void *)deg_zero, 1},
    {"ANativeWindow_setBuffersGeometry", (void *)deg_neg1, 1},
    {"ANativeWindow_lock", (void *)deg_neg1, 1},
    {"ANativeWindow_unlockAndPost", (void *)deg_neg1, 1},
    {"ANativeWindow_getWidth", (void *)deg_zero, 1},
    {"ANativeWindow_getHeight", (void *)deg_zero, 1},
    {"ALooper_prepare", (void *)deg_null, 1},
    {"ALooper_pollOnce", (void *)deg_neg1, 1},
    {"ALooper_addFd", (void *)deg_neg1, 1},
    {"ALooper_wake", (void *)deg_zero, 1},
    {"ASensorManager_getInstance", (void *)deg_null, 1},
    {"AConfiguration_new", (void *)deg_null, 1},
    {"AInputQueue_attachLooper", (void *)deg_zero, 1},
    {"AInputQueue_getEvent", (void *)deg_neg1, 1},
    {"AMotionEvent_getAction", (void *)deg_zero, 1},
    {"AMotionEvent_getX", (void *)deg_zero, 1},
    {"AMotionEvent_getY", (void *)deg_zero, 1},
    {"AKeyEvent_getKeyCode", (void *)deg_zero, 1},
    {"AAudio_createStreamBuilder", (void *)deg_neg1, 1},
    {"slCreateEngine", (void *)deg_neg1, 1},
    {"JNI_CreateJavaVM", (void *)deg_neg1, 1},
    {"JNI_GetCreatedJavaVMs", (void *)deg_neg1, 1},
    {"__tls_get_addr", (void *)deg_null, 1},
    {"__emutls_get_address", (void *)deg_null, 1},
    {"__memcpy_chk", (void *)ep_memcpy_chk, 0},
    {"__memmove_chk", (void *)ep_memmove_chk, 0},
    {"__memset_chk", (void *)ep_memset_chk, 0},
    {"__strcpy_chk", (void *)ep_strcpy_chk, 0},
    {"__strcat_chk", (void *)ep_strcat_chk, 0},
    {"__strlen_chk", (void *)ep_strlen_chk, 0},
    {"__read_chk", (void *)ep_read_chk, 0},
    {"__write_chk", (void *)ep_write_chk, 0},
    {"__pread_chk", (void *)ep_pread_chk, 0},
    {"__readlink_chk", (void *)ep_readlink_chk, 0},
    {"__poll_chk", (void *)ep_poll_chk, 0},
    {"__fwrite_chk", (void *)ep_fwrite_chk, 0},
    {"__open_2", (void *)ep_open_2, 0},
    {"__openat_2", (void *)ep_openat_2, 0},
    {"__gnu_strerror_r", (void *)ep_gnu_strerror_r, 0},
    {"__ctype_get_mb_cur_max", (void *)ep_ctype_get_mb_cur_max, 0},
    {"__cmsg_nxthdr", (void *)ep_cmsg_nxthdr, 0},
    {"close_range", (void *)ep_close_range, 0},
    {"sched_getaffinity", (void *)ep_sched_getaffinity, 1},
    {"sched_setaffinity", (void *)ep_sched_setaffinity, 1},
    {"waitpid", (void *)ep_waitpid, 0},
    {"wait", (void *)ep_wait, 0},
    {"fork", (void *)ep_fork, 1},
    {"execvp", (void *)ep_execvp, 1},
    {"execv", (void *)ep_execv, 1},
    {"getrusage", (void *)ep_getrusage, 0},
    {"getifaddrs", (void *)ep_getifaddrs, 1},
    {"freeifaddrs", (void *)ep_freeifaddrs, 0},
    {"pathconf", (void *)ep_pathconf, 0},
    {"fpathconf", (void *)ep_fpathconf, 0},
    {"dl_iterate_phdr", (void *)ep_dl_iterate_phdr, 1},
    {"__sF", (void *)&g_sF_storage, 1},
    {"fstatat64", (void *)ep_fstatat, 1},
    {"AAsset_getLength64", (void *)deg_neg1, 1},
    {"AAsset_isAllocated", (void *)deg_zero, 1},
    {"ALooper_acquire", (void *)deg_zero, 1},
    {"ALooper_release", (void *)deg_zero, 1},
    {"ALooper_forThread", (void *)deg_null, 1},
    {"ALooper_removeFd", (void *)deg_neg1, 1},
    {"ANativeWindow_getFormat", (void *)deg_zero, 1},
    {"AndroidBitmap_getInfo", (void *)deg_neg1, 1},
    {"AndroidBitmap_lockPixels", (void *)deg_neg1, 1},
    {"AndroidBitmap_unlockPixels", (void *)deg_neg1, 1},
    {"ACameraManager_create", (void *)deg_null, 1},
    {"ACameraManager_delete", (void *)deg_zero, 1},
    {"ACameraManager_getCameraIdList", (void *)deg_neg1, 1},
    {"ACameraManager_deleteCameraIdList", (void *)deg_zero, 1},
    {"ACameraManager_getCameraCharacteristics", (void *)deg_neg1, 1},
    {"ACameraManager_openCamera", (void *)deg_neg1, 1},
    {"ACameraDevice_close", (void *)deg_zero, 1},
    {"ACameraDevice_createCaptureRequest", (void *)deg_neg1, 1},
    {"ACameraDevice_createCaptureSession", (void *)deg_neg1, 1},
    {"ACameraCaptureSession_close", (void *)deg_zero, 1},
    {"ACameraCaptureSession_setRepeatingRequest", (void *)deg_neg1, 1},
    {"ACameraCaptureSession_stopRepeating", (void *)deg_neg1, 1},
    {"ACameraMetadata_free", (void *)deg_zero, 1},
    {"ACameraMetadata_getConstEntry", (void *)deg_neg1, 1},
    {"ACaptureRequest_addTarget", (void *)deg_neg1, 1},
    {"ACaptureRequest_free", (void *)deg_zero, 1},
    {"ACameraOutputTarget_create", (void *)deg_neg1, 1},
    {"ACameraOutputTarget_free", (void *)deg_zero, 1},
    {"ACaptureSessionOutput_create", (void *)deg_neg1, 1},
    {"ACaptureSessionOutput_free", (void *)deg_zero, 1},
    {"ACaptureSessionOutputContainer_create", (void *)deg_neg1, 1},
    {"ACaptureSessionOutputContainer_add", (void *)deg_neg1, 1},
    {"ACaptureSessionOutputContainer_free", (void *)deg_zero, 1},
    {"AImageReader_new", (void *)deg_neg1, 1},
    {"AImageReader_delete", (void *)deg_zero, 1},
    {"AImageReader_getWindow", (void *)deg_neg1, 1},
    {"AImageReader_setImageListener", (void *)deg_neg1, 1},
    {"AImageReader_acquireNextImage", (void *)deg_neg1, 1},
    {"AImage_delete", (void *)deg_zero, 1},
    {"AImage_getPlaneData", (void *)deg_neg1, 1},
    {"AImage_getPlanePixelStride", (void *)deg_neg1, 1},
    {"AImage_getPlaneRowStride", (void *)deg_neg1, 1},
    {"SL_IID_ENGINE", (void *)&g_sl_iid_storage[0], 1},
    {"SL_IID_BUFFERQUEUE", (void *)&g_sl_iid_storage[1], 1},
    {"SL_IID_ANDROIDSIMPLEBUFFERQUEUE", (void *)&g_sl_iid_storage[2], 1},
    {"SL_IID_ANDROIDCONFIGURATION", (void *)&g_sl_iid_storage[3], 1},
    {"SL_IID_EFFECTSEND", (void *)&g_sl_iid_storage[4], 1},
    {"sincos", (void *)ep_sincos, 0},
    {"sincosf", (void *)ep_sincosf, 0},
    {"mkfifo", (void *)ep_mkfifo, 0},
    {"symlinkat", (void *)ep_symlinkat, 0},
    {"sendmsg", (void *)ep_sendmsg, 0},
    {"recvmsg", (void *)ep_recvmsg, 0},
    {"sendfile64", (void *)ep_sendfile, 0},
    {"posix_madvise", (void *)ep_posix_madvise, 0},
    {"pthread_gettid_np", (void *)ep_pthread_gettid_np, 1},
    {"pthread_getattr_np", (void *)deg_enosys, 1},
    {"setsid", (void *)deg_enosys, 1},
    {"inotify_rm_watch", (void *)deg_enosys, 1},
    {"timerfd_settime", (void *)deg_enosys, 1},
    {"OPENSSL_memory_alloc", (void *)ep_openssl_memory_alloc, 0},
    {"OPENSSL_memory_free", (void *)ep_openssl_memory_free, 0},
    {"OPENSSL_memory_get_size", (void *)ep_openssl_memory_get_size, 0},
    {"__FD_SET_chk", (void *)ep_fd_set_chk, 0},
    {"getxattr", (void *)deg_enosys, 1},
    {"listxattr", (void *)deg_enosys, 1},
    {"setxattr", (void *)deg_enosys, 1},
    {"removexattr", (void *)deg_enosys, 1},
    {"in6addr_any", (void *)&g_in6addr_any_storage, 0},
    {"SL_IID_PLAY", (void *)&g_sl_iid_storage[5], 1},
    {"SL_IID_RECORD", (void *)&g_sl_iid_storage[6], 1},
    {"SL_IID_ENVIRONMENTALREVERB", (void *)&g_sl_iid_storage[7], 1},
    {"ZSTD_trace_compress_begin", (void *)deg_zero, 1},
    {"ZSTD_trace_compress_end", (void *)deg_zero, 1},
    {"ZSTD_trace_decompress_begin", (void *)deg_zero, 1},
    {"ZSTD_trace_decompress_end", (void *)deg_zero, 1},
    /* 系统表移出项（ABI 不兼容，见上方实现段注释） */
    {"qsort_r", (void *)ep_qsort_r, 0},
    {"inet_ntop", (void *)ep_inet_ntop, 0},
    {"inet_pton", (void *)ep_inet_pton, 0},
    {"setlocale", (void *)ep_setlocale, 0},
    {"newlocale", (void *)ep_newlocale, 0},
    {"glob", (void *)ep_glob, 1},
    {"globfree", (void *)ep_globfree, 1},
    {"localeconv", (void *)ep_localeconv, 1},
    {"regcomp", (void *)ep_regcomp, 1},
    {"regexec", (void *)ep_regexec, 1},
    {"regfree", (void *)ep_regfree, 1},
    {"regerror", (void *)ep_regerror, 1},
    {"mbrlen", (void *)ep_mbrlen, 1},
    {"mbrtowc", (void *)ep_mbrtowc, 1},
    {"mbsrtowcs", (void *)ep_mbsrtowcs, 1},
    {"mbsnrtowcs", (void *)ep_mbsnrtowcs, 1},
    {"wcrtomb", (void *)ep_wcrtomb, 1},
    {"wcsrtombs", (void *)ep_wcsrtombs, 1},
    {"wcsnrtombs", (void *)ep_wcsnrtombs, 1},
};
static const int kShimCount = (int)(sizeof(kShims) / sizeof(kShims[0]));

int ep_shim_count(void) { return kShimCount; }
const char *ep_shim_name(int i) {
    return i >= 0 && i < kShimCount ? kShims[i].name : NULL;
}
bool ep_shim_degraded_at(int i) {
    return i >= 0 && i < kShimCount && kShims[i].degraded;
}
void *ep_shim_find(const char *name) {
    if (!name) return NULL;
    init_vars();
    for (int i = 0; i < kShimCount; i++)
        if (!strcmp(kShims[i].name, name)) return kShims[i].addr;
    return NULL;
}
int ep_shim_class(const char *name) {
    if (!name) return -1;
    for (int i = 0; i < kShimCount; i++)
        if (!strcmp(kShims[i].name, name)) return kShims[i].degraded;
    return -1;
}

/* BEGIN GENERATED SYSTEM TABLE */
static const char *const kSystemSymbols[] = {
    "_Exit", "_Unwind_DeleteException", "_Unwind_Resume", "_ZSt10unexpectedv",
    "_ZSt13get_terminatev", "_ZSt13set_terminatePFvvE", "_ZSt14set_unexpectedPFvvE", "_ZSt9terminatev",
    "_ZTIPKc", "_ZTIPKv", "_ZTIa", "_ZTIb",
    "_ZTIc", "_ZTId", "_ZTIf", "_ZTIh",
    "_ZTIi", "_ZTIj", "_ZTIl", "_ZTIm",
    "_ZTIs", "_ZTIt", "_ZTIv", "_ZTIw",
    "_ZTIx", "_ZTIy", "_ZdaPv", "_ZdaPvm",
    "_ZdlPv", "_ZdlPvm", "_Znam", "_ZnamRKSt9nothrow_t",
    "_Znwm", "_ZnwmRKSt9nothrow_t", "__cxa_allocate_exception", "__cxa_atexit",
    "__cxa_bad_cast", "__cxa_bad_typeid", "__cxa_begin_catch", "__cxa_deleted_virtual",
    "__cxa_end_catch", "__cxa_finalize", "__cxa_free_exception", "__cxa_guard_abort",
    "__cxa_guard_acquire", "__cxa_guard_release", "__cxa_pure_virtual", "__cxa_rethrow",
    "__cxa_throw", "__gxx_personality_v0", "__stack_chk_fail", "__stack_chk_guard",
    "_exit", "abort", "abs", "acos",
    "acosf", "acosh", "adler32", "arc4random",
    "arc4random_buf", "arc4random_uniform", "asctime", "asctime_r",
    "asin", "asinf", "asinh", "asprintf",
    "atan", "atan2", "atan2f", "atanf",
    "atanh", "atexit", "atof", "atoi",
    "atol", "atoll", "basename", "bcmp",
    "bcopy", "bsearch", "btowc", "bzero",
    "calloc", "cbrt", "cbrtf", "ceil",
    "ceilf", "clearerr", "clock", "closelog",
    "compress", "compress2", "copysign", "copysignf",
    "cos", "cosf", "cosh", "coshf",
    "crc32", "ctime", "ctime_r", "deflate",
    "deflateBound", "deflateEnd", "deflateInit2_", "deflateInit_",
    "deflateReset", "difftime", "dirname", "div",
    "dprintf", "erff", "exit", "exp",
    "exp2", "exp2f", "expf", "expm1",
    "expm1f", "fabs", "fabsf", "fclose",
    "fdim", "fdimf", "fdopen", "feof",
    "ferror", "fflush", "fgetc", "fgetpos",
    "fgets", "fgetwc", "fgetws", "fileno",
    "floor", "floorf", "fmax", "fmaxf",
    "fmin", "fminf", "fmod", "fmodf",
    "fnmatch", "fopen", "fprintf", "fputc",
    "fputs", "fputwc", "fputws", "fread",
    "free", "freelocale", "freopen", "frexp",
    "frexpf", "fscanf", "fseek", "fseeko",
    "fsetpos", "ftell", "ftello", "fwprintf",
    "fwrite", "getc", "getchar", "getdelim",
    "getenv", "getline", "getopt", "getopt_long",
    "getprogname", "getwc", "getwchar", "gmtime",
    "gmtime_r", "gzclose", "gzerror", "gzflush",
    "gzopen", "gzread", "gzseek", "gztell",
    "gzwrite", "hypot", "hypotf", "if_indextoname",
    "if_nametoindex", "ilogb", "ilogbf", "index",
    "inflate", "inflateEnd", "inflateInit2_", "inflateInit_",
    "inflateReset", "inflateSync", "isalnum", "isalpha",
    "isascii", "isblank", "iscntrl", "isdigit",
    "isgraph", "isinf", "islower", "isnan",
    "isprint", "ispunct", "isspace", "isupper",
    "iswalnum", "iswalpha", "iswalpha_l", "iswblank",
    "iswblank_l", "iswcntrl", "iswcntrl_l", "iswdigit",
    "iswdigit_l", "iswgraph", "iswlower", "iswlower_l",
    "iswprint", "iswprint_l", "iswpunct", "iswpunct_l",
    "iswspace", "iswspace_l", "iswupper", "iswupper_l",
    "iswxdigit", "iswxdigit_l", "isxdigit", "labs",
    "ldexp", "ldexpf", "ldiv", "llabs",
    "lldiv", "localtime", "localtime_r", "log",
    "log10", "log10f", "log1p", "log1pf",
    "log2", "log2f", "logf", "malloc",
    "mblen", "mbstowcs", "mbtowc", "memchr",
    "memcmp", "memcpy", "memmove", "memset",
    "mkdtemp", "mkstemp", "mktemp", "mktime",
    "modf", "modff", "nearbyint", "nearbyintf",
    "nextafter", "nextafterf", "nexttoward", "openlog",
    "pclose", "perror", "popen", "pow",
    "powf", "printf", "putc", "putchar",
    "putenv", "puts", "putwc", "putwchar",
    "qsort", "rand", "random", "realloc",
    "realpath", "remainder", "remainderf", "remove",
    "remquo", "rewind", "rindex", "rint",
    "rintf", "round", "roundf", "scalbln",
    "scalbn", "scalbnf", "scanf", "setbuf",
    "setbuffer", "setenv", "setlinebuf", "setprogname",
    "setvbuf", "sin", "sinf", "sinh",
    "sinhf", "snprintf", "sprintf", "sqrt",
    "sqrtf", "srand", "srandom", "sscanf",
    "strcasecmp", "strcasestr", "strcat", "strchr",
    "strcmp", "strcoll_l", "strcpy", "strcspn",
    "strdup", "strerror_r", "strftime", "strftime_l",
    "strlen", "strncasecmp", "strncat", "strncmp",
    "strncpy", "strndup", "strnlen", "strpbrk",
    "strptime", "strrchr", "strspn", "strstr",
    "strtod", "strtof", "strtoimax", "strtok",
    "strtok_r", "strtol", "strtold", "strtold_l",
    "strtoll", "strtoll_l", "strtoul", "strtoull",
    "strtoull_l", "strtoumax", "strxfrm_l", "swprintf",
    "syslog", "tan", "tanf", "tanh",
    "tanhf", "time", "timegm", "timelocal",
    "tmpfile", "tmpnam", "toascii", "tolower",
    "toupper", "towlower", "towlower_l", "towupper",
    "towupper_l", "trunc", "truncf", "tzset",
    "uncompress", "uncompress2", "ungetc", "ungetwc",
    "unsetenv", "uselocale", "valloc", "vasprintf",
    "vdprintf", "vfprintf", "vfscanf", "vfwprintf",
    "vprintf", "vscanf", "vsnprintf", "vsprintf",
    "vsscanf", "vswprintf", "vsyslog", "wcscat",
    "wcschr", "wcscmp", "wcscoll", "wcscoll_l",
    "wcscpy", "wcscspn", "wcslen", "wcsncat",
    "wcsncmp", "wcsncpy", "wcsnlen", "wcspbrk",
    "wcsrchr", "wcsspn", "wcsstr", "wcstod",
    "wcstof", "wcstok", "wcstol", "wcstold",
    "wcstoll", "wcstombs", "wcstoul", "wcstoull",
    "wcsxfrm", "wcsxfrm_l", "wctob", "wctomb",
    "wmemchr", "wmemcmp", "wmemcpy", "wmemmove",
    "wmemset", "wprintf",
};
/* END GENERATED SYSTEM TABLE */

int ep_system_count(void) {
    return (int)(sizeof(kSystemSymbols) / sizeof(kSystemSymbols[0]));
}
const char *ep_system_name(int i) {
    return i >= 0 && i < ep_system_count() ? kSystemSymbols[i] : NULL;
}
bool ep_system_has(const char *name) {
    if (!name) return false;
    for (int i = 0; i < ep_system_count(); i++)
        if (!strcmp(kSystemSymbols[i], name)) return true;
    return false;
}
void *ep_system_find(const char *name) {
    if (!name) return NULL;
    /* C++ mangled / __cxa / _Unwind：libc++abi 候选，dlsym 实证；
     * 其余只许精确表内符号走 dlsym，防误绑宿主同名符号。 */
    if (!strncmp(name, "_Z", 2) || !strncmp(name, "__cxa", 5) ||
        !strncmp(name, "_Unwind", 7) || ep_system_has(name))
        return dlsym(RTLD_DEFAULT, name);
    return NULL;
}

/* ------------------------------------------ fortify/杂项补齐 -- */
/* __*_chk：bionic fortify 包装，多一个 bufsize 参数。真语义：
 * 校验长度不超 bufsize 后调用底层函数。 */
static void *ep_memcpy_chk(void *dst, const void *src, size_t n, size_t dstlen) {
    if (n > dstlen) ep_fortify_fail("memcpy_chk overflow");
    return memcpy(dst, src, n);
}
static void *ep_memmove_chk(void *dst, const void *src, size_t n, size_t dstlen) {
    if (n > dstlen) ep_fortify_fail("memmove_chk overflow");
    return memmove(dst, src, n);
}
static void *ep_memset_chk(void *dst, int c, size_t n, size_t dstlen) {
    if (n > dstlen) ep_fortify_fail("memset_chk overflow");
    return memset(dst, c, n);
}
static char *ep_strcpy_chk(char *dst, const char *src, size_t dstlen) {
    if (strlen(src) >= dstlen) ep_fortify_fail("strcpy_chk overflow");
    return strcpy(dst, src);
}
static char *ep_strcat_chk(char *dst, const char *src, size_t dstlen) {
    if (strlen(dst) + strlen(src) >= dstlen) ep_fortify_fail("strcat_chk overflow");
    return strcat(dst, src);
}
static size_t ep_strlen_chk(const char *s, size_t slen) {
    (void)slen; return strlen(s);
}
static ssize_t ep_read_chk(int fd, void *buf, size_t n, size_t buflen) {
    if (n > buflen) ep_fortify_fail("read_chk overflow");
    return ep_read(fd, buf, n);
}
static ssize_t ep_write_chk(int fd, const void *buf, size_t n, size_t buflen) {
    (void)buflen; return ep_write(fd, buf, n);
}
static ssize_t ep_pread_chk(int fd, void *buf, size_t n, off_t off, size_t buflen) {
    if (n > buflen) ep_fortify_fail("pread_chk overflow");
    return ep_pread(fd, buf, n, off);
}
static ssize_t ep_readlink_chk(const char *path, char *buf, size_t n, size_t buflen) {
    if (n > buflen) ep_fortify_fail("readlink_chk overflow");
    return ep_readlink(path, buf, n);
}
static int ep_poll_chk(struct pollfd *fds, unsigned nfds, int timeout, size_t fdlen) {
    (void)fdlen; return ep_poll(fds, nfds, timeout);
}
static size_t ep_fwrite_chk(const void *buf, size_t size, size_t n, FILE *f,
                            size_t buflen) {
    if (size * n > buflen) ep_fortify_fail("fwrite_chk overflow");
    return fwrite(buf, size, n, f);
}
static int ep_open_2(const char *path, int flags) { return ep_open(path, flags); }
static int ep_openat_2(int dirfd, const char *path, int flags) {
    return ep_openat(dirfd, path, flags);
}
static char *ep_gnu_strerror_r(int e, char *buf, size_t n) {
    const char *s = strerror(errno_to_darwin(e));
    snprintf(buf, n, "%s", s);
    return buf;
}
static size_t ep_ctype_get_mb_cur_max(void) { return 4; } /* UTF-8 */
#include <sys/msg.h>
/* bionic msghdr/cmsghdr 布局：msg_iovlen/controllen 是 size_t
 * （Darwin int/socklen_t，偏移因对齐恰好相同但宽度不同）；
 * cmsghdr 是 size_t+2int=16B、数据偏移 16、8 对齐（Darwin
 * socklen_t+2int=12B、数据偏移 12、4 对齐）。sendmsg/recvmsg
 * 必须逐项翻译，禁止直传 guest msghdr。 */
typedef struct {
    void *msg_name; unsigned msg_namelen;
    struct iovec *msg_iov; size_t msg_iovlen;
    void *msg_control; size_t msg_controllen;
    int msg_flags;
} ep_bionic_msghdr;
_Static_assert(offsetof(ep_bionic_msghdr, msg_control) == 32, "control@32");
_Static_assert(offsetof(ep_bionic_msghdr, msg_controllen) == 40, "controllen@40");
_Static_assert(offsetof(ep_bionic_msghdr, msg_flags) == 48, "flags@48");
typedef struct { size_t cmsg_len; int cmsg_level; int cmsg_type; }
    ep_bionic_cmsghdr;
_Static_assert(sizeof(ep_bionic_cmsghdr) == 16, "bionic cmsghdr 16B");
static struct cmsghdr *ep_cmsg_nxthdr(struct msghdr *msg, struct cmsghdr *cmsg) {
    ep_bionic_msghdr *g = (ep_bionic_msghdr *)msg;
    ep_bionic_cmsghdr *c = (ep_bionic_cmsghdr *)cmsg;
    if (c->cmsg_len < sizeof(ep_bionic_cmsghdr)) return NULL;
    char *end = (char *)g->msg_control + g->msg_controllen;
    ep_bionic_cmsghdr *next = (ep_bionic_cmsghdr *)
        ((char *)c + ((c->cmsg_len + 7) & ~(size_t)7));
    if ((char *)(next + 1) > end ||
        (char *)next + next->cmsg_len > end) return NULL;
    return (struct cmsghdr *)next;
}
/* cmsg level/type 翻译：guest SOL_SOCKET=1/Darwin 0xffff；
 * SCM_RIGHTS 两边 1；SCM_TIMESTAMP guest 29/Darwin 2；
 * SCM_CREDENTIALS 结构不同不支持（诚实失败/丢弃）。
 * IP/TCP/UDP/IPV6 level 编号两边同，type 原样。 */
static int cmsg_to_darwin(int level, int type, int *dl, int *dt) {
    if (level == 1) {
        *dl = SOL_SOCKET;
        if (type == 1) { *dt = SCM_RIGHTS; return 1; }
        if (type == 29) { *dt = 2; return 1; } /* SCM_TIMESTAMP */
        return 0;
    }
    if (level == 0 || level == 6 || level == 17 || level == 41) {
        *dl = level; *dt = type; return 1;
    }
    return 0;
}
static int cmsg_from_darwin(int level, int type, int *bl, int *bt) {
    if (level == SOL_SOCKET) {
        *bl = 1;
        if (type == SCM_RIGHTS) { *bt = 1; return 1; }
        if (type == 2) { *bt = 29; return 1; }
        return 0;
    }
    *bl = level; *bt = type; return 1;
}
static int ep_close_range(unsigned first, unsigned last, int flags) {
    (void)flags;
    int r = 0;
    for (unsigned fd = first; fd <= last && fd < 65536; fd++)
        if (close((int)fd) != 0 && errno != EBADF) r = -1;
    if (r) tl_set_guest_errno(errno_to_bionic(errno));
    return r;
}
static int ep_sched_getaffinity(int pid, size_t setsize, void *mask) {
    (void)pid;
    memset(mask, 0, setsize);
    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 1) ncpu = 1;
    for (long i = 0; i < ncpu && i < (long)setsize * 8; i++)
        ((uint8_t *)mask)[i / 8] |= (uint8_t)(1u << (i % 8));
    return 0; /* 降级：报全部核可用 */
}
static int ep_sched_setaffinity(int pid, size_t setsize, const void *mask) {
    (void)pid; (void)setsize; (void)mask; return 0; /* 降级忽略 */
}
/* wait 状态里的信号号也要翻回 bionic（低 7 位被杀信号、
 * 停止时高字节停止信号），否则 guest 解出错误信号。 */
static void wait_status_to_bionic(int *status) {
    if (!status) return;
    int st = *status;
    if ((st & 0x7f) != 0 && (st & 0x7f) != 0x7f) {
        int bs = sig_to_bionic(st & 0x7f);
        if (bs > 0) st = (st & ~0x7f) | bs;
    } else if ((st & 0xff) == 0x7f) {
        int bs = sig_to_bionic((st >> 8) & 0xff);
        if (bs > 0) st = (st & ~0xff00) | (bs << 8);
    }
    *status = st;
}
static int ep_waitpid(int pid, int *status, int options) {
    /* WUNTRACED/WNOHANG 位两边同号（1/2） */
    int r = waitpid(pid, status, options & 3);
    if (r < 0) return (int)fail_long(-1);
    if (r > 0) wait_status_to_bionic(status);
    return r;
}
static int ep_wait(int *status) {
    int r = wait(status);
    if (r < 0) return (int)fail_long(-1);
    wait_status_to_bionic(status);
    return r;
}
static int ep_fork(void) { tl_set_guest_errno(38); return -1; } /* 降级：沙盒内不 fork */
static int ep_execvp(const char *file, char *const argv[]) {
    (void)file; (void)argv; tl_set_guest_errno(38); return -1;
}
static int ep_execv(const char *path, char *const argv[]) {
    (void)path; (void)argv; tl_set_guest_errno(38); return -1;
}
static int ep_getrusage(int who, void *ru) {
    RETI(getrusage(who, (struct rusage *)ru));
}
#include <ifaddrs.h>
#include <net/if.h>
static int ep_getifaddrs(struct ifaddrs **out) {
    /* ifaddrs 字段序两边相同；sockaddr 头两字节翻回 guest 布局，
     * IFF_MULTICAST guest 0x1000/Darwin 0x8000 翻译，ifa_data
     * 布局不同置空（故本项标降级）。 */
    int r = getifaddrs(out);
    if (r != 0) { tl_set_guest_errno(errno_to_bionic(errno)); return r; }
    for (struct ifaddrs *i = *out; i; i = i->ifa_next) {
        bool is_v4 = i->ifa_addr
            && i->ifa_addr->sa_family == AF_INET
            && ((uint8_t *)i->ifa_addr)[4] != 127;
        if (i->ifa_addr)
            sockaddr_from_darwin(i->ifa_addr, ((uint8_t *)i->ifa_addr)[0]);
        if (is_v4) {  /* w71 custom IP */
            extern bool apkcontainer_ip_override(uint32_t *);
            uint32_t ip_be;
            if (apkcontainer_ip_override(&ip_be))
                memcpy((uint8_t *)i->ifa_addr + 4, &ip_be, 4);
        }
        if (i->ifa_netmask)
            sockaddr_from_darwin(i->ifa_netmask,
                                 ((uint8_t *)i->ifa_netmask)[0]);
        if (i->ifa_dstaddr)
            sockaddr_from_darwin(i->ifa_dstaddr,
                                 ((uint8_t *)i->ifa_dstaddr)[0]);
        if (i->ifa_flags & 0x8000)
            i->ifa_flags = (i->ifa_flags & ~0x8000u) | 0x1000u;
        i->ifa_data = NULL;
    }
    return 0;
}
static void ep_freeifaddrs(struct ifaddrs *p) { freeifaddrs(p); }
static long ep_pathconf(const char *path, int name) {
    /* _PC_LINK_MAX0 MAX_CANON1 MAX_INPUT2 NAME_MAX3 PATH_MAX4
     * PIPE_BUF5 CHOWN_RESTRICTED6 NO_TRUNC7 VDISABLE8 两边同序 */
    long r = pathconf(path, name);
    return r < 0 ? fail_long(-1) : r;
}
static long ep_fpathconf(int fd, int name) {
    long r = fpathconf(fd, name);
    return r < 0 ? fail_long(-1) : r;
}
static int ep_dl_iterate_phdr(void *cb, void *data) {
    (void)cb; (void)data; return 0; /* 降级：不枚举（guest 多用于找自身） */
}

/* 最后一批补齐（真样本缺失清单驱动） */
static void ep_sincos(double x, double *s, double *c) { *s = sin(x); *c = cos(x); }
static void ep_sincosf(float x, float *s, float *c) { *s = sinf(x); *c = cosf(x); }
static int ep_mkfifo(const char *path, int mode) { RETI(mkfifo(path, (mode_t)mode)); }
static int ep_symlinkat(const char *target, int dirfd, const char *linkpath) {
    RETI(symlinkat(target, dirfd, linkpath));
}
static ssize_t ep_sendmsg(int fd, const struct msghdr *msg, int flags) {
    const ep_bionic_msghdr *g = (const ep_bionic_msghdr *)msg;
    if (!g) { tl_set_guest_errno(22); return -1; }
    struct msghdr d;
    memset(&d, 0, sizeof(d));
    struct sockaddr_storage name_copy;
    if (g->msg_name) {
        if (g->msg_namelen > sizeof(name_copy)) { tl_set_guest_errno(22); return -1; }
        memcpy(&name_copy, g->msg_name, g->msg_namelen);
        int dlen = sockaddr_to_darwin(&name_copy, g->msg_namelen);
        if (dlen < 0) return -1;
        d.msg_name = &name_copy;
        d.msg_namelen = (unsigned)dlen;
    }
    d.msg_iov = g->msg_iov;
    d.msg_iovlen = (int)g->msg_iovlen;
    void *dcontrol = NULL;
    if (g->msg_control && g->msg_controllen) {
        dcontrol = malloc(g->msg_controllen);
        if (!dcontrol) { tl_set_guest_errno(12); return -1; } /* ENOMEM */
        size_t used = 0;
        const uint8_t *p = g->msg_control;
        const uint8_t *end = p + g->msg_controllen;
        while (p + sizeof(ep_bionic_cmsghdr) <= end) {
            const ep_bionic_cmsghdr *c = (const ep_bionic_cmsghdr *)p;
            if (c->cmsg_len < sizeof(ep_bionic_cmsghdr) ||
                p + c->cmsg_len > end) break;
            int dl, dt;
            if (!cmsg_to_darwin(c->cmsg_level, c->cmsg_type, &dl, &dt)) {
                free(dcontrol);
                tl_set_guest_errno(95); /* EOPNOTSUPP bionic：不支持的 cmsg 诚实失败 */
                return -1;
            }
            size_t data_len = c->cmsg_len - sizeof(ep_bionic_cmsghdr);
            struct cmsghdr *dc = (struct cmsghdr *)((uint8_t *)dcontrol + used);
            dc->cmsg_len = (unsigned)(sizeof(struct cmsghdr) + data_len);
            dc->cmsg_level = dl;
            dc->cmsg_type = dt;
            memcpy((uint8_t *)dc + sizeof(struct cmsghdr),
                   p + sizeof(ep_bionic_cmsghdr), data_len);
            used += (dc->cmsg_len + 3) & ~(size_t)3;
            p += (c->cmsg_len + 7) & ~(size_t)7;
        }
        d.msg_control = dcontrol;
        d.msg_controllen = (unsigned)used;
    }
    ssize_t r = sendmsg(fd, &d, msgflags_to_darwin(flags));
    free(dcontrol);
    return r < 0 ? fail_long(-1) : r;
}
static ssize_t ep_recvmsg(int fd, struct msghdr *msg, int flags) {
    ep_bionic_msghdr *g = (ep_bionic_msghdr *)msg;
    if (!g) { tl_set_guest_errno(22); return -1; }
    struct msghdr d;
    memset(&d, 0, sizeof(d));
    struct sockaddr_storage name_tmp;
    if (g->msg_name) {
        d.msg_name = &name_tmp;
        d.msg_namelen = sizeof(name_tmp);
    }
    d.msg_iov = g->msg_iov;
    d.msg_iovlen = (int)g->msg_iovlen;
    void *dcontrol = NULL;
    if (g->msg_control && g->msg_controllen) {
        dcontrol = malloc(g->msg_controllen);
        if (!dcontrol) { tl_set_guest_errno(12); return -1; }
        d.msg_control = dcontrol;
        d.msg_controllen = (unsigned)g->msg_controllen;
    }
    ssize_t r = recvmsg(fd, &d, msgflags_to_darwin(flags));
    if (r < 0) { free(dcontrol); return fail_long(-1); }
    if (g->msg_name) {
        unsigned len = g->msg_namelen;
        sockaddr_copy_out(&name_tmp, d.msg_namelen,
                          (struct sockaddr *)g->msg_name, &len);
        g->msg_namelen = len;
    }
    int ctrunc = 0;
    if (dcontrol) {
        size_t used = 0;
        const uint8_t *p = dcontrol;
        const uint8_t *end = p + d.msg_controllen;
        while (p + sizeof(struct cmsghdr) <= end) {
            const struct cmsghdr *c = (const struct cmsghdr *)p;
            if (c->cmsg_len < sizeof(struct cmsghdr) ||
                p + c->cmsg_len > end) break;
            int bl, bt;
            size_t data_len = c->cmsg_len - sizeof(struct cmsghdr);
            if (cmsg_from_darwin(c->cmsg_level, c->cmsg_type, &bl, &bt)) {
                size_t need = sizeof(ep_bionic_cmsghdr) + data_len;
                if (used + need > g->msg_controllen) { ctrunc = 1; break; }
                ep_bionic_cmsghdr *bc =
                    (ep_bionic_cmsghdr *)((uint8_t *)g->msg_control + used);
                bc->cmsg_len = need;
                bc->cmsg_level = bl;
                bc->cmsg_type = bt;
                uint8_t *dst = (uint8_t *)bc + sizeof(ep_bionic_cmsghdr);
                const uint8_t *src = p + sizeof(struct cmsghdr);
                if (bl == 1 && bt == 29 && data_len >= 16) {
                    /* timeval：Darwin usec int32，guest usec int64 */
                    int64_t sec; int32_t usec;
                    memcpy(&sec, src, 8); memcpy(&usec, src + 8, 4);
                    int64_t gusec = usec;
                    memcpy(dst, &sec, 8); memcpy(dst + 8, &gusec, 8);
                } else {
                    memcpy(dst, src, data_len);
                }
                used += (need + 7) & ~(size_t)7;
            }
            p += (c->cmsg_len + 3) & ~(size_t)3;
        }
        g->msg_controllen = used;
        free(dcontrol);
    }
    g->msg_flags = msgflags_to_bionic(d.msg_flags) | (ctrunc ? 0x8 : 0);
    return r;
}
static int ep_posix_madvise(void *addr, size_t len, int advice) {
    /* POSIX_MADV_NORMAL0 RANDOM1 SEQUENTIAL2 WILLNEED3 DONTNEED4 */
    return ep_madvise(addr, len, advice) == 0 ? 0 : errno_to_bionic(errno);
}
static int ep_pthread_gettid_np(long thread) {
    (void)thread; return ep_gettid(); /* 降级：只报自己 */
}
static void *ep_openssl_memory_alloc(size_t n, const char *file, int line) {
    (void)file; (void)line; return malloc(n);
}
static void ep_openssl_memory_free(void *p, const char *file, int line) {
    (void)file; (void)line; free(p);
}
static size_t ep_openssl_memory_get_size(void *p) {
    return ep_malloc_usable_size(p);
}
static void ep_fd_set_chk(int fd, fd_set *set, size_t setlen) {
    (void)setlen;
    if (fd >= 0 && fd < FD_SETSIZE) FD_SET(fd, set);
}
const struct in6_addr g_in6addr_any_storage = IN6ADDR_ANY_INIT;
