/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Android libraries as Mach-O dylibs, made ahead of time. See husk-tl-aot.h. */
#include "husk-tl-aot.h"
#include "husk-tl-codesign.h"
#include "husk-tl-internal.h"

#include <errno.h>
#include <mach-o/fixup-chains.h>
#include <mach-o/loader.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <TargetConditionals.h>
#include <unistd.h>
#include <zlib.h>
#include <pthread.h>
#include <time.h>
#include <CommonCrypto/CommonDigest.h>

#define PAGE ((uint64_t)16384)
#define ROUND_UP(x) (((x) + PAGE - 1) & ~(PAGE - 1))
#define MANIFEST_AT (PAGE - 256)          /* the manifest's offset in the header page */

typedef struct { uint8_t *b; size_t n, cap; } buf;
static bool put(buf *B, const void *p, size_t n)
{
    if (B->n + n > B->cap) {
        size_t cap = (B->n + n) * 2 + 4096;
        uint8_t *nb = realloc(B->b, cap);
        if (!nb) return false;
        B->b = nb; B->cap = cap;
    }
    memcpy(B->b + B->n, p, n); B->n += n;
    return true;
}
static void pad(buf *B, size_t to) { static const uint8_t z[64]; while (B->n < to) put(B, z, to - B->n < 64 ? to - B->n : 64); }
static bool any_bytes(const uint8_t *p, size_t n) { for (size_t i = 0; i < n; i++) if (p[i]) return true; return false; }

