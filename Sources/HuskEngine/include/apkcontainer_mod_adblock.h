/* apkcontainer_mod_adblock.h — w71: in-container modifier
 * (memory scan/write/freeze counters, speed clock) and ad
 * blocking (domain rules). Runs only inside the guest
 * template process: the plugin binary links HuskEngine too,
 * but nothing there ever enables these switches, so the
 * host process is never scanned or filtered. */
#ifndef APKCONTAINER_MOD_ADBLOCK_H
#define APKCONTAINER_MOD_ADBLOCK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- ad blocking ---- */
/* Default OFF in C; the template turns it on from the
 * settings switch (default on there). Off = zero counting,
 * zero blocking, normal network untouched. */
void apkcontainer_adblock_set_enabled(bool on);
bool apkcontainer_adblock_enabled(void);
/* Extra rules file: one domain per line, '#' comments,
 * blank lines ignored. Loaded once at guest launch from
 * guest Documents/adblock-rules.txt (editable via adb
 * push/pull). Returns number of extra rules loaded. */
int apkcontainer_adblock_load_rules(const char *path);
/* True (and blocked counter +1, proof line logged) when
 * host matches a built-in or extra rule (exact or parent
 * domain). Safe with NULL/empty: returns false. */
bool apkcontainer_adblock_should_block_host(const char *host);
uint64_t apkcontainer_adblock_blocked_count(void);
uint64_t apkcontainer_adblock_checked_count(void);
int apkcontainer_adblock_rule_count(void);
/* Proof line: adblock: enabled=.. blocked=.. checked=..
 * rules=.. src=0e04bc77 (real counters). */
void apkcontainer_adblock_log_proof(void);

/* ---- modifier: own-process memory ---- */
/* attach = enumerate own writable regions. Returns region
 * count, or -1 on failure. Logs mod: attach=.. . */
int apkcontainer_mod_attach(uint64_t *writable_bytes_out);
/* Scan types. */
enum {
    APK_MOD_DWORD = 0, /* 4-byte int (signed/unsigned bits) */
    APK_MOD_FLOAT = 1,
    APK_MOD_DOUBLE = 2,
    APK_MOD_QWORD = 3  /* 8-byte int */
};
/* Scan modes. EXACT/UNKNOWN start a new scan over writable
 * regions; the rest refine the previous result set by
 * re-reading each address. */
enum {
    APK_MOD_EXACT = 0,
    APK_MOD_UNKNOWN = 1,   /* fuzzy first scan (snapshot) */
    APK_MOD_CHANGED = 2,
    APK_MOD_UNCHANGED = 3,
    APK_MOD_INCREASED = 4,
    APK_MOD_DECREASED = 5,
    APK_MOD_EXACT_AGAIN = 6 /* refine: equals value now */
};
/* Run a scan. Results are kept in C (address + last bits)
 * and copied out through apkcontainer_mod_result_at.
 * Caps: hits and scanned bytes are bounded; truncated_out
 * is set when a cap cut the scan short (never silent).
 * Returns hit count, or -1 on failure (no attach / bad
 * type). Logs mod: scanHits=.. with real counts. */
int apkcontainer_mod_scan(int type, int mode, uint64_t value_bits,
                          int *truncated_out);
int apkcontainer_mod_result_count(void);
/* Copy result i out. Returns false when out of range.
 * current_bits is re-read live (0 when unreadable). */
bool apkcontainer_mod_result_at(int i, uint64_t *addr_out,
                                uint64_t *last_bits_out,
                                uint64_t *current_bits_out);
void apkcontainer_mod_clear_results(void);
/* Read/write own memory at addr (size 4 or 8). Write
 * verifies by reading back; failure (read-only region,
 * bad address) returns false and is counted, never
 * crashes. Logs mod: write=ok/fail .. */
bool apkcontainer_mod_read(uint64_t addr, int size,
                           uint64_t *bits_out);
bool apkcontainer_mod_write(uint64_t addr, int size,
                            uint64_t bits);
/* Freeze tick write: counted, not logged per write. */
bool apkcontainer_mod_write_quiet(uint64_t addr, int size,
                                  uint64_t bits);
/* Freeze bookkeeping: the template timer rewrites frozen
 * entries and reports each tick here for the proof line
 * mod: freeze=.. writes=.. fails=.. */
void apkcontainer_mod_note_freeze(int entries, int writes,
                                  int fails);
uint64_t apkcontainer_mod_write_ok_count(void);
uint64_t apkcontainer_mod_write_fail_count(void);

/* ---- speed ---- */
/* Factor 0.5/1/2/5 (clamped 0.25..8). Scales the guest
 * monotonic clock (nanoTime/uptime/elapsedRealtime and
 * native CLOCK_MONOTONIC) with a continuous anchor, so
 * changing speed never jumps the clock. Wall clock
 * (currentTimeMillis/gettimeofday) is NOT scaled.
 * Logs mod: speed=.. */
void apkcontainer_mod_set_speed(double factor);
double apkcontainer_mod_speed(void);
/* Scaled monotonic nanoseconds for guest clock natives.
 * At speed 1 this is plain CLOCK_MONOTONIC. */
int64_t apkcontainer_mod_monotonic_ns(void);
/* Frame interval divisor for Choreographer pacing. */
double apkcontainer_mod_speed_factor(void);

#ifdef __cplusplus
}
#endif
#endif

/* Custom local IP (geek; clean = real IP). Only the
 * address guest code reads back (getifaddrs/ioctl);
 * egress IP seen by servers is unchanged. */
void apkcontainer_ip_set(bool enabled, const char *ipv4);
bool apkcontainer_ip_override(uint32_t *addr_be_out);

/* Custom wall-clock time (geek; clean = real time). */
void apkcontainer_time_set(int mode, int64_t fixed_ms,
                           double speed);
int64_t apkcontainer_time_now_ms(void);
