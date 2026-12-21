/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_perm.h — W51: guest permission bridge to the
 * template (iOS system authorization + real data paths).
 *
 * The template (ContainerTemplate, guest process) implements
 * these with @_cdecl; the plugin binary has no guest view and
 * links them weak (NULL there, every caller checks). Kinds:
 * 0 camera, 1 microphone, 2 location, 3 notifications,
 * 4 photos, 5 contacts, 6 calendar, 7 reminders, 8 motion,
 * 9 bluetooth, 10 speech, 11 faceid, 12 music, 13 tracking.
 * Status: 0 notDetermined, 1 authorized, 2 denied,
 * 3 restricted, 4 limited/provisional (counts as granted).
 */
#ifndef APKCONTAINER_PERM_H
#define APKCONTAINER_PERM_H

#ifdef __cplusplus
extern "C" {
#endif

enum {
    TL_PERM_KIND_CAMERA = 0, TL_PERM_KIND_MIC = 1,
    TL_PERM_KIND_LOCATION = 2, TL_PERM_KIND_NOTIF = 3,
    TL_PERM_KIND_PHOTOS = 4, TL_PERM_KIND_CONTACTS = 5,
    TL_PERM_KIND_CALENDAR = 6, TL_PERM_KIND_REMINDERS = 7,
    TL_PERM_KIND_MOTION = 8, TL_PERM_KIND_BLUETOOTH = 9,
    TL_PERM_KIND_SPEECH = 10, TL_PERM_KIND_FACEID = 11,
    TL_PERM_KIND_MUSIC = 12, TL_PERM_KIND_TRACKING = 13,
    TL_PERM_KIND_LOCALNET = 14
};
enum {
    TL_PERM_ST_NOT_DETERMINED = 0, TL_PERM_ST_AUTHORIZED = 1,
    TL_PERM_ST_DENIED = 2, TL_PERM_ST_RESTRICTED = 3,
    TL_PERM_ST_LIMITED = 4
};

__attribute__((weak_import)) int apkcontainer_perm_status(int kind);
/* Blocks the calling (guest) thread until the system prompt is
 * answered; returns the status after. Already-denied returns
 * at once without prompting again. */
__attribute__((weak_import)) int apkcontainer_perm_request(int kind);
/* out: lat, lon, accuracyM, altitudeM, speedMps, bearingDeg,
 * timeMs. Returns 1 with a real fix, 0 without. May prompt
 * once when location is notDetermined. */
__attribute__((weak_import)) int apkcontainer_perm_location(double out[7]);
/* 1 = scheduled with UNUserNotificationCenter. */
__attribute__((weak_import)) int apkcontainer_perm_notify(
    const char *ident, const char *title, const char *body);
__attribute__((weak_import)) void apkcontainer_perm_cancel(
    const char *ident, int all);
/* PCM16 interleaved ring buffer fed by AVAudioEngine. */
__attribute__((weak_import)) int apkcontainer_perm_mic_start(
    int sample_rate, int channels);
__attribute__((weak_import)) int apkcontainer_perm_mic_read(
    unsigned char *buf, int bytes);
__attribute__((weak_import)) void apkcontainer_perm_mic_stop(void);
__attribute__((weak_import)) long apkcontainer_perm_mic_samples(void);
/* kind 0 = camera capture, 1 = photo pick. Blocks until the
 * picker finishes; on success writes the JPEG to out_path
 * (or a template-chosen path when out_path is empty) and
 * copies the final path into result. 1 = delivered. */
__attribute__((weak_import)) int apkcontainer_perm_capture(
    int kind, const char *out_path, char *result, int result_cap);
/* Emit the perm: proof line (mask/statuses/counters). */
__attribute__((weak_import)) void apkcontainer_perm_log_proof(void);

/* Android permission name -> mask bit (0 = no switch) and iOS
 * kind (-1 = none). Implemented in husk-tl-permissions.c. */
void tl_perm_for_android(const char *name, unsigned *bit, int *kind);
/* 0 granted / -1 denied for an Android permission name:
 * switch off or iOS denied/restricted/notDetermined (runtime
 * kinds) -> -1; unknown/normal permissions -> 0. */
int tl_perm_check_android(const char *name);
/* Same, but prompts iOS once when notDetermined and the
 * switch is on. Blocks; call off the guest main thread. */
int tl_perm_request_android(const char *name);

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_PERM_H */
