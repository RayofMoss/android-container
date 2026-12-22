/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * Writing to code, for guests that patch it: Geode, which hooks Geometry Dash by overwriting the first instructions of its
 * functions and building trampolines in executable memory it maps for itself.
 *
 * On a phone, memory can be executable or writable, never both: every library's code is in the executable view of the JIT
 * region (husk-tl-xmem.c), and the same pages are writable only through the second view, a fixed distance away. A hooking
 * library does not know that; it asks mprotect for write access and then stores straight into the code. So:
 *
 *   - mprotect on the JIT region says yes and changes nothing (the real permissions must stay as they are);
 *   - mmap for executable memory hands out a piece of the JIT region;
 *   - a store into the executable view faults, and the fault handler performs it through the writable view -- the store
 *     instruction is decoded from the faulting PC, its value read from the saved registers -- flushes the instruction cache
 *     for the bytes it changed, and resumes after the instruction.
 *
 * Patching happens a few hundred times while a mod loader starts, so a fault per store costs nothing that shows. Off unless
 * a driver turns it on (tl_codewrite_enable), so no other game's crash ever passes through here.
 */
#define _XOPEN_SOURCE 700
#define _DARWIN_C_SOURCE
#include "husk-tl-codewrite.h"

#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ucontext.h>
#include <unistd.h>

#include "husk-tl-bionic.h"
#include "husk-tl-ld.h"
#include "husk-tl-xmem.h"

extern int tl_log_sink_fd;   /* husk-tl-load.c: container_boot.log */
static volatile bool g_on;
static void on_fault(int sig, siginfo_t *info, void *uc);
static struct sigaction g_prev_bus, g_prev_segv;
static volatile long g_emulated;

bool tl_codewrite_enabled(void) { return g_on; }
long tl_codewrite_count(void) { return g_emulated; }

static int64_t sext(uint64_t v, int bits) { return (int64_t)(v << (64 - bits)) >> (64 - bits); }

/* A general register as a store sees it: 31 is the zero register for the value, the stack pointer for the base. */
static uint64_t xreg(const struct __darwin_arm_thread_state64 *ss, unsigned r, bool sp)
{
    if (r == 31) return sp ? ss->__sp : 0;
    if (r == 29) return ss->__fp;
    if (r == 30) return ss->__lr;
    return ss->__x[r];
}
static void set_xreg(struct __darwin_arm_thread_state64 *ss, unsigned r, uint64_t v)
{
    if (r == 31) ss->__sp = v;
    else if (r == 29) ss->__fp = v;
    else if (r == 30) ss->__lr = v;
    else ss->__x[r] = v;
}

/* Store `bytes` of a register's value at the executable address `addr`, through the writable view. */
static bool put(uint64_t addr, const void *value, unsigned bytes)
{
    if (tl_xmem_is_rx((const void *)addr) && tl_xmem_is_rx((const void *)(addr + bytes - 1))) {
        memcpy((void *)(addr + (uint64_t)tl_xmem_delta()), value, bytes);
        tl_xmem_flush((const void *)addr, bytes);
        return true;
    }
    /* An AOT dylib's image is r-x; the loader keeps a writable copy of each data page after it. */
    void *w = tl_ld_aot_writable((const void *)addr, bytes);
    if (!w) return false;
    memcpy(w, value, bytes);
    return true;
}

static void reg_bytes(const mcontext_t mc, bool simd, unsigned r, unsigned bytes, uint8_t out[16])
{
    memset(out, 0, 16);
    if (simd) memcpy(out, &mc->__ns.__v[r], bytes);
    else { uint64_t v = xreg(&mc->__ss, r, false); memcpy(out, &v, bytes > 8 ? 8 : bytes); }
}

