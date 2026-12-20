#!/usr/bin/env python3
"""Raise the app's fd limit (root cause of the run#8 3D slowdown) + guard robustness.

Evidence (run#8, 3D boot log = Documents/winvm.prev.log pulled over the log HTTP server):
  * 1398x  err:   event: kqueue() failed: Too many open files (fd exhaustion? raise RLIMIT_NOFILE)
  *   87x  err:   event: pipe() failed for exported fd: Too many open files
  *   10x  err:   shm texture: shm_open failed: 24 (EMFILE)
  *    7x  virtio-gpu3d: context N (capset 7 'msedge.exe') could not be created: 12 (errno 24 Too many open files)
  *   15x  Slirp-CRITICAL: open_unix(): Too many open files
  *        "scanout blob res 113: no Metal texture (type 0)" -> CPU readback scanout
  *        the 90 s "ok" guard write went through writeToFile:atomically: (needs a temp fd) while the
           fd table was full, so the guard stayed "armed" -> next boot "tripped" -> 2D 800x600.
The 3D stack (Neptune/DXMT on the host) uses one kqueue fd per event + one pipe per exported event fd +
one shm fd per shared texture; an iPadOS app starts with a tiny RLIMIT_NOFILE (default 256) and runs
out within the first minute of a 3D boot.  dxmt-native itself says: "fd exhaustion? raise RLIMIT_NOFILE".

This script (runs after apply_metalval.py / apply_logsrv.py):
  1. adds winios_fd_count() + winios_raise_nofile(): reads RLIMIT_NOFILE, raises the soft limit to
     10240 (clamped to the hard limit; tries to raise the hard limit too), logs cur/max/open fds;
     called at the top of -[WinIOSBridge init] (earliest Objective-C entry we own) and again right
     after winios_capture_stderr in startConfiguredVMInDirectory (so the result lands in winvm.log);
  2. appends open_fds / nofile_cur / nofile_max to Documents/boot_status.txt (every diag tick);
  3. 3D boot guard: settle after 30 s instead of 90 s, log whether the "ok" write actually succeeded,
     and count "app left the foreground while the VM still runs" as a settled boot (write "ok" in
     onAppInactive) so swipe-up-then-restart no longer falls back to 2D.

Idempotent.  Usage: python3 apply_fdlimit.py <src-root>
"""
import pathlib
import sys

INC_ANCHOR = "#include <string.h>\n#include <sys/stat.h>\n"
INC_NEW = "#include <string.h>\n#include <sys/resource.h>\n#include <dirent.h>\n#include <sys/stat.h>\n"

IMPL_ANCHOR = "\n@implementation WinIOSBridge\n"

FD_BLOCK = r'''/* ---- fd budget (ours) ----------------------------------------------------------------
   iPadOS starts an app with a small RLIMIT_NOFILE; the 3D stack (one kqueue per Neptune
   event, one pipe per exported event fd, one shm fd per shared texture) runs it out in the
   first minute of a 3D boot: kqueue()/pipe()/shm_open()/slirp/ctx-create/blob-create then
   all fail with EMFILE -> laggy 3D, black browser, and the guard "ok" write fails too.
   Raise the soft limit as far as the hard limit allows (10240) and keep reporting both. */
static int winios_fd_count(void) {
    DIR *d = opendir("/dev/fd");
    if (!d) return -1;
    int n = 0;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (e->d_name[0] == '.') continue; /* ".", ".." (and the dir fd is not listed on Darwin) */
        n++;
    }
    closedir(d);
    return n;
}
static void winios_nofile_report(const char *where) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) != 0) {
        fprintf(stderr, "winvm: nofile[%s] getrlimit failed: %s (open fds %d)\n", where, strerror(errno), winios_fd_count());
        return;
    }
    fprintf(stderr, "winvm: nofile[%s] cur=%llu max=%llu open_fds=%d\n", where,
            (unsigned long long)rl.rlim_cur, (unsigned long long)rl.rlim_max, winios_fd_count());
}
static void winios_raise_nofile(const char *where) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) != 0) return;
    const rlim_t want = 10240;
    if (rl.rlim_cur < want) {
        rlim_t target = want;
        if (rl.rlim_max != RLIM_INFINITY && rl.rlim_max < want) {
            struct rlimit up = { want, want };
            if (setrlimit(RLIMIT_NOFILE, &up) == 0) {
                target = want;
                rl.rlim_cur = want;
                rl.rlim_max = want;
            } else {
                target = rl.rlim_max; /* only the soft limit can be raised up to the hard limit */
            }
        }
        if (rl.rlim_cur < want) {
            struct rlimit n = { target, rl.rlim_max };
            if (setrlimit(RLIMIT_NOFILE, &n) != 0) {
                fprintf(stderr, "winvm: nofile[%s] setrlimit(%llu) failed: %s\n", where,
                        (unsigned long long)target, strerror(errno));
            }
        }
    }
    winios_nofile_report(where);
}
'''

INIT_ANCHOR = '- (instancetype)init {\n    /* Metal validation layer OFF (ours)'
INIT_NEW = '- (instancetype)init {\n    winios_raise_nofile("bridge-init");\n    /* Metal validation layer OFF (ours)'

START_ANCHOR = "    winios_capture_stderr([self documentsPath]);\n    winios_log_gpu_caps();\n"
START_NEW = "    winios_capture_stderr([self documentsPath]);\n    winios_raise_nofile(\"vm-start\");\n    winios_log_gpu_caps();\n"

