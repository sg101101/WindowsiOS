#!/usr/bin/env python3
"""Binary-patch dxmt-native (AppleVM 3D stack / DXMT) for iPadOS 16.6.1 Metal.

Two patches, both located through the Mach-O symbol table (no raw byte search):

1. FormatCapabilityInspector::Inspect  (run#6)
   mov w10, #0xefe -> mov w10, #0xe46   (stop advertising A8Unorm as colour/blend target)

2. MTLCompiledGraphicsPipelineImpl constructor (C2) -- PSO colour-attachment format fix (run#7)
   On iPadOS 16.6.1 Metal's always-on pipeline validation still aborts when a render
   pipeline descriptor names MTLPixelFormatA8Unorm for colour attachment 0 (run#5 log,
   winvm.prev.log:4170):
     "pixelFormat, for color render target(0), MTLPixelFormatA8Unorm is not color renderable."
     "Blending is enabled for render target 0; however, the pixelformat MTLPixelFormatA8Unorm
      for this render target is not blendable."
   DXMT forwards a D3D11 A8_UNORM render-target view's format straight into the MTL
   descriptor (RTV pixelFormat -> WMTPixelFormatA8Unorm = 1), so the capability patch (1)
   cannot help: the descriptor format never asks the capability inspector.

   In the constructor, when copying
       rtv_formats[i] = pDesc->ColorAttachmentFormats[i]
   substitute R8Unorm (10) for A8Unorm (1): same 8-bit single-channel target, which
   Metal 2 (Apple7/8, iOS 16) accepts as colour-renderable and blendable.  The masks
   computed from the format (IsUnorm8RenderTargetFormat etc.) are identical for both.

   Code (C2 at 0x504d0 in this dxmt-native build):
     0x505c0  ldr  w0, [x26, x22, lsl #2]
     0x505c4  str  w0, [x27, x22, lsl #2]      <-- replaced by  bl 0x13c3000
     0x505c8  bl   IsUnorm8RenderTargetFormat  (unchanged; sees the substituted value)
   Cave (zero tail of the __TEXT segment after __eh_frame, mapped r-x):
     cmp  w0, #1
     mov  w8, #10
     csel w0, w8, w0, eq
     str  w0, [x27, x22, lsl #2]
     ret

Idempotent.  Usage: python3 patch_dxmt.py <path/to/WindowsiOS.app>   (CI, after frameworks are copied)
"""
import pathlib
import struct
import sys

SYM = b"__ZN4dxmt25FormatCapabilityInspector7InspectEN3WMT6DeviceE"
OFF_FROM_FUNC = 0xD0
OLD_WORD = 0x5281DFCA  # mov w10, #0xefe   (ALL_CAP | TEXTURE_BUFFER_ALL_CAP)
NEW_WORD = 0x5281C8CA  # mov w10, #0xe46   (same minus Color/Blend/MSAA/Resolve)

CTOR_SYM = (b"__ZN4dxmt31MTLCompiledGraphicsPipelineImplC2EPNS_14MTLD3D11Device"
            b"EP26MTL_GRAPHICS_PIPELINE_DESC")
CTOR_STR_OFF = 0xF4    # `str w0, [x27, x22, lsl #2]` inside the rtv_formats copy loop
OLD_STR_WORD = 0xB8367B60
CAVE_ADDR = 0x13C3000  # zero tail of __TEXT (after __eh_frame which ends at 0x13c2478)
CAVE_WORDS = [
    0x7100041F,  # cmp  w0, #1
    0x52800148,  # mov  w8, #10        (WMTPixelFormatR8Unorm)
    0x1A800100,  # csel w0, w8, w0, eq   (eq -> w8=10, else w0)
    0xB8367B60,  # str  w0, [x27, x22, lsl #2]
    0xD65F03C0,  # ret
]