bool tl_aot_make_dylib(const char *name, const uint8_t *file, size_t flen, const char *out_path, bool ios, tl_ld_aot_image *info,
                       char *err, size_t errlen)
{
    tl_ld_aot_image A;
    if (!tl_ld_aot_build(name, file, flen, &A)) { snprintf(err, errlen, "%s", A.err); return false; }
    const uint64_t S = A.size;               /* the image, the stub pages, the slot page and the thread block */
    const uint64_t HDR = PAGE;               /* the header page; the image's pages follow at their own vaddrs */
    const size_t NP = A.page_count;
    bool ok = false;
    buf L = {0}, C = {0};
    uint32_t *starts = NULL;
    FILE *f = NULL;
    char tmp[1100]; snprintf(tmp, sizeof(tmp), "%s.part", out_path);

    /* LiveContainer/ZSign sign ld-style Mach-Os: one r-x __TEXT, then rw- __DATA, then __LINKEDIT. AMFI's execSeg is that __TEXT
     * range; a hole of non-executable pages in it is `code signature invalid` on iOS 27, and a segment named __DATA that is not
     * writable is rejected by dyld. The image keeps its vaddrs (file offset = vaddr) so the loader can still use one pointer.
     * Data pages in the image are r-x like const data in __TEXT; their writable copies (page_class bit 2) live after it. The slot
     * and thread-block pages at the end of the image stay rw- __DATA, past execSeg. */
    const uint64_t text_file = HDR + (uint64_t)(A.npages + A.nstub) * PAGE; /* header + image + stubs; slots follow */
    if (text_file < HDR + PAGE || text_file + 2 * PAGE != HDR + S) {
        snprintf(err, errlen, "the image layout does not split into __TEXT then __DATA"); goto out;
    }
    /* A library built for 4 KiB pages has pages that hold code and writable data both: the writable copies of its data pages follow
     * the image, at the image's size plus the page's index, which is where the rewritten data accesses name them (mixed_page in
     * husk-tl-ld.c). Consecutive copies form one segment, and the copies at the end of a run that are all zeros (.bss) are left out
     * of the file: the kernel zero-fills them. The gaps between the copies are address space only, which is what keeps an address
     * into a copied page plus an offset -- a vtable header plus 0x10 -- on the right copied page. */
    struct { size_t first, last; uint64_t file, bytes; } copy[128]; int ncopy = 0;
    uint64_t copy_file = 0;
    for (size_t p = 0; p < NP && A.page_class && A.text; ) {
        if (!(A.page_class[p] & 2)) { p++; continue; }
        size_t q = p; while (q + 1 < NP && (A.page_class[q + 1] & 2)) q++;
        size_t end = q + 1;
        while (end > p && !any_bytes(A.text + (end - 1) * PAGE, PAGE)) end--;
        if (ncopy == 128) { snprintf(err, errlen, "the library's data pages alternate too often to lay them out"); goto out; }
        copy[ncopy].first = p; copy[ncopy].last = q; copy[ncopy].file = copy_file; copy[ncopy].bytes = (uint64_t)(end - p) * PAGE;
        copy_file += copy[ncopy].bytes; ncopy++;
        p = q + 1;
    }
    const uint64_t dup_vm = HDR + S;                        /* page p's copy: dup_vm + p * PAGE */
    const uint64_t link_vm = ncopy ? dup_vm + (uint64_t)(copy[ncopy - 1].last + 1) * PAGE : dup_vm;
    const uint64_t link_file = HDR + S + copy_file;
    const uint32_t nseg = 3 + (uint32_t)ncopy;     /* __TEXT, __DATA (slots), the copies, __LINKEDIT */
    if (ncopy + 3 > 200) { snprintf(err, errlen, "the library needs too many segments to lay out"); goto out; }

    /* __LINKEDIT: chained-fixups header with no fixups, an empty export trie, an empty string table */
    struct dyld_chained_fixups_header fh = {0};
    fh.starts_offset = sizeof(fh);
    starts = calloc(1u + nseg, sizeof(uint32_t));
    if (!starts) { snprintf(err, errlen, "out of memory"); goto out; }
    starts[0] = nseg;                                /* one entry per segment, all zero: no fixups anywhere */
    fh.imports_offset = fh.starts_offset + (uint32_t)(1 + nseg) * 4;
    const uint32_t imports_off = fh.imports_offset;
    fh.symbols_offset = fh.imports_offset;
    fh.imports_format = DYLD_CHAINED_IMPORT;
    put(&L, &fh, sizeof(fh)); put(&L, starts, (size_t)(1 + nseg) * 4); pad(&L, (L.n + 7) & ~7ul);
    const uint32_t fix_size = (uint32_t)L.n;
    const uint32_t trie_off = (uint32_t)L.n; const uint8_t trie[8] = { 0, 0 }; put(&L, trie, 8);
    const uint32_t str_off = (uint32_t)L.n; const uint8_t strs[8] = { ' ', 0 }; put(&L, strs, 8);
    (void)imports_off;

    /* load commands: one __TEXT covering the header, the image and the stubs (ld-style), then rw- __DATA */
    struct segment_command_64 text = { LC_SEGMENT_64, sizeof(struct segment_command_64) + sizeof(struct section_64), "__TEXT",
        0, text_file, 0, text_file, VM_PROT_READ | VM_PROT_EXECUTE, VM_PROT_READ | VM_PROT_EXECUTE, 1, 0 };
    struct section_64 man = { "__husk_manifest", "__TEXT", MANIFEST_AT, sizeof(tl_aot_manifest), (uint32_t)MANIFEST_AT, 3, 0, 0,
        S_REGULAR, 0, 0, 0 };
    put(&C, &text, sizeof(text)); put(&C, &man, sizeof(man));
    int ndata = 0;
    struct segment_command_64 slots = { LC_SEGMENT_64, sizeof(struct segment_command_64), "__DATA",
        text_file, 2 * PAGE, text_file, 2 * PAGE, VM_PROT_READ | VM_PROT_WRITE, VM_PROT_READ | VM_PROT_WRITE, 0, 0 };
    put(&C, &slots, sizeof(slots));
    ndata = 1;
    for (int c = 0; c < ncopy; c++) {
        struct segment_command_64 sg = { LC_SEGMENT_64, sizeof(struct segment_command_64), "",
            dup_vm + (uint64_t)copy[c].first * PAGE, (uint64_t)(copy[c].last - copy[c].first + 1) * PAGE,
            HDR + S + copy[c].file, copy[c].bytes, 0, 0, 0, 0 };
        sg.maxprot = sg.initprot = VM_PROT_READ | VM_PROT_WRITE;
        snprintf(sg.segname, sizeof(sg.segname), "__DATA_%d", ndata);
        ndata++;
        put(&C, &sg, sizeof(sg));
    }
    struct segment_command_64 link = { LC_SEGMENT_64, sizeof(struct segment_command_64), "__LINKEDIT",
        link_vm, ROUND_UP(L.n), link_file, L.n, VM_PROT_READ, VM_PROT_READ, 0, 0 };
    put(&C, &link, sizeof(link));

    const char *slash = strrchr(out_path, '/');
    char install[300]; snprintf(install, sizeof(install), "@rpath/%s", slash ? slash + 1 : out_path);
    size_t nl = strlen(install) + 1, idsize = (sizeof(struct dylib_command) + nl + 7) & ~7ul;
    struct dylib_command id = { LC_ID_DYLIB, (uint32_t)idsize, { { sizeof(struct dylib_command) }, 2, 0x10000, 0x10000 } };
    size_t at = C.n; put(&C, &id, sizeof(id)); put(&C, install, nl); pad(&C, at + idsize);

    /* dyld refuses a dylib that links nothing: libSystem, as every dylib has */
    static const char libsystem[] = "/usr/lib/libSystem.B.dylib";
    size_t lssize = (sizeof(struct dylib_command) + sizeof(libsystem) + 7) & ~7ul;
    struct dylib_command ls = { LC_LOAD_DYLIB, (uint32_t)lssize, { { sizeof(struct dylib_command) }, 2, 0x05470000, 0x00010000 } };
    at = C.n; put(&C, &ls, sizeof(ls)); put(&C, libsystem, sizeof(libsystem)); pad(&C, at + lssize);

    struct linkedit_data_command fix = { LC_DYLD_CHAINED_FIXUPS, sizeof(struct linkedit_data_command), (uint32_t)link_file, fix_size };
    put(&C, &fix, sizeof(fix));
    struct linkedit_data_command exp = { LC_DYLD_EXPORTS_TRIE, sizeof(struct linkedit_data_command), (uint32_t)link_file + trie_off, 8 };
    put(&C, &exp, sizeof(exp));
    struct symtab_command st = { LC_SYMTAB, sizeof(struct symtab_command), 0, 0, (uint32_t)link_file + str_off, 8 };
    put(&C, &st, sizeof(st));
    struct dysymtab_command dst = { LC_DYSYMTAB, sizeof(struct dysymtab_command) };
    put(&C, &dst, sizeof(dst));
    struct build_version_command bv = { LC_BUILD_VERSION, sizeof(struct build_version_command),
        ios ? PLATFORM_IOS : PLATFORM_MACOS, ios ? 0x000F0000u : 0x000B0000u, 0x001A0000u, (uint32_t)0 };
    put(&C, &bv, sizeof(bv));
    tl_aot_manifest M = { "", TL_AOT_VERSION, (uint32_t)PAGE, tl_aot_hash(file, flen), flen, A.base_vaddr, A.npages, A.nstub, A.size, A.n_mixed };
    memcpy(M.magic, TL_AOT_MAGIC, 8);
    struct uuid_command uu = { LC_UUID, sizeof(struct uuid_command) };
    uint64_t h = M.so_hash ^ ((uint64_t)TL_AOT_VERSION << 56);   /* the same library and loader always give the same UUID */
    memcpy(uu.uuid, &h, 8); h = h * 6364136223846793005ull + S; memcpy(uu.uuid + 8, &h, 8);
    put(&C, &uu, sizeof(uu));

    struct mach_header_64 mh = { MH_MAGIC_64, CPU_TYPE_ARM64, CPU_SUBTYPE_ARM64_ALL, MH_DYLIB, nseg + 8, (uint32_t)C.n,
        MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL | MH_NO_REEXPORTED_DYLIBS, 0 };
    if (!C.b || !L.b || sizeof(mh) + C.n > MANIFEST_AT) { snprintf(err, errlen, "the load commands do not fit"); goto out; }

    /* the file, streamed: header page (with the manifest), then every page of the image as it was built (patched code, the .so's
     * data, zeros for the slot and thread-block pages), then the mixed pages' copies, then linkedit */
    buf H = {0};
    put(&H, &mh, sizeof(mh)); put(&H, C.b, C.n); pad(&H, MANIFEST_AT); put(&H, &M, sizeof(M)); pad(&H, HDR);
    if (!H.b || H.n != HDR || !A.text) { free(H.b); snprintf(err, errlen, "out of memory"); goto out; }
    if (!(f = fopen(tmp, "wb"))) { free(H.b); snprintf(err, errlen, "%s: %s", tmp, strerror(errno)); goto out; }
    bool w = fwrite(H.b, 1, H.n, f) == H.n
          && fwrite(A.text, 1, (size_t)S, f) == S;
    for (int c = 0; w && c < ncopy; c++)
        if (copy[c].bytes) w = fwrite(A.text + copy[c].first * PAGE, 1, (size_t)copy[c].bytes, f) == copy[c].bytes;
    w = w && fwrite(L.b, 1, L.n, f) == L.n;
    free(H.b);
    if (fclose(f) != 0) w = false;
    f = NULL;
    if (!w) { snprintf(err, errlen, "%s: writing failed (%s)", tmp, strerror(errno)); unlink(tmp); goto out; }
    if (rename(tmp, out_path) != 0) { snprintf(err, errlen, "%s: %s", out_path, strerror(errno)); unlink(tmp); goto out; }
    ok = true;
out:
    if (info) { *info = A; info->text = NULL; info->region = NULL; info->page_class = NULL; }
    tl_ld_aot_free(&A);
    free(starts); free(L.b); free(C.b);
    return ok;
}

