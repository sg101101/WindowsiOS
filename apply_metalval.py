#!/usr/bin/env python3
"""Turn the Metal API validation layer OFF and start a fresh 3D-boot-guard generation.

Evidence (ipadlogs/winvm.prev.log, 3D boot on iPad Pro M2 / iPadOS 16.6.1):
  validateWithDevice:4170: failed assertion `Render Pipeline Descriptor Validation
  pixelFormat, for color render target(0), MTLPixelFormatA8Unorm is not color renderable.'
  ... Blending is enabled for render target 0; however, the pixelformat
  MTLPixelFormatA8Unorm for this render target is not blendable.'
The assert comes from the Metal validation layer inside DXMT's render-pipeline
creation (DXMT's format table marks A8Unorm as a colour/blendable target); the
abort takes the whole app down, the 3D boot guard records "tripped" and every
later boot falls back to the 2D device (ramfb 800x600 -> blurry, no resolution
control).

Note (learned the hard way): MTL_DEBUG_LAYER=0 does NOT disable that check -- the
crash report of the env-var build (WindowsiOS-2026-12-20-045351.ips) still shows
AGXMetalG14G createRenderPipeline -> validateWithDevice -> MTLReportFailure ->
abort.  DXMT's descriptor validation is always on; the real fix is patch_dxmt.py
(stop advertising A8Unorm as a colour render target).  The setenv below is kept
(no harm), and the guard generation is bumped so a new build retries 3D once.

This script:
  1. sets MTL_DEBUG_LAYER=0 / MTL_SHADER_VALIDATION=0 at the very start of the
     process: -[WinIOSBridge init] (reached from VMViewModel.init, before any
     MTLCreateSystemDefaultDevice / CAMetalLayer exists) and in
     WindowsiOSApp.init();
  2. renames the guard state file gpu3d_guard*.txt -> gpu3d_guard6.txt, so this
     build gets one fresh 3D attempt even though an older guard says "tripped"
     (older guard files are left in place, ignored).

Idempotent.  Usage: python3 apply_metalval.py <src-root>
"""
import pathlib
import sys


def patch(root: str) -> int:
    root = pathlib.Path(root)
    bridge = root / "ios/Sources/Native/winios_bridge.m"
    s = bridge.read_text(encoding="utf-8")

    # 1) env at the top of -[WinIOSBridge init]
    old = '- (instancetype)init {\n    if ((self = [super init])) {\n        _vmStatus = @"Idle";'
    new = (
        '- (instancetype)init {\n'
        '    /* Metal validation layer OFF (ours): on iPadOS 16 it aborts the app on DXMT\'s\n'
        '       A8 render-target pipelines ("MTLPixelFormatA8Unorm is not color renderable"). */\n'
        '    setenv("MTL_DEBUG_LAYER", "0", 1);\n'
        '    setenv("MTL_SHADER_VALIDATION", "0", 1);\n'
        '    if ((self = [super init])) {\n        _vmStatus = @"Idle";'
    )
    if "MTL_DEBUG_LAYER" not in s:
        assert old in s, "WinIOSBridge -init anchor not found"
        s = s.replace(old, new, 1)
        print("patched: -[WinIOSBridge init] setenv MTL_DEBUG_LAYER=0")
    else:
        print("already patched: -[WinIOSBridge init]")

    # 2) fresh guard file name for this build generation (guard6: RLIMIT_NOFILE raise + guard
    #    settle on backgrounding; also clears the "tripped" left behind by the fd-exhausted run#8)
    if "gpu3d_guard6.txt" not in s:
        n = 0
        for oldname in ("gpu3d_guard5.txt", "gpu3d_guard4.txt", "gpu3d_guard3.txt", "gpu3d_guard.txt"):
            n += s.count(oldname)
            s = s.replace(oldname, "gpu3d_guard6.txt")
        assert n >= 2, f"expected >=2 guard refs, got {n}"
        print(f"renamed guard state file ({n} refs) -> gpu3d_guard6.txt")
    else:
        print("already renamed: guard state file (guard6)")
    bridge.write_text(s, encoding="utf-8")

    # 3) same env in Swift App.init (runs before any SwiftUI view / CAMetalLayer exists)
    app = root / "ios/Sources/WindowsiOSApp.swift"
    t = app.read_text(encoding="utf-8")
    if "MTL_DEBUG_LAYER" not in t:
        old_imp = "import SwiftUI\n"
        new_imp = "import SwiftUI\nimport Foundation\n"
        assert old_imp in t, "SwiftUI import anchor not found"
        t = t.replace(old_imp, new_imp, 1)
        old_app = "struct WindowsiOSApp: App {\n    @StateObject private var viewModel = VMViewModel()"
        new_app = (
            "struct WindowsiOSApp: App {\n"
            "    init() {\n"
            "        /* Metal validation layer OFF before anything touches Metal (see winios_bridge.m). */\n"
            "        setenv(\"MTL_DEBUG_LAYER\", \"0\", 1)\n"
            "        setenv(\"MTL_SHADER_VALIDATION\", \"0\", 1)\n"
            "    }\n"
            "    @StateObject private var viewModel = VMViewModel()"
        )
        assert old_app in t, "WindowsiOSApp anchor not found"
        t = t.replace(old_app, new_app, 1)
        app.write_text(t, encoding="utf-8")
        print("patched: WindowsiOSApp.init setenv MTL_DEBUG_LAYER=0")
    else:
        print("already patched: WindowsiOSApp.init")
    return 0


if __name__ == "__main__":
    sys.exit(patch(sys.argv[1] if len(sys.argv) > 1 else "."))