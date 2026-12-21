/* apkcontainer_privilege.h — w71 built-in Shizuku + root
 * simulation, container sandbox only. Switches come from the
 * template before launch; both default off. Nothing here can
 * reach iOS outside the guest sandbox: commands are answered
 * by the fake-command layer, files resolve inside guest data.
 */
#ifndef APKCONTAINER_PRIVILEGE_H
#define APKCONTAINER_PRIVILEGE_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

void apkcontainer_set_privilege(bool shizuku, bool root);
/* bit0 shizuku, bit1 root */
int apkcontainer_privilege_flags(void);
bool apkcontainer_shizuku_enabled(void);
bool apkcontainer_root_enabled(void);
/* kind: ping/auth/process/su/attach/userService */
void apkcontainer_privilege_note(const char *kind);
void apkcontainer_privilege_log_proof(void);

/* Run one command with a simulated identity uid (0 root,
 * 2000 shell/Shizuku, 10001 app). Returns false when the
 * command is not one the sandbox can answer. out/err are
 * NUL-terminated, *code is the exit code. */
bool apkcontainer_privilege_exec(char **argv, int argc, int uid,
                                 char *out, size_t out_cap,
                                 char *err, size_t err_cap,
                                 int *code);
/* Run a shell line (; and && separated, simple quoting). */
bool apkcontainer_privilege_shell(const char *line, int uid,
                                  char *out, size_t out_cap,
                                  char *err, size_t err_cap,
                                  int *code);

#ifdef __cplusplus
}
#endif

#endif