/* ------------------------------------------------------------- preparing an app */

void tl_log_line(const char *fmt, ...);

static bool read_text(const char *path, char *buf, size_t n)
{
    FILE *f = fopen(path, "r"); if (!f) return false;
    size_t k = fread(buf, 1, n - 1, f); fclose(f); buf[k] = 0;
    return true;
}
static bool write_text(const char *path, const char *text)
{
    FILE *f = fopen(path, "w"); if (!f) return false;
    bool ok = fputs(text, f) >= 0; return fclose(f) == 0 && ok;
}

/* Some APKs ship a library as gzip data and unpack it at run time (pysolfc's libpybundle.so); convert what the game will load,
 * so the hash in the dylib's name is the hash of the file the game writes out. */
static uint8_t *gunzip(const uint8_t *src, size_t n, size_t *out_len)
{
    z_stream z = {0};
    if (inflateInit2(&z, 15 + 32) != Z_OK) return NULL;      /* gzip or zlib header */
    size_t cap = n * 3 + 65536, have = 0;
    uint8_t *b = malloc(cap);
    z.next_in = (Bytef *)src; z.avail_in = (uInt)n;
    while (b) {
        if (have == cap) {
            size_t nc = cap + cap / 2 + 65536;
            uint8_t *nb = realloc(b, nc);
            if (!nb) { free(b); b = NULL; break; }
            b = nb; cap = nc;
        }
        size_t room = cap - have; if (room > 0x40000000u) room = 0x40000000u;
        z.next_out = b + have; z.avail_out = (uInt)room;
        int r = inflate(&z, Z_NO_FLUSH);
        have += room - z.avail_out;
        if (r == Z_STREAM_END) break;
        if (r != Z_OK) { free(b); b = NULL; break; }
    }
    inflateEnd(&z);
    if (b) *out_len = have;
    return b;
}

static bool is_arm64_elf(const uint8_t *p, size_t n)
{
    return n >= 20 && p[0] == 0x7f && p[1] == 'E' && p[2] == 'L' && p[3] == 'F'
        && p[4] == 2 && p[5] == 1 && p[18] == 0xb7 && p[19] == 0x00;   /* 64-bit, little-endian, EM_AARCH64 */
}