/* The store at the faulting PC, done through the writable view. False if it is not a store this understands. */
static bool emulate(mcontext_t mc)
{
    struct __darwin_arm_thread_state64 *ss = &mc->__ss;
    uint32_t insn = *(const uint32_t *)ss->__pc;
    uint8_t buf[16];

    /* DC ZVA: memset zeroes whole blocks this way. */
    if ((insn & 0xFFFFFFE0u) == 0xD50B7420u) {
        uint64_t dczid;
        __asm__ volatile("mrs %0, dczid_el0" : "=r"(dczid));
        unsigned block = 4u << (dczid & 0xF);
        uint64_t a = xreg(ss, insn & 31, false) & ~(uint64_t)(block - 1);
        static const uint8_t zero[256];
        for (unsigned done = 0; done < block; done += 16) if (!put(a + done, zero, 16)) return false;
        return true;
    }

    unsigned rt = insn & 31, rn = (insn >> 5) & 31;
    bool simd = (insn >> 26) & 1;

    /* Atomics, as compiled for the C++ runtime's std::atomic and Dart's BSS set-up. A fault means the address is in the executable
     * view, which only this thread is writing at that moment in practice (start-up initialisation), so the store is done plainly. */
    {
        unsigned bytes = 1u << (insn >> 30);
        uint64_t a = xreg(ss, rn, true);
        if ((insn & 0x3FE07C00u) == 0x08007C00u) {                 /* STXR / STLXR Ws, Rt, [Xn]: store, and report success in Ws */
            reg_bytes(mc, false, rt, bytes, buf);
            if (!put(a, buf, bytes)) return false;
            set_xreg(ss, (insn >> 16) & 31, 0);
            return true;
        }
        if ((insn & 0x3FFFFC00u) == 0x089FFC00u) {                 /* STLR Rt, [Xn] */
            reg_bytes(mc, false, rt, bytes, buf);
            return put(a, buf, bytes);
        }
        if ((insn & 0x3FA07C00u) == 0x08A07C00u) {                 /* CAS{A}{L} Rs, Rt, [Xn]: store Rt if [Xn] == Rs; Rs gets the old value */
            unsigned rs = (insn >> 16) & 31;
            uint64_t old = 0, want = xreg(ss, rs, false), mask = bytes == 8 ? ~0ull : ((1ull << (8 * bytes)) - 1);
            const void *src = tl_ld_aot_writable((const void *)a, bytes);
            memcpy(&old, src ? src : (const void *)a, bytes);
            if ((old & mask) == (want & mask)) {
                reg_bytes(mc, false, rt, bytes, buf);
                if (!put(a, buf, bytes)) return false;
            }
            set_xreg(ss, rs, old);
            return true;
        }
    }

    /* STP / STNP: a pair. */
    if ((insn & 0x3A000000u) == 0x28000000u) {
        if ((insn >> 22) & 1) return false;                         /* a load */
        unsigned opc = insn >> 30, type = (insn >> 23) & 3;
        unsigned scale = simd ? 2 + opc : (opc == 0 ? 2 : opc == 2 ? 3 : 99);
        if (scale > 4) return false;
        unsigned rt2 = (insn >> 10) & 31, bytes = 1u << scale;
        int64_t off = sext((insn >> 15) & 0x7F, 7) << scale;
        uint64_t base = xreg(ss, rn, true);
        uint64_t a = type == 1 ? base : base + (uint64_t)off;       /* post-index stores at the base */
        reg_bytes(mc, simd, rt, bytes, buf);
        if (!put(a, buf, bytes)) return false;
        reg_bytes(mc, simd, rt2, bytes, buf);
        if (!put(a + bytes, buf, bytes)) return false;
        if (type == 1 || type == 3) set_xreg(ss, rn, base + (uint64_t)off);
        return true;
    }

    /* STR / STRB / STRH and their SIMD forms. */
    unsigned size = insn >> 30, opc = (insn >> 22) & 3;
    bool is_store = opc == 0 || (simd && opc == 2 && size == 0);    /* SIMD opc 2 with size 0 is the 128-bit store */
    unsigned scale = (simd && opc == 2) ? 4 : size;
    unsigned bytes = 1u << scale;

    if ((insn & 0x3B000000u) == 0x39000000u) {                      /* unsigned immediate offset */
        if (!is_store) return false;
        uint64_t a = xreg(ss, rn, true) + ((uint64_t)((insn >> 10) & 0xFFF) << scale);
        reg_bytes(mc, simd, rt, bytes, buf);
        return put(a, buf, bytes);
    }
    if ((insn & 0x3B200000u) == 0x38000000u) {                      /* unscaled / pre-index / post-index / unprivileged */
        if (!is_store) return false;
        unsigned type = (insn >> 10) & 3;
        int64_t off = sext((insn >> 12) & 0x1FF, 9);
        uint64_t base = xreg(ss, rn, true);
        uint64_t a = type == 1 ? base : base + (uint64_t)off;
        reg_bytes(mc, simd, rt, bytes, buf);
        if (!put(a, buf, bytes)) return false;
        if (type == 1 || type == 3) set_xreg(ss, rn, base + (uint64_t)off);
        return true;
    }
    if ((insn & 0x3B200C00u) == 0x38200800u) {                      /* register offset */
        if (!is_store) return false;
        unsigned rm = (insn >> 16) & 31, option = (insn >> 13) & 7, s = (insn >> 12) & 1;
        uint64_t idx = xreg(ss, rm, false);
        if (option == 2) idx = (uint32_t)idx;                       /* UXTW */
        else if (option == 6) idx = (uint64_t)(int64_t)(int32_t)idx;   /* SXTW */
        idx <<= s ? scale : 0;
        uint64_t a = xreg(ss, rn, true) + idx;
        reg_bytes(mc, simd, rt, bytes, buf);
        return put(a, buf, bytes);
    }
    return false;
}

