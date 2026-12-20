/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HV_WINVM_H
#define HV_WINVM_H

#include <stddef.h>
#include <stdint.h>

#include "winvirt.h"

typedef struct HvWinVmConfig {
    const char *code_fd;      /* 64 MB EDK2 UEFI firmware (read-only) */
    const char *vars_fd;      /* 64 MB UEFI NVRAM (read/write persistent) */
    const char *disk0;        /* Primary NVMe disk image (raw or .hvsparse) */
    const char *disk1;        /* Optional secondary/installer NVMe disk image (read-only) */
    const char *share_dir;    /* Optional host folder shared over WebDAV at http://10.0.2.4/ */
    const char *share_sock;   /* Path for internal WebDAV Unix domain socket */
    int ncpus;
    uint64_t ram_mb;
    size_t jit_bytes;
    void *jit_rx;             /* Optional split RX/RW JIT pointers for iOS TXM */
    void *jit_rw;
    void *prealloc_ram;       /* Optional pre-allocated Guest RAM (ledger-exempt on iOS) */
    int no_net;
    int enable_sound;
    int log;
    int stats_interval;
} HvWinVmConfig;

int hv_winvm_create(const HvWinVmConfig *cfg, char *err, size_t errlen);
void hv_winvm_start(int spawn_cpu0, void (*on_exit)(int reason));
int hv_winvm_run_cpu0(void);
void hv_winvm_stop(void);
void hv_winvm_power_button(void);
void hv_winvm_flush_disks(void);
/* Stops every guest CPU where it is (1) or lets them go on (0). Devices keep running: what the
   guest already queued is finished. */
void hv_winvm_set_paused(int paused);
/* Feeds bytes to the guest serial console (blocks while its FIFO is full). */
void hv_winvm_serial_send(const char *bytes, size_t n);

/* Display & screenshot hooks (any thread) */
void hv_winvm_set_display_layer(void *ca_metal_layer);
int hv_winvm_display_size(uint32_t *w, uint32_t *h);
uint64_t hv_winvm_display_frames(void);
int hv_winvm_save_png(const char *path);
/* Preferred display mode for virtio-gpu (e.g. the iPad screen in points); the guest driver
   is told through a display-change event. No-op without virtio-gpu. */
void hv_winvm_set_preferred_display(uint32_t w, uint32_t h);
/* virtio-gpu status line for diagnostics; returns -1 without virtio-gpu. */
int hv_winvm_gpu_status(char *buf, unsigned len);

/* Input hooks (any thread) */
void hv_winvm_key_hid(uint8_t usage, int down);
void hv_winvm_key_linux(uint16_t code, int down);
/* Normalized tablet pointer: x_norm, y_norm in [0.0, 1.0] mapped to 0..32767;
 * buttons: bit0=Left, bit1=Right, bit2=Middle; wheel: -127..127. */
void hv_winvm_tablet(double x_norm, double y_norm, uint8_t buttons, int8_t wheel);
void hv_winvm_send_ctrl_alt_del(void);
void hv_winvm_usb_stats(int *kbd_ready, int *tab_ready, uint64_t *delivered);
/* v23: input queue counters + latency (queue -> guest delivery), microseconds */
void hv_winvm_input_stats(uint64_t *tab_queued, uint64_t *tab_coalesced, uint64_t *tab_delivered,
                          uint64_t *kbd_delivered, uint32_t *tab_backlog,
                          uint64_t *lat_avg_us, uint64_t *lat_max_us, uint64_t *lat_last_us);
void hv_winvm_engine_stats(uint64_t *jit_used_bytes, uint64_t *jit_cap_bytes,
                           uint64_t *jit_full_flushes, uint64_t *wfi_ticks);
int hv_winvm_share_up(void);

HvMachine *hv_winvm_machine(void);
HvWinVirt *hv_winvm_board(void);
const char *hv_winvm_reason_name(int reason);

#endif