/* AOT install proof + shared cache + parallel prepare.
 * Per-library lines (first 16, largest first) plus a summary are
 * written to <cache_dir>/aot-proof.txt for the template to echo
 * into the guest container_boot.log at launch, and logged here.
 * Conversion itself is NOT capped at 16 and a library over
 * 96 MiB is still converted (capping either would break apps
 * that install today); oversize is named in its line instead.
 *
 * Cache: the dylib file name already carries the AOT version
 * and the .so content hash. A cached entry (container-local or
 * the shared cross-app cache) is reused only when its signer
 * tag matches the current certificate tag, its embedded
 * manifest matches this exact .so, and (shared cache) the
 * stored sha256 of the dylib still verifies; anything else is
 * reconverted and re-signed. cert_tag must name the
 * certificate, never the template/build version, or every
 * template update would reconvert every library.
 *
 * Parallel: workers convert+sign largest-first. The loader
 * build inside tl_aot_make_dylib serializes on its own mutex
 * (global build state), so the overlap won here is signing,
 * file writing and cache copying running beside the next
 * library's build. In-flight input bytes are budgeted so a
 * few huge libraries cannot exhaust memory together. Results
 * land in per-library slots and proof lines are emitted in
 * sorted order after the join: output is deterministic
 * regardless of completion order, and one library failing
 * degrades alone without stopping the rest. */
static char *g_proof;
static size_t g_proof_len, g_proof_cap;
static void proof_reset(void)
{
    free(g_proof); g_proof = NULL; g_proof_len = g_proof_cap = 0;
}
static void proof_line(const char *fmt, ...)
{
    char line[512];
    va_list ap; va_start(ap, fmt);
    vsnprintf(line, sizeof(line), fmt, ap);
    va_end(ap);
    tl_log_line("%s", line);
    size_t n = strlen(line);
    if (g_proof_len + n + 2 > g_proof_cap) {
        size_t cap = (g_proof_len + n + 2) * 2 + 1024;
        char *nb = realloc(g_proof, cap);
        if (!nb) return;
        g_proof = nb; g_proof_cap = cap;
    }
    memcpy(g_proof + g_proof_len, line, n);
    g_proof_len += n;
    g_proof[g_proof_len++] = '\n';
    g_proof[g_proof_len] = 0;
}

static long long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static bool file_sha256_hex(const char *path, char out[65])
{
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0)
        CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
    bool ok = ferror(f) == 0;
    fclose(f);
    if (!ok) return false;
    uint8_t digest[32];
    CC_SHA256_Final(digest, &ctx);
    for (int i = 0; i < 32; i++) snprintf(out + i * 2, 3, "%02x", digest[i]);
    out[64] = 0;
    return true;
}

/* A cached dylib is reusable only for this exact .so, made by
 * this loader version, signed with the current certificate. */
static bool cache_entry_valid(const char *path, const char *signer_path,
                              const char *cert_tag, uint64_t so_hash,
                              size_t so_len, bool check_sha)
{
    char tag[256] = "";
    if (!cert_tag || !read_text(signer_path, tag, sizeof(tag))
        || strcmp(tag, cert_tag))
        return false;
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    tl_aot_manifest m;
    bool ok = fseek(f, (long)MANIFEST_AT, SEEK_SET) == 0
        && fread(&m, 1, sizeof(m), f) == sizeof(m);
    fclose(f);
    if (!ok || memcmp(m.magic, TL_AOT_MAGIC, 8)
        || m.version != TL_AOT_VERSION
        || m.so_hash != so_hash || m.so_size != so_len)
        return false;
    if (check_sha) {
        char sha_path[1240], stored[80] = "", actual[65];
        snprintf(sha_path, sizeof(sha_path), "%s.sha", path);
        if (!read_text(sha_path, stored, sizeof(stored)))
            return false;
        stored[strcspn(stored, " \t\r\n")] = 0;
        if (!file_sha256_hex(path, actual) || strcmp(stored, actual))
            return false;
    }
    return true;
}

static bool copy_file(const char *src, const char *dst)
{
    if (link(src, dst) == 0) return true;   /* same volume: instant */
    FILE *in = fopen(src, "rb");
    if (!in) return false;
    char tmp[1240];
    snprintf(tmp, sizeof(tmp), "%s.part-%d-%p", dst, (int)getpid(), (void *)pthread_self());
    FILE *out = fopen(tmp, "wb");
    if (!out) { fclose(in); return false; }
    uint8_t buf[262144];
    size_t n;
    bool ok = true;
    while ((n = fread(buf, 1, sizeof(buf), in)) > 0)
        if (fwrite(buf, 1, n, out) != n) { ok = false; break; }
    if (ferror(in)) ok = false;
    fclose(in);
    if (fclose(out) != 0) ok = false;
    if (!ok || rename(tmp, dst) != 0) { unlink(tmp); return false; }
    return true;
}

typedef struct {
    const char *cache_dir, *shared_dir, *password, *cert_tag, *sign_ident;
    const uint8_t *p12;
    size_t p12_len;
} prepare_ctx;

/* Converts one library into the cache, or leaves a non-library
 * alone. 1 = ready, 0 = not a library, -1 = failed.
 * *cache: 1 = reused, 2 = converted (miss), 0 = neither. */
static int prepare_one(const prepare_ctx *ctx, const char *name,
                       const uint8_t *data, size_t len,
                       int *cache, long long *convert_ms,
                       long long *sign_ms, char *err, size_t errlen)
{
    *cache = 0;
    if (!is_arm64_elf(data, len)) {
        tl_log_line("aot: %s is not an arm64 ELF library, left alone", name);
        return 0;
    }
    char dylib[160];
    uint64_t hash = tl_aot_hash(data, len);
    tl_aot_file_name(dylib, sizeof(dylib), hash, name);
    char path[1200], signer[1220];
    snprintf(path, sizeof(path), "%s/%s", ctx->cache_dir, dylib);
    snprintf(signer, sizeof(signer), "%s.signer", path);
    /* Container-local hit (template update staging keeps the
     * old Frameworks): no copy at all. */
    if (cache_entry_valid(path, signer, ctx->cert_tag, hash, len, false)) {
        *cache = 1;
        return 1;
    }
    /* Shared cross-app hit: link/copy the signed dylib in. */
    if (ctx->shared_dir && ctx->shared_dir[0]) {
        char spath[1200], ssigner[1220];
        snprintf(spath, sizeof(spath), "%s/%s", ctx->shared_dir, dylib);
        snprintf(ssigner, sizeof(ssigner), "%s.signer", spath);
        if (cache_entry_valid(spath, ssigner, ctx->cert_tag, hash, len, true)) {
            unlink(path);
            if (copy_file(spath, path)
                && write_text(signer, ctx->cert_tag)
                && cache_entry_valid(path, signer, ctx->cert_tag, hash, len, false)) {
                *cache = 1;
                return 1;
            }
            unlink(path);
            unlink(signer);
        }
    }
    *cache = 2;
    /* Convert+sign into the shared cache when available (so the
     * next app/reinstall reuses it), else straight into the
     * container. Temp name is per-thread; rename publishes. */
    char target[1200], tsigner[1220];
    bool to_shared = ctx->shared_dir && ctx->shared_dir[0];
    snprintf(target, sizeof(target), "%s/%s",
             to_shared ? ctx->shared_dir : ctx->cache_dir, dylib);
    snprintf(tsigner, sizeof(tsigner), "%s.signer", target);
    char tmp[1240];
    snprintf(tmp, sizeof(tmp), "%s.tmp-%d-%p", target,
             (int)getpid(), (void *)pthread_self());
    char e2[200] = "";
    tl_log_line("aot: converting %s (%zu KiB)", name, len >> 10);
    long long t0 = now_ms();
    bool ok = tl_aot_make_dylib(name, data, len, tmp, TARGET_OS_IPHONE,
                                NULL, e2, sizeof(e2));
    *convert_ms += now_ms() - t0;
    if (ok) {
        t0 = now_ms();
        ok = husk_codesign_dylib(tmp, ctx->p12, ctx->p12_len,
                                 ctx->password, ctx->sign_ident,
                                 e2, sizeof(e2));
        *sign_ms += now_ms() - t0;
    }
    if (!ok) {
        snprintf(err, errlen, "%s: %s", name, e2);
        unlink(tmp);
        return -1;
    }
    if (rename(tmp, target) != 0) {
        /* Another install published first: reuse theirs if it
         * verifies, else fall back to our temp as the copy. */
        if (cache_entry_valid(target, tsigner, ctx->cert_tag, hash, len, to_shared)) {
            unlink(tmp);
        } else if (!copy_file(tmp, target)) {
            snprintf(err, errlen, "%s: %s", name, strerror(errno));
            unlink(tmp);
            return -1;
        } else {
            unlink(tmp);
        }
    }
    if (ctx->cert_tag) write_text(tsigner, ctx->cert_tag);
    if (to_shared) {
        char sha[65], sha_path[1240];
        if (file_sha256_hex(target, sha)) {
            snprintf(sha_path, sizeof(sha_path), "%s.sha", target);
            write_text(sha_path, sha);
        }
        unlink(path);
        if (!copy_file(target, path)) {
            snprintf(err, errlen, "%s: %s", name, strerror(errno));
            return -1;
        }
        if (ctx->cert_tag) write_text(signer, ctx->cert_tag);
    }
    tl_log_line("aot: %s signed", name);
    return 1;
}

/* Python-for-android games ship their extension modules in a gzip'd tar that is named like a library (pysolfc's
 * libpybundle.so); the game writes the tar out and loads the modules, so convert the libraries inside it too. The dylib's name
 * only uses the file name, which is the same at run time. */
