# -*- coding: utf-8 -*-
"""
apply_guard.py — our own hardening patch, applied on top of
upstream 0071d69 + AppleVM windowsios-full.patch + apply_ipad16_on_applevm.py.

Adds a "3D boot guard" to ios/Sources/Native/winios_bridge.m:

  * every boot that starts the VM with 3D enabled writes "armed" to Documents/gpu3d_guard.txt
  * once the VM has been running 90 s, or reaches a normal VM exit (guest shutdown), it writes "ok"
  * if the app went away (killed / crashed) before that, the next boot sees a stale "armed",
    turns it into "tripped" and boots on the 2D device only (Windows keeps the Basic Display path)
  * "tripped" stays until the user deletes Documents/gpu3d_guard.txt
  * with 3D switched off (no gpu3d.on / "off"), the guard file is removed so the switch resets

Host-side control flow only (no device code): a bad 3D state cannot trap the iPad in a 3D crash loop.

Usage: python3 apply_guard.py <src_dir>
"""
import os
import sys

ANCHOR_LOOP_END = '''        if (t != nil && ![t hasPrefix:@"off"] && ![t hasPrefix:@"0"]) gpu3dOn = YES;
    }
'''

GUARD_BLOCK = '''        if (t != nil && ![t hasPrefix:@"off"] && ![t hasPrefix:@"0"]) gpu3dOn = YES;
    }
    /* ---- 3D boot guard (ours): a 3D-enabled boot that never settles before the app goes away
       leaves "armed" behind; the next boot then stays on the 2D device until the user deletes
       Documents/gpu3d_guard.txt. Keeps a bad 3D state from turning into a crash loop. ---- */
    NSString *guardPath = [[self documentsPath] stringByAppendingPathComponent:@"gpu3d_guard.txt"];
    BOOL gpu3dBoot3D = NO;
    if (!winios_machine_is_linux()) {
        NSString *g = [[NSString stringWithContentsOfFile:guardPath encoding:NSUTF8StringEncoding error:nil]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (gpu3dOn && g.length && ![g isEqualToString:@"ok"]) {
            if ([g isEqualToString:@"armed"]) {
                [@"tripped\\n" writeToFile:guardPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
            gpu3dOn = NO;
            fprintf(stderr, "winvm: gpu3d guard active (state %s) -> booting on the 2D device\\n", g.UTF8String);
        } else if (!gpu3dOn) {
            [[NSFileManager defaultManager] removeItemAtPath:guardPath error:nil];
        }
        if (gpu3dOn) {
            [@"armed\\n" writeToFile:guardPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            gpu3dBoot3D = YES;
        }
    }
'''

ANCHOR_START_TIMER = '''    hv_winvm_start(1, vm_exit_trampoline);

    [self startDiagTimer];
'''

GUARD_SETTLE = '''    hv_winvm_start(1, vm_exit_trampoline);

    [self startDiagTimer];
    if (gpu3dBoot3D) {
        __weak typeof(self) gws = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90ull * NSEC_PER_SEC)), _diagQueue, ^{
            typeof(self) gss = gws;
            if (gss && gss->_vmRunning) {
                [@"ok\\n" writeToFile:guardPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                fprintf(stderr, "winvm: gpu3d guard: 3D boot settled, 3D allowed next time\\n");
            }
        });
    }
'''

ANCHOR_EXIT = '''- (void)handleVMExitWithReason:(NSString *)reason {
    _vmRunning = NO;
'''

GUARD_EXIT = '''- (void)handleVMExitWithReason:(NSString *)reason {
    { /* 3D boot guard: a normal VM exit (guest shutdown) counts as a settled 3D boot */
        NSString *gp = [[self documentsPath] stringByAppendingPathComponent:@"gpu3d_guard.txt"];
        NSString *g = [[NSString stringWithContentsOfFile:gp encoding:NSUTF8StringEncoding error:nil]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([g isEqualToString:@"armed"]) {
            [@"ok\\n" writeToFile:gp atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    }
    _vmRunning = NO;
'''


def main():
    if len(sys.argv) < 2:
        print("usage: apply_guard.py <src_dir>")
        return 2
    src = sys.argv[1]
    path = os.path.join(src, "ios", "Sources", "Native", "winios_bridge.m")
    if not os.path.isfile(path):
        print("[FAIL] missing", path)
        return 1
    with open(path, "r", encoding="utf-8") as f:
        s = f.read()
    if "3D boot guard (ours)" in s:
        print("[SKIP] guard already applied")
        return 0
    n = 0
    for anchor, repl, tag in ((ANCHOR_LOOP_END, GUARD_BLOCK, "loop-end"),
                              (ANCHOR_START_TIMER, GUARD_SETTLE, "start+timer"),
                              (ANCHOR_EXIT, GUARD_EXIT, "vm-exit")):
        cnt = s.count(anchor)
        if cnt != 1:
            print("[FAIL] anchor %s found %d times" % (tag, cnt))
            return 1
        s = s.replace(anchor, repl, 1)
        n += 1
        print("[OK] %s patched" % tag)
    with open(path, "w", encoding="utf-8", newline="") as f:
        f.write(s)
    print("guard applied: %d edits -> %s" % (n, path))
    return 0


if __name__ == "__main__":
    sys.exit(main())