static void chain(struct sigaction *prev, int sig, siginfo_t *info, void *uc)
{
    if ((prev->sa_flags & SA_SIGINFO) && prev->sa_sigaction) { prev->sa_sigaction(sig, info, uc); return; }
    if (prev->sa_handler != SIG_DFL && prev->sa_handler != SIG_IGN && prev->sa_handler) { prev->sa_handler(sig); return; }
    signal(sig, SIG_DFL);                                           /* nothing else wants it: let it fault again and end */
}

bool tl_codewrite_try_handle(int sig, siginfo_t *info, void *uc)
{
    if (!g_on || (sig != SIGBUS && sig != SIGSEGV)) return false;
    ucontext_t *u = uc;
    if (!u || !u->uc_mcontext) return false;
    uint64_t pc = u->uc_mcontext->__ss.__pc;
    /* Relative C++ vtables: `add xN, vtable, slot` with a vtable in the writable copy
     * lands on the copy of .text, which is not mapped executable. Run the same offset
     * in the signed image. Must not decode the instruction at the faulting PC first:
     * that address is often unmapped. */
    void *exec = tl_ld_aot_exec((const void *)(uintptr_t)pc);
    bool done = false;
    if (exec) {
        u->uc_mcontext->__ss.__pc = (uint64_t)(uintptr_t)exec;
        done = true;
    } else if (info && (tl_xmem_is_rx(info->si_addr) || tl_ld_aot_writable(info->si_addr, 1))
               && emulate(u->uc_mcontext)) {
        u->uc_mcontext->__ss.__pc += 4;
        done = true;
    }
    if (!done) return false;
    long n = __atomic_add_fetch(&g_emulated, 1, __ATOMIC_RELAXED);
    if (n <= 4 && tl_log_sink_fd >= 0) {
        /* Proof in the boot log that a store into the read-only original
         * page (Dart's libapp BSS slot) was carried out on the writable
         * copy instead of parking the thread. Synchronous write only. */
        char line[192];
        int w = snprintf(line, sizeof(line),
            "codewrite: emulated sig=%d pc=%#llx fault=%p count=%ld src=0a894934\n",
            sig, (unsigned long long)pc, info ? info->si_addr : NULL, n);
        if (w > 0) { ssize_t ig = write(tl_log_sink_fd, line, (size_t)w); (void)ig; }
    }
    return true;
}

bool tl_codewrite_rechain(const struct sigaction *prev_bus,
                          const struct sigaction *prev_segv)
{
    if (!g_on) return false;
    struct sigaction cur_bus, cur_segv;
    if (sigaction(SIGBUS, NULL, &cur_bus) != 0
        || sigaction(SIGSEGV, NULL, &cur_segv) != 0) return false;
    if ((cur_bus.sa_flags & SA_SIGINFO) == 0
        || cur_bus.sa_sigaction != on_fault
        || (cur_segv.sa_flags & SA_SIGINFO) == 0
        || cur_segv.sa_sigaction != on_fault) return false;
    /* Codewrite stays installed; only its chain target moves past the
     * guard that is being disarmed. */
    if (prev_bus) g_prev_bus = *prev_bus;
    if (prev_segv) g_prev_segv = *prev_segv;
    return true;
}

static void on_fault(int sig, siginfo_t *info, void *uc)
{
    if (tl_codewrite_try_handle(sig, info, uc)) return;
    chain(sig == SIGBUS ? &g_prev_bus : &g_prev_segv, sig, info, uc);
}

void tl_codewrite_enable(void)
{
    if (g_on) return;
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = on_fault;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_NODEFER;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGBUS, &sa, &g_prev_bus);
    sigaction(SIGSEGV, &sa, &g_prev_segv);
    g_on = true;
    tl_log_line("codewrite: stores into code go through the writable view from now on");
}