DIAG_ANCHOR = '''        gpuLine,
        (int)_hiDPIDisplay];
    [txt writeToFile:statusFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
}'''
DIAG_NEW = '''        gpuLine,
        (int)_hiDPIDisplay];
    { /* ours: open-fd count + RLIMIT_NOFILE (the 3D stack runs out of fds otherwise) */
        struct rlimit rl;
        unsigned long long cur = 0, mx = 0;
        if (getrlimit(RLIMIT_NOFILE, &rl) == 0) { cur = (unsigned long long)rl.rlim_cur; mx = (unsigned long long)rl.rlim_max; }
        char extra[128];
        snprintf(extra, sizeof extra, "open_fds: %d\\nnofile_cur: %llu\\nnofile_max: %llu\\n", winios_fd_count(), cur, mx);
        txt = [txt stringByAppendingString:[NSString stringWithUTF8String:extra]];
    }
    [txt writeToFile:statusFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
}'''

SETTLE_ANCHOR = '''        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90ull * NSEC_PER_SEC)), _diagQueue, ^{
            typeof(self) gss = gws;
            if (gss && gss->_vmRunning) {
                [@"ok\\n" writeToFile:guardPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                fprintf(stderr, "winvm: gpu3d guard: 3D boot settled, 3D allowed next time\\n");
            }
        });'''
SETTLE_NEW = '''        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30ull * NSEC_PER_SEC)), _diagQueue, ^{
            typeof(self) gss = gws;
            if (gss && gss->_vmRunning) {
                BOOL ok = [@"ok\\n" writeToFile:guardPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                fprintf(stderr, "winvm: gpu3d guard: 3D boot settled%s\\n", ok ? ", 3D allowed next time" : " but guard write FAILED");
            }
        });'''

INACTIVE_ANCHOR = '''        hv_winvm_set_paused(1);
        fprintf(stderr, "winvm: paused (app not in front)\\n");
'''
INACTIVE_NEW = '''        hv_winvm_set_paused(1);
        fprintf(stderr, "winvm: paused (app not in front)\\n");
        { /* 3D boot guard: leaving the app while the 3D VM still runs is a user exit, not a crash */
            NSString *gp = [[self documentsPath] stringByAppendingPathComponent:@"gpu3d_guard6.txt"];
            NSString *g = [[NSString stringWithContentsOfFile:gp encoding:NSUTF8StringEncoding error:nil]
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if ([g isEqualToString:@"armed"]) {
                BOOL ok = [@"ok\\n" writeToFile:gp atomically:YES encoding:NSUTF8StringEncoding error:nil];
                fprintf(stderr, "winvm: gpu3d guard: left the app while running -> %s\\n", ok ? "settled" : "ok write FAILED");
            }
        }
'''


def patch(root: str) -> int:
    root = pathlib.Path(root)
    bridge = root / "ios/Sources/Native/winios_bridge.m"
    s = bridge.read_text(encoding="utf-8")

    # 1) includes
    if "#include <sys/resource.h>" not in s:
        assert INC_ANCHOR in s, "string.h/sys/stat.h include anchor not found"
        s = s.replace(INC_ANCHOR, INC_NEW, 1)
        print("patched: includes sys/resource.h + dirent.h")
    else:
        print("already patched: includes")

    # 2) helper block right before @implementation WinIOSBridge
    if "winios_raise_nofile" not in s:
        assert IMPL_ANCHOR in s, "@implementation WinIOSBridge anchor not found"
        s = s.replace(IMPL_ANCHOR, "\n" + FD_BLOCK + IMPL_ANCHOR, 1)
        print("patched: inserted winios_fd_count/winios_raise_nofile")
    else:
        print("already patched: fd helpers")

    # 3) call at the top of -[WinIOSBridge init]
    if 'winios_raise_nofile("bridge-init");' not in s:
        assert INIT_ANCHOR in s, "-[WinIOSBridge init] anchor not found"
        s = s.replace(INIT_ANCHOR, INIT_NEW, 1)
        print("patched: -[WinIOSBridge init] raises RLIMIT_NOFILE")
    else:
        print("already patched: init call")

    # 4) call right after stderr capture at VM start (logs land in winvm.log)
    if 'winios_raise_nofile("vm-start");' not in s:
        assert START_ANCHOR in s, "startConfiguredVMInDirectory capture_stderr anchor not found"
        s = s.replace(START_ANCHOR, START_NEW, 1)
        print("patched: startConfiguredVMInDirectory raises RLIMIT_NOFILE")
    else:
        print("already patched: vm-start call")

    # 5) boot_status.txt diagnostics
    if "nofile_cur:" not in s:
        assert DIAG_ANCHOR in s, "writeDiagnosticsSnapshot tail anchor not found"
        s = s.replace(DIAG_ANCHOR, DIAG_NEW, 1)
        print("patched: boot_status.txt gains open_fds/nofile_cur/nofile_max")
    else:
        print("already patched: diagnostics")

    # 6) guard settle: 30 s + report write result
    if "30ull * NSEC_PER_SEC" not in s:
        assert SETTLE_ANCHOR in s, "guard settle block anchor not found (apply_metalval.py first?)"
        s = s.replace(SETTLE_ANCHOR, SETTLE_NEW, 1)
        print("patched: guard settle 90s -> 30s, write result logged")
    else:
        print("already patched: guard settle")

    # 7) guard: leaving the app while running settles the boot
    if "left the app while running" not in s:
        assert INACTIVE_ANCHOR in s, "onAppInactive anchor not found"
        s = s.replace(INACTIVE_ANCHOR, INACTIVE_NEW, 1)
        print("patched: onAppInactive settles armed guard")
    else:
        print("already patched: onAppInactive guard")

    bridge.write_text(s, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(patch(sys.argv[1] if len(sys.argv) > 1 else "."))