static size_t tar_octal(const uint8_t *p, size_t n)
{
    size_t v = 0, i = 0;
    while (i < n && (p[i] == ' ' || p[i] == 0)) i++;
    for (; i < n && p[i] >= '0' && p[i] <= '7'; i++) v = v * 8 + (size_t)(p[i] - '0');
    return v;
}
typedef struct {
    int tried, ready, skipped, oversize, cache_hit, cache_miss;
    long long convert_ms, sign_ms;
} sub_stats;
static int prepare_tar(const prepare_ctx *ctx, const uint8_t *t, size_t n,
                       const char *what, sub_stats *st,
                       char *err, size_t errlen)
{
    int done = 0; size_t off = 0; char longname[256] = "";
    while (off + 512 <= n) {
        const uint8_t *h = t + off;
        if (!h[0]) break;                                     /* the zero blocks that end the archive */
        char name[512] = "";
        if (longname[0]) { snprintf(name, sizeof(name), "%s", longname); longname[0] = 0; }
        else {
            size_t pfx = 0; while (pfx < 155 && h[345 + pfx]) pfx++;
            if (pfx) snprintf(name, sizeof(name), "%.*s/%.100s", (int)pfx, (const char *)h + 345, (const char *)h);
            else snprintf(name, sizeof(name), "%.100s", (const char *)h);
        }
        size_t size = tar_octal(h + 124, 12);
        char type = h[156] ? (char)h[156] : '0';
        off += 512;
        if (size > n - off) break;
        if (type == 'L') {                                    /* GNU long name, the next header's */
            snprintf(longname, sizeof(longname), "%.*s", (int)(size < sizeof(longname) - 1 ? size : sizeof(longname) - 1), t + off);
        } else if (type == '0' || type == '7') {
            const char *base = strrchr(name, '/'); base = base ? base + 1 : name;
            size_t bl = strlen(base);
            if (bl > 3 && !strcmp(base + bl - 3, ".so") && is_arm64_elf(t + off, size)) {
                int cache = 0;
                long long cms = 0, sms = 0;
                int r = prepare_one(ctx, base, t + off, size, &cache,
                                    &cms, &sms, err, errlen);
                st->tried++;
                st->convert_ms += cms;
                st->sign_ms += sms;
                if (size > (size_t)96 * 1024 * 1024) st->oversize++;
                if (cache == 1) st->cache_hit++;
                if (cache == 2) st->cache_miss++;
                if (r < 0) {
                    tl_log_line("aot: %s skipped: %s", base, err);
                    if (errlen) err[0] = 0;
                    st->skipped++;
                } else if (r == 0) {
                    st->skipped++;
                } else {
                    st->ready++;
                    done += r;
                }
            }
        }
        off += (size + 511) & ~(size_t)511;
    }
    tl_log_line("aot: %s is a tar of Android libraries; %d converted from it", what, done);
    return done;
}

typedef struct {
    int apk;
    const tl_zip_entry *e;      /* NULL: apks[apk] is the library file itself */
    const char *name;
    uint64_t hint;              /* uncompressed size, for largest-first */
    int result;                 /* 1 ready, 0 skipped, -1 failed */
    int cache;                  /* 1 hit, 2 miss, 0 neither */
    size_t len;
    sub_stats sub;              /* tar contents, when the entry is a tar */
    bool is_tar;
    char err[256];
} aot_job;

typedef struct {
    const char *const *apks;
    tl_zip *z;
    aot_job *jobs;
    int njobs;
    prepare_ctx ctx;
    tl_aot_progress_fn progress;
    void *user;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    int next;                   /* next job to hand out */
    int done;                   /* jobs finished (progress) */
    uint64_t inflight;          /* input bytes being processed */
} prepare_pool;

/* In-flight input budget: a few huge libraries converting at
 * once must not exhaust memory (each also holds its built
 * image). A single library larger than the budget still runs,
 * alone. */
#define AOT_INFLIGHT_BUDGET ((uint64_t)96 * 1024 * 1024)

