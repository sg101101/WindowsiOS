/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * Dual-mapped RX/RW JIT allocator for iOS 17..27 (including iOS 26/27 TXM).
 * Adapted from Henge (Leviidev/Henge, GPL-2.0-or-later).
 */
#ifndef WINIOS_JIT_H
#define WINIOS_JIT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WinIosDualMapping {
    uint8_t *rw_addr;
    uint8_t *rx_addr;
    size_t   size;
} WinIosDualMapping;

#define WINIOS_JIT_MAX_BYTES ((size_t)768u << 20)     /* the most the app reserves room for */
/* v24: default to the full 768 MiB. Measured on iPad14,6 (16 GB), 2026-12-20: with the old 256 MiB
   default the Windows boot alone flushed the whole cache 7 times within its first 46 s (every flush
   drops all translations and they are rebuilt lazily); at 768 MiB the same span had 1 flush and the
   desktop came up ~15 s sooner (95 s vs 111 s), 57 fps steady with a 120 Hz pointer stream and no
   stall (2 flushes in the first 200 s). 256 MiB stays selectable in Advanced settings. */
#define WINIOS_JIT_DEFAULT_BYTES ((size_t)768u << 20)

/* User limits from the app's advanced settings, set before JIT is acquired: the JIT code cache
   (MiB, 0 = the default) and the most guest RAM to reserve (MiB, 0 = as much as fits). */
void winios_jit_configure(uint32_t jit_mb, uint32_t ram_mb);
size_t winios_jit_configured_bytes(void);
void winios_jit_install_trap_handler(void);
bool winios_jit_is_debugger_attached(void);
bool winios_jit_acquire(size_t bytes, bool detach_after);
bool winios_jit_is_live(void);
WinIosDualMapping winios_jit_mapping(void);
void *winios_jit_guest_ram(uint64_t *out_bytes);
/* The virtio-gpu 3D hostmem window reserved before guest RAM (NULL if none). */
void *winios_gpu_window(uint64_t *out_bytes);
const char *winios_jit_status_text(void);
size_t winios_available_memory_bytes(void);

#ifdef __cplusplus
}
#endif

#endif