def _parse(data: bytes):
    magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, res = struct.unpack_from("<IiiIIIII", data, 0)
    assert magic == 0xFEEDFACF and cputype == 0x0100000C, "not an arm64 Mach-O"
    off = 32
    symtab = None
    text = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x2:
            symtab = struct.unpack_from("<IIII", data, off + 8)
        elif cmd == 0x19:
            name = bytes(data[off + 8:off + 24]).split(b"\0")[0]
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", data, off + 24)
            if name == b"__TEXT":
                text = (vmaddr, fileoff, vmsize)
        off += cmdsize
    assert symtab and text, "no symtab / __TEXT"
    symoff, nsyms, stroff, strsize = symtab
    strtab = bytes(data[stroff:stroff + strsize])
    syms = {}
    for i in range(nsyms):
        n_strx, n_type, n_sect, n_desc, n_value = struct.unpack_from("<IBBHQ", data, symoff + i * 16)
        if n_strx < strsize:
            end = strtab.find(b"\0", n_strx)
            nm = strtab[n_strx:end]
            syms.setdefault(nm, n_value)
    return text, syms


def patch_binary(path: pathlib.Path) -> bool:
    data = bytearray(path.read_bytes())
    text, syms = _parse(bytes(data))
    file_off = lambda addr: text[1] + (addr - text[0])

    changed = False

    # ---- 1) FormatCapabilityInspector::Inspect : A8Unorm capability bits ----
    func_addr = syms.get(SYM)
    assert func_addr is not None, "FormatCapabilityInspector::Inspect symbol not found"
    voff = file_off(func_addr + OFF_FROM_FUNC)
    cur, = struct.unpack_from("<I", data, voff)
    if cur == NEW_WORD:
        print(f"already patched: Inspect @ {hex(voff)} (mov w10,#0xe46)")
    else:
        assert cur == OLD_WORD, f"unexpected instruction at {hex(voff)}: {hex(cur)} (expected {hex(OLD_WORD)})"
        struct.pack_into("<I", data, voff, NEW_WORD)
        print(f"patched: Inspect {hex(func_addr)}+0x{OFF_FROM_FUNC:x} @ file {hex(voff)}: mov w10,#0xefe -> #0xe46")
        changed = True

    # ---- 2) MTLCompiledGraphicsPipelineImpl ctor : A8Unorm -> R8Unorm in rtv_formats ----
    ctor = syms.get(CTOR_SYM)
    assert ctor is not None, "MTLCompiledGraphicsPipelineImpl C2 symbol not found"
    str_addr = ctor + CTOR_STR_OFF
    assert str_addr == 0x505C4, f"ctor layout changed: expected str at 0x505c4, got {hex(str_addr)}"
    assert 0x13C2478 <= CAVE_ADDR and CAVE_ADDR + len(CAVE_WORDS) * 4 <= 0x13C4000, "cave outside __TEXT tail"
    voff_s = file_off(str_addr)
    cave_off = file_off(CAVE_ADDR)
    # does the cave already hold our trampoline?
    cave_now = [struct.unpack_from("<I", data, cave_off + 4 * i)[0] for i in range(len(CAVE_WORDS))]
    if cave_now == CAVE_WORDS:
        print(f"already patched: pipeline ctor trampoline at cave {hex(CAVE_ADDR)}")
    else:
        assert all(w == 0 for w in cave_now), f"cave {hex(CAVE_ADDR)} not zero: {cave_now}"
        cur, = struct.unpack_from("<I", data, voff_s)
        assert cur == OLD_STR_WORD, f"unexpected instruction at {hex(voff_s)}: {hex(cur)} (expected {hex(OLD_STR_WORD)})"
        bl_word = 0x94000000 | (((CAVE_ADDR - str_addr) >> 2) & 0x03FFFFFF)
        assert (CAVE_ADDR - str_addr) % 4 == 0
        for i, w in enumerate(CAVE_WORDS):
            struct.pack_into("<I", data, cave_off + 4 * i, w)
        struct.pack_into("<I", data, voff_s, bl_word)
        print(f"patched: ctor {hex(ctor)}+0x{CTOR_STR_OFF:x} @ file {hex(voff_s)}: "
              f"str w0,[x27,x22,lsl#2] -> bl {hex(CAVE_ADDR)} (cave @ file {hex(cave_off)})")
        changed = True

    if changed:
        path.write_bytes(data)
    return changed


def main(app_dir: str) -> int:
    app = pathlib.Path(app_dir)
    binp = app / "Frameworks" / "dxmt-native.framework" / "dxmt-native"
    if not binp.is_file():
        print("dxmt-native binary not found at", binp)
        return 1
    patch_binary(binp)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "."))