/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Stores into code, done through the JIT region's writable view (husk-tl-codewrite.c). */
#ifndef HUSK_TL_CODEWRITE_H
#define HUSK_TL_CODEWRITE_H

#include <signal.h>
#include <stdbool.h>

/* From now on, stores into the executable view are carried out through the writable one, and the guest may map executable
 * memory of its own (it gets a piece of the JIT region). For mod loaders that hook the game (Geode). */
void tl_codewrite_enable(void);
bool tl_codewrite_enabled(void);
/* Stores carried out so far, for the log. */
long tl_codewrite_count(void);
/* Try to answer a SIGBUS/SIGSEGV as a store into the executable view (or a
 * relative-vtable fetch from a writable copy). True when the fault was
 * emulated and the thread may resume; false when it is a real crash.
 * Every other fault handler in the loader (load/init guard, crash guard)
 * must offer the fault here first: Dart's BSS set-up CAS-writes a slot in
 * libapp.so computed from the snapshot text pointer, which lands on the
 * read-only original page, and parking that thread is a black screen. */
bool tl_codewrite_try_handle(int sig, siginfo_t *info, void *uc);
/* The load/init guard installs its handler over this one and restores the
 * handler it saved on the way out. When codewrite was first enabled inside
 * that window, the saved handler predates it and restoring it would
 * silently uninstall codewrite for the rest of the process (Kazumi
 * 2026-12-22: g_on stayed true, the handler was gone, Dart's BSS store
 * reached the crash guard and the main thread parked). The guard calls
 * this on disarm: when codewrite is the installed handler, its chain
 * target is updated to the guard's saved handlers and true is returned
 * (do not restore); otherwise false (restore as usual). */
bool tl_codewrite_rechain(const struct sigaction *prev_bus,
                          const struct sigaction *prev_segv);

#endif
