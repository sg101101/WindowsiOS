# -*- coding: utf-8 -*-
"""
apply_refresh.py — our own feature patch, applied on top of
upstream 0071d69 + AppleVM windowsios-full.patch + apply_ipad16_on_applevm.py + apply_guard.py.

Turns the refresh-rate setting into a free 30-120 Hz slider and lets the virtual display's EDID
carry that rate for Windows too (was hard-wired to 60 Hz for non-Linux guests):

  1. VMViewModel.swift : frameRate clamp 30..120, frameRateMin / frameRateMax helpers
  2. SessionView.swift : Picker(30/60/120) -> Slider 30-120 Hz (step 1) showing "<n> Hz";
                         footer text updated
  3. winios_bridge.m   : HV_DISPLAY_HZ = chosen hz (clamped 30..120) for every guest, not 60 only

Usage: python3 apply_refresh.py <src_dir>
"""
import os
import sys

# ---------- 1. VMViewModel.swift ----------------------------------------------------------------
VM_OLD = '''    /// Refresh rate of the machine's screen (all machines): 30, 60 (default) or 120 where the screen can.
    @Published var frameRate: Int = { let v = UserDefaults.standard.integer(forKey: "winios.fps"); return v > 0 ? v : 60 }() {
        didSet {
            UserDefaults.standard.set(frameRate, forKey: "winios.fps")
            WinIOSBridge.shared.setDisplayFrameRate(frameRate)
        }
    }
    static var frameRateChoices: [Int] { [30, 60, 120].filter { $0 <= UIScreen.main.maximumFramesPerSecond } }
'''

VM_NEW = '''    /// Refresh rate of the machine's screen (all machines): any whole number from 30 to 120 (default 60).
    @Published var frameRate: Int = {
        let v = UserDefaults.standard.integer(forKey: "winios.fps")
        return v > 0 ? min(max(v, VMViewModel.frameRateMin), VMViewModel.frameRateMax) : 60
    }() {
        didSet {
            UserDefaults.standard.set(frameRate, forKey: "winios.fps")
            WinIOSBridge.shared.setDisplayFrameRate(frameRate)
        }
    }
    static let frameRateMin = 30
    static var frameRateMax: Int { min(120, UIScreen.main.maximumFramesPerSecond) }
    static var frameRateChoices: [Int] { [30, 60, 120].filter { $0 <= UIScreen.main.maximumFramesPerSecond } }
'''

# ---------- 2. SessionView.swift ---------------------------------------------------------------
SV_OLD_PICKER = '''                    Picker(L("刷新率", "Refresh rate"), selection: $vm.frameRate) {
                        ForEach(VMViewModel.frameRateChoices, id: \\.self) { hz in
                            Text("\\(hz) Hz").tag(hz)
                        }
                    }
'''

SV_NEW_PICKER = '''                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(L("刷新率", "Refresh rate"))
                            Spacer()
                            Text("\\(vm.frameRate) Hz").monospacedDigit().foregroundStyle(.secondary)
                        }
                        Slider(value: Binding(
                            get: { Double(vm.frameRate) },
                            set: { vm.frameRate = Int($0.rounded()) }
                        ), in: Double(VMViewModel.frameRateMin)...Double(VMViewModel.frameRateMax), step: 1)
                    }
'''

SV_OLD_FOOT_ZH = "刷新率只影响 iPad 上的画面刷新：Windows 的显卡驱动只支持 60 Hz，Windows 里始终是 60 Hz。"
SV_NEW_FOOT_ZH = "刷新率可在 30–120 Hz 之间用滑块自由调节（默认 60），下次启动 Windows 时生效：同时写入虚拟显示器的 EDID，并作为 iPad 的绘制帧率上限。"
SV_OLD_FOOT_EN = "The refresh rate only changes how often the iPad draws the screen: the Windows display driver only takes 60 Hz, so Windows itself stays at 60 Hz."
SV_NEW_FOOT_EN = "The refresh rate slider (30-120 Hz, default 60) applies the next time Windows starts: it is written into the virtual display's EDID and caps how often the iPad draws the screen."

# ---------- 3. winios_bridge.m ----------------------------------------------------------------
BR_OLD = '''        NSInteger hz = [[NSUserDefaults standardUserDefaults] integerForKey:@"winios.fps"];
        if (hz <= 0 || !winios_machine_is_linux()) hz = 60;
        setenv("HV_DISPLAY_HZ", [NSString stringWithFormat:@"%ld", (long)hz].UTF8String, 1);
'''

BR_NEW = '''        NSInteger hz = [[NSUserDefaults standardUserDefaults] integerForKey:@"winios.fps"];
        if (hz <= 0) hz = 60;
        if (hz < 30) hz = 30;
        if (hz > 120) hz = 120;
        setenv("HV_DISPLAY_HZ", [NSString stringWithFormat:@"%ld", (long)hz].UTF8String, 1);
'''


def main():
    if len(sys.argv) < 2:
        print("usage: apply_refresh.py <src_dir>")
        return 2
    src = sys.argv[1]
    vm = os.path.join(src, "ios", "Sources", "VMViewModel.swift")
    sv = os.path.join(src, "ios", "Sources", "SessionView.swift")
    br = os.path.join(src, "ios", "Sources", "Native", "winios_bridge.m")
    edits = []

    with open(vm, "r", encoding="utf-8") as f:
        s = f.read()
    if "frameRateMin" not in s:
        if s.count(VM_OLD) != 1:
            print("[FAIL] VMViewModel anchor count", s.count(VM_OLD))
            return 1
        s = s.replace(VM_OLD, VM_NEW, 1)
        with open(vm, "w", encoding="utf-8", newline="") as f:
            f.write(s)
        edits.append("VMViewModel.swift")
    else:
        print("[SKIP] VMViewModel already patched")

    with open(sv, "r", encoding="utf-8") as f:
        s = f.read()
    if "VMViewModel.frameRateMin)...Double(VMViewModel.frameRateMax)" not in s:
        if s.count(SV_OLD_PICKER) != 1:
            print("[FAIL] SessionView picker anchor count", s.count(SV_OLD_PICKER))
            return 1
        s = s.replace(SV_OLD_PICKER, SV_NEW_PICKER, 1)
        if s.count(SV_OLD_FOOT_ZH) != 1 or s.count(SV_OLD_FOOT_EN) != 1:
            print("[FAIL] SessionView footer anchor count", s.count(SV_OLD_FOOT_ZH), s.count(SV_OLD_FOOT_EN))
            return 1
        s = s.replace(SV_OLD_FOOT_ZH, SV_NEW_FOOT_ZH, 1).replace(SV_OLD_FOOT_EN, SV_NEW_FOOT_EN, 1)
        with open(sv, "w", encoding="utf-8", newline="") as f:
            f.write(s)
        edits.append("SessionView.swift")
    else:
        print("[SKIP] SessionView already patched")

    with open(br, "r", encoding="utf-8") as f:
        s = f.read()
    if "if (hz < 30) hz = 30;" not in s:
        if s.count(BR_OLD) != 1:
            print("[FAIL] winios_bridge anchor count", s.count(BR_OLD))
            return 1
        s = s.replace(BR_OLD, BR_NEW, 1)
        with open(br, "w", encoding="utf-8", newline="") as f:
            f.write(s)
        edits.append("winios_bridge.m")
    else:
        print("[SKIP] winios_bridge already patched")

    print("refresh slider applied:", edits)
    return 0


if __name__ == "__main__":
    sys.exit(main())
