/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * apkcontainer_contacts.h — W52: guest contacts bridge to the
 * template (Contacts framework). Template implements with
 * @_cdecl; plugin links weak. The contacts switch defaults
 * OFF: the engine bridge blocks before calling here, so no
 * authorization prompt fires until the user turns it on.
 */
#ifndef APKCONTAINER_CONTACTS_H
#define APKCONTAINER_CONTACTS_H

#ifdef __cplusplus
extern "C" {
#endif

/* All contacts as JSON array into result; byte count, or -1
 * when authorization is denied. */
__attribute__((weak_import)) int apkcontainer_contacts_fetch(
    char *result, int result_cap);
__attribute__((weak_import)) int apkcontainer_contacts_groups(
    char *result, int result_cap);
/* Create/update from JSON; numeric id or -1. */
__attribute__((weak_import)) int apkcontainer_contacts_save(
    const char *json);
__attribute__((weak_import)) int apkcontainer_contacts_delete(int id);

#ifdef __cplusplus
}
#endif

#endif /* APKCONTAINER_CONTACTS_H */
