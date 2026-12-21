/* apkcontainer-engine-shims.h — w71: engine-probe 1.1.0 shim
 * library integrated into the container guest process.
 *
 * Binding mechanism: a converted AOT dylib has no dyld imports
 * (only libSystem, empty chained fixups, MH_NOUNDEFS); the Husk
 * loader binds ELF undefined symbols at relocation time through
 * lookup_for -> tl_bionic_find, writing addresses into the
 * converted image's GOT. So shims are ep_-prefixed, statically
 * linked, and reached by table lookup — never exported under
 * bionic names (stat/pthread_mutex_lock would pollute the host).
 *
 * Lookup order in tl_bionic_find: container bionic tables first
 * (container semantics win on overlap, incl. the state-sharing
 * pthread symbols implemented in husk-tl-bionic-pthread.c), then
 * this shim table (459: 275 real / 184 degraded, degraded flags
 * unchanged from the probe), then the system exact table (434,
 * dlsym only for listed names plus _Z/__cxa/_Unwind candidates),
 * then ANGLE/MoltenVK for gl/egl/vk. Render symbols are not in
 * either table; unbound render symbols stay unresolved logging
 * stubs and are counted per library in the AOT proof lines.
 */
#ifndef APKCONTAINER_ENGINE_SHIMS_H
#define APKCONTAINER_ENGINE_SHIMS_H
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif
int ep_shim_count(void);
const char *ep_shim_name(int i);
bool ep_shim_degraded_at(int i);
void *ep_shim_find(const char *name);
/* -1 not a shim, 0 real, 1 degraded */
int ep_shim_class(const char *name);
int ep_system_count(void);
const char *ep_system_name(int i);
bool ep_system_has(const char *name);
void *ep_system_find(const char *name);

/* w71 proof counters (husk-tl-bionic.c): fallback hits since
 * process start, split real/degraded/system. The proof line is
 * emitted to the guest log on first fallback hit and again from
 * apkcontainer_engine_shim_proof() when the template asks. */
void apkcontainer_engine_shim_proof(void);
#ifdef __cplusplus
}
#endif
#endif
