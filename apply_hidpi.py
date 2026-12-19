# -*- coding: utf-8 -*-
"""
apply_hidpi.py — our own quality patch, applied after apply_guard.py / apply_refresh.py.

Blurry screen fix: the app used to default HiDPI OFF, so on a 12.9" iPad Pro the guest framebuffer
was 1366x1024 points and got stretched 2x onto the 2732x2048 panel (soft text everywhere).
Now HiDPI is ON unless the user explicitly turned it off in Settings
(the stored "winios.hiDPIDisplay" key then still wins). The value read by VMViewModel comes from
WinIOSBridge.shared.hiDPIDisplay, so the Settings toggle and the actual mode agree.

  1. winios_bridge.m : init -> _hiDPIDisplay defaults to YES when the key is absent

Usage: python3 apply_hidpi.py <src_dir>
"""
import os
import sys

BR_OLD = '''        _hiDPIDisplay = [ud boolForKey:@"winios.hiDPIDisplay"];
'''

BR_NEW = '''        /* Default ON: give the guest the iPad's native pixel size (crisp text); an explicit
           toggle-off stored in Settings still wins. */
        _hiDPIDisplay = [ud objectForKey:@"winios.hiDPIDisplay"] ? [ud boolForKey:@"winios.hiDPIDisplay"] : YES;
'''


def main():
    if len(sys.argv) < 2:
        print("usage: apply_hidpi.py <src_dir>")
        return 2
    src = sys.argv[1]
    br = os.path.join(src, "ios", "Sources", "Native", "winios_bridge.m")
    with open(br, "r", encoding="utf-8") as f:
        s = f.read()
    if "Default ON: give the guest" in s:
        print("[SKIP] winios_bridge already patched (hidpi default)")
        return 0
    if s.count(BR_OLD) != 1:
        print("[FAIL] winios_bridge hidpi anchor count", s.count(BR_OLD))
        return 1
    s = s.replace(BR_OLD, BR_NEW, 1)
    with open(br, "w", encoding="utf-8", newline="") as f:
        f.write(s)
    print("hidpi default applied: winios_bridge.m")
    return 0


if __name__ == "__main__":
    sys.exit(main())