static void *prepare_worker(void *arg)
{
    prepare_pool *pool = arg;
    for (;;) {
        pthread_mutex_lock(&pool->lock);
        aot_job *job = NULL;
        while (pool->next < pool->njobs) {
            aot_job *cand = &pool->jobs[pool->next];
            if (pool->inflight > 0
                && pool->inflight + cand->hint > AOT_INFLIGHT_BUDGET) {
                pthread_cond_wait(&pool->cond, &pool->lock);
                continue;
            }
            job = cand;
            pool->next++;
            pool->inflight += job->hint;
            break;
        }
        pthread_mutex_unlock(&pool->lock);
        if (!job) return NULL;

        const uint8_t *data = NULL;
        size_t len = 0;
        bool owned = false;
        char zerr[160] = "";
        bool loaded = false;
        if (!job->e) {
            FILE *f = fopen(pool->apks[job->apk], "rb");
            uint8_t *b = NULL; long n = -1;
            if (f && fseek(f, 0, SEEK_END) == 0 && (n = ftell(f)) > 0
                && fseek(f, 0, SEEK_SET) == 0 && (b = malloc((size_t)n))
                && fread(b, 1, (size_t)n, f) == (size_t)n) {
                data = b; len = (size_t)n; owned = true; loaded = true;
            } else {
                free(b);
                snprintf(job->err, sizeof(job->err), "%s: %s",
                         job->name, strerror(errno));
            }
            if (f) fclose(f);
        } else if (tl_zip_data(&pool->z[job->apk], job->e,
                               (size_t)1 << 31, &data, &len, &owned,
                               zerr, sizeof(zerr))) {
            loaded = true;
        } else {
            snprintf(job->err, sizeof(job->err), "%s: %s", job->name, zerr);
        }
        if (loaded && len > 2 && data[0] == 0x1f && data[1] == 0x8b) {
            size_t ulen = 0;
            uint8_t *u = gunzip(data, len, &ulen);
            if (!u) {
                snprintf(job->err, sizeof(job->err),
                         "%s: gzip data could not be unpacked", job->name);
                loaded = false;
            } else {
                tl_log_line("aot: %s is gzip data (%zu KiB), %zu KiB unpacked",
                            job->name, len >> 10, ulen >> 10);
                if (owned) free((void *)data);
                data = u; len = ulen; owned = true;
            }
        }
        if (!loaded) {
            job->result = -1;
        } else {
            job->len = len;
            if (is_arm64_elf(data, len)) {
                long long cms = 0, sms = 0;
                job->result = prepare_one(&pool->ctx, job->name, data, len,
                                          &job->cache, &cms, &sms,
                                          job->err, sizeof(job->err));
                job->sub.tried = 1;
                job->sub.convert_ms = cms;
                job->sub.sign_ms = sms;
                if (job->result > 0) job->sub.ready = 1;
                else job->sub.skipped = 1;
                if (len > (size_t)96 * 1024 * 1024) job->sub.oversize = 1;
                if (job->cache == 1) job->sub.cache_hit = 1;
                if (job->cache == 2) job->sub.cache_miss = 1;
            } else if (len > 512 && !memcmp(data + 257, "ustar", 5)) {
                job->is_tar = true;
                int r = prepare_tar(&pool->ctx, data, len, job->name,
                                    &job->sub, job->err, sizeof(job->err));
                job->result = r > 0 ? 1 : 0;
            } else {
                tl_log_line("aot: %s is not an arm64 ELF library, left alone",
                            job->name);
                job->result = 0;
                job->sub.tried = 1;
                job->sub.skipped = 1;
                if (len > (size_t)96 * 1024 * 1024) job->sub.oversize = 1;
            }
        }
        if (owned) free((void *)data);
        if (job->result < 0)
            tl_log_line("aot: %s skipped: %s", job->name, job->err);

        pthread_mutex_lock(&pool->lock);
        pool->inflight -= job->hint;
        pool->done++;
        int done = pool->done;
        pthread_cond_broadcast(&pool->cond);
        pthread_mutex_unlock(&pool->lock);
        if (pool->progress)
            pool->progress(pool->user, done, pool->njobs, job->name);
    }
}

static int job_order(const void *a, const void *b)
{
    const aot_job *ja = a, *jb = b;
    if (ja->hint != jb->hint) return ja->hint > jb->hint ? -1 : 1;
    return strcmp(ja->name, jb->name);
}

