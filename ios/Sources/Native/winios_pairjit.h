/* SPDX-License-Identifier: GPL-2.0-or-later */
/* winios_pairjit.h - ours (v15): "内部 JIT"：用配对文件在 App 内部直接取得 CS_DEBUGGED。 */
#ifndef WINIOS_PAIRJIT_H
#define WINIOS_PAIRJIT_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Uses the pairing record at `pairing_path` (.mobiledevicepairing / lockdown plist) on the device
 * itself: usbmuxd -> lockdownd (StartSession + TLS) -> com.apple.debugserver.DVTSecureSocketProxy
 * -> RSP "vAttach;<pid>" / "D".  Returns 0 when CS_DEBUGGED is set afterwards (then
 * winios_jit_acquire() can succeed); negative on error, with a human readable reason in `status`. */
int winios_pairjit_enable(const char *pairing_path, char *status, size_t status_size);

#ifdef __cplusplus
}
#endif

#endif /* WINIOS_PAIRJIT_H */