int husk_aot_prepare2(const char *const *apks, int napks, const char *cache_dir,
                      const char *shared_cache_dir,
                      const uint8_t *p12, size_t p12_len,
                      const char *password, const char *cert_tag,
                      const char *sign_ident,
                      tl_aot_progress_fn progress, void *user,
                      tl_aot_stats *stats, char *err, size_t errlen)
{
    long long wall0 = now_ms();
    proof_reset();
    mkdir(cache_dir, 0755);
    if (shared_cache_dir && shared_cache_dir[0])
        mkdir(shared_cache_dir, 0755);
    tl_zip *z = calloc((size_t)(napks > 0 ? napks : 1), sizeof(tl_zip));
    if (!z) { snprintf(err, errlen, "out of memory"); return -1; }
    aot_job *jobs = NULL;
    int njobs = 0, cap = 0, ready = -1;
    for (int a = 0; a < napks; a++) {
        size_t al = strlen(apks[a]);
        if (al > 3 && !strcmp(apks[a] + al - 3, ".so")) {   /* a library file (the Java runtime's, from the app) */
            const char *slash = strrchr(apks[a], '/'), *base = slash ? slash + 1 : apks[a];
            bool seen = false;
            for (int k = 0; k < njobs && !seen; k++) seen = !strcmp(jobs[k].name, base);
            if (seen) continue;
            if (njobs == cap) { cap = cap ? cap * 2 : 16; aot_job *nl = realloc(jobs, (size_t)cap * sizeof(aot_job)); if (!nl) { snprintf(err, errlen, "out of memory"); goto out; } jobs = nl; }
            struct stat st;
            uint64_t hint = stat(apks[a], &st) == 0 ? (uint64_t)st.st_size : 0;
            memset(&jobs[njobs], 0, sizeof(aot_job));
            jobs[njobs].apk = a;
            jobs[njobs].name = base;
            jobs[njobs].hint = hint;
            njobs++;
            continue;
        }
        char zerr[160] = "";
        if (!tl_zip_open(&z[a], apks[a], zerr, sizeof(zerr))) { tl_log_line("aot: %s: %s", apks[a], zerr); continue; }
        for (size_t i = 0; i < z[a].count; i++) {
            const char *n = z[a].entries[i].name;
            size_t l = strlen(n);
            static const char *const prefixes[] = { "lib/arm64-v8a/", "lib/arm64/" };
            const char *base = NULL;
            for (int p = 0; p < 2 && !base; p++) {
                size_t pl = strlen(prefixes[p]);
                if (l > pl + 3 && !strncmp(n, prefixes[p], pl) && !strcmp(n + l - 3, ".so") && !strchr(n + pl, '/'))
                    base = n + pl;
            }
            if (!base) continue;
            bool seen = false;
            for (int k = 0; k < njobs && !seen; k++) seen = !strcmp(jobs[k].name, base);
            if (seen) continue;
            if (njobs == cap) { cap = cap ? cap * 2 : 16; aot_job *nl = realloc(jobs, (size_t)cap * sizeof(aot_job)); if (!nl) { snprintf(err, errlen, "out of memory"); goto out; } jobs = nl; }
            memset(&jobs[njobs], 0, sizeof(aot_job));
            jobs[njobs].apk = a;
            jobs[njobs].e = &z[a].entries[i];
            jobs[njobs].name = base;
            jobs[njobs].hint = z[a].entries[i].usize;
            njobs++;
        }
    }
    /* Largest first: the long poles start immediately and the
     * tail is small libraries; order is deterministic. */
    if (njobs > 1) qsort(jobs, (size_t)njobs, sizeof(aot_job), job_order);
    if (progress) progress(user, 0, njobs, NULL);

    int workers = njobs < 4 ? njobs : 4;
    if (workers < 1) workers = 1;
    prepare_pool pool;
    memset(&pool, 0, sizeof(pool));
    pool.apks = apks;
    pool.z = z;
    pool.jobs = jobs;
    pool.njobs = njobs;
    pool.ctx = (prepare_ctx){ cache_dir, shared_cache_dir, password,
                              cert_tag, sign_ident, p12, p12_len };
    pool.progress = progress;
    pool.user = user;
    pthread_mutex_init(&pool.lock, NULL);
    pthread_cond_init(&pool.cond, NULL);
    pthread_t threads[4];
    int spawned = 0;
    for (int i = 0; i < workers; i++) {
        if (pthread_create(&threads[i], NULL, prepare_worker, &pool) == 0)
            spawned++;
        else
            break;
    }
    if (spawned == 0) {
        prepare_worker(&pool);      /* no threads: run inline */
        workers = 1;
    } else {
        for (int i = 0; i < spawned; i++) pthread_join(threads[i], NULL);
        workers = spawned;
    }
    pthread_mutex_destroy(&pool.lock);
    pthread_cond_destroy(&pool.cond);

    tl_aot_stats st;
    memset(&st, 0, sizeof(st));
    st.parallel = workers;
    ready = 0;
    int shown = 0;
    for (int k = 0; k < njobs; k++) {
        aot_job *job = &jobs[k];
        if (job->is_tar) {
            /* One tried line-less entry; its contents are in
             * the cache/ms counters only. */
            st.tried += 1;
            if (job->result > 0) st.ready += 1;
            else st.skipped += 1;
            if (job->len > (size_t)96 * 1024 * 1024) st.oversize += 1;
        } else {
            st.tried += job->sub.tried;
            st.ready += job->sub.ready;
            st.skipped += job->sub.skipped;
            st.oversize += job->sub.oversize;
        }
        st.cache_hit += job->sub.cache_hit;
        st.cache_miss += job->sub.cache_miss;
        st.convert_ms += job->sub.convert_ms;
        st.sign_ms += job->sub.sign_ms;
        ready += job->is_tar ? (job->result > 0 ? 1 : 0) : job->sub.ready;
        if (job->is_tar) continue;   /* tar contents have no per-lib line */
        if (shown >= 16) continue;
        shown++;
        const char *what = job->result > 0
            ? (job->cache == 1 ? "转换=沿用 签名=沿用" : "转换=过 签名=过")
            : (job->result == 0 ? "转换=跳过非arm64 签名=无"
                                : "转换=失败 签名=无");
        proof_line("AOT·%s %s 大小=%zuKiB%s src=0a894934",
                   job->name, what, job->len >> 10,
                   job->len > (size_t)96 * 1024 * 1024
                       ? " 守卫=超96MB仍转换" : "");
    }
    /* Tar libraries count in 尝试 but have no per-lib line;
     * shown counts only lined libraries, capped at 16. */
    int lined = 0;
    for (int k = 0; k < njobs; k++) if (!jobs[k].is_tar) lined++;
    int shown_want = lined < 16 ? lined : 16;
    st.wall_ms = now_ms() - wall0;
    proof_line("AOT证明 尝试=%d 转换签名=%d 缓存命中=%d 缓存未命中=%d "
               "跳过=%d 超96MB=%d 并行=%d 逐库行=%d/16 src=0a894934",
               st.tried, st.ready, st.cache_hit, st.cache_miss,
               st.skipped, st.oversize, st.parallel, shown_want);
    {
        char proof_path[1200];
        snprintf(proof_path, sizeof(proof_path), "%s/aot-proof.txt", cache_dir);
        if (g_proof) write_text(proof_path, g_proof);
    }
    if (stats) *stats = st;
    if (errlen) err[0] = 0;
out:
    for (int a = 0; a < napks; a++) if (z[a].map) tl_zip_close(&z[a]);
    free(z); free(jobs);
    return ready;
}

int husk_aot_prepare(const char *const *apks, int napks, const char *cache_dir,
                     const uint8_t *p12, size_t p12_len,
                     const char *password, const char *cert_tag,
                     const char *sign_ident,
                     tl_aot_progress_fn progress, void *user,
                     char *err, size_t errlen)
{
    return husk_aot_prepare2(apks, napks, cache_dir, NULL, p12, p12_len,
                             password, cert_tag, sign_ident,
                             progress, user, NULL, err, errlen);
}
