#!/usr/bin/env python3
"""Binary-patch dxmt-native (AppleVM 3D stack / DXMT) for iPadOS 16.6.1 Metal.

Three patches, all located through the Mach-O symbol table (no raw byte search):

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

3. ClearRenderTargetContext::begin(Rc<Texture>, TextureViewKey)  (run#12 / v12)
   ClearView(rect) on a D3D11 A8_UNORM render target still aborted on v11 (both
   13:51:02 and 13:59:56 crash reports):
     dxmt::ClearRenderTargetContext::begin
       -> device_.newRenderPipelineState(pipeline_info, err)      (begin+0x28c)
       -> validateWithDevice:4170: failed assertion `Render Pipeline Descriptor Validation
          pixelFormat, for color render target(0), MTLPixelFormatA8Unorm is not color renderable.`
   begin() reads `format = texture->pixelFormat(view)` and copies that straight into
   pipeline_info.colors[0].pixel_format AND binds the same view as the pass colour
   attachment.  Patch (2) does not cover this path (different code).

   Fix at begin+0x6c (0xf763c: `stur w0, [x29, #-0x74]` right after the format load):
     if format == A8Unorm:
         view   = texture->checkViewUseFormat(view, R8Unorm)   // R8Unorm MTL texture view
         format = R8Unorm                                      // of the same A8Unorm storage
   (same trick DXMT itself uses for GenerateMips: "mipmap generation of a8unorm is
   borked, so use a r8unorm view").  The PSO is then built for R8Unorm and the colour
   attachment is the R8Unorm view, so Metal validation passes and the data lands in
   the single 8-bit channel that an A8_UNORM sample reads back.

   Trampoline at 0xf763c -> cave 0x13c3100:
     stur w0, [x29, #-0x74]          ; original instruction
     cmp  w0, #1
     b.ne done
     mov  x0, x22                    ; texture*
     mov  x1, x21                    ; TextureViewKey
     mov  w2, #10                    ; WMTPixelFormatR8Unorm
     bl   Texture::checkViewUseFormat
     mov  x21, x0                    ; view = returned R8Unorm array-able view key
     mov  w0, #10
     stur w0, [x29, #-0x74]
   done:
     b    0xf7640                    ; back into begin(), format now in w0 / stack slot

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

# ---- patch 3: ClearRenderTargetContext::begin, A8Unorm clear PSO (v12) ----
BEGIN_SYM = b"__ZN4dxmt24ClearRenderTargetContext5beginENS_2RcINS_7TextureEEENS_14TextureViewKeyE"
CVF_SYM = b"__ZN4dxmt7Texture18checkViewUseFormatENS_14TextureViewKeyE14WMTPixelFormat"
BEGIN_SITE_OFF = 0x6C          # 0xf75d0 + 0x6c = 0xf763c
ORIG_SITE_WORD = 0xB818C3A0    # stur w0, [x29, #-0x74]
CAVE3_ADDR = 0x13C3100         # second half of the __TEXT tail (first cave ends 0x13c3014)
A8UNORM = 1
R8UNORM = 10


def _b(pc, target):
    off = (target - pc) >> 2
    assert -0x2000000 <= off < 0x2000000 and (target - pc) % 4 == 0
    return 0x14000000 | (off & 0x03FFFFFF)


def _bl(pc, target):
    off = (target - pc) >> 2
    assert -0x2000000 <= off < 0x2000000 and (target - pc) % 4 == 0
    return 0x94000000 | (off & 0x03FFFFFF)


def _bcond(pc, target, cond):
    off = (target - pc) >> 2
    assert -0x40000 <= off < 0x40000 and (target - pc) % 4 == 0
    return 0x54000000 | ((off & 0x7FFFF) << 5) | cond


def cave3_words(begin_addr, cvf_addr, site_addr):
    c = CAVE3_ADDR
    return [
        0xB818C3A0,                       # c+0x00 stur w0, [x29, #-0x74]   (original insn)
        0x7100041F,                       # c+0x04 cmp  w0, #1
        _bcond(c + 0x08, c + 0x28, 1),    # c+0x08 b.ne c+0x28 (done)
        0xAA1603E0,                       # c+0x0c mov  x0, x22   (texture*)
        0xAA1503E1,                       # c+0x10 mov  x1, x21   (view key)
        0x52800142,                       # c+0x14 mov  w2, #10   (WMTPixelFormatR8Unorm)
        _bl(c + 0x18, cvf_addr),          # c+0x18 bl   checkViewUseFormat
        0xAA0003F5,                       # c+0x1c mov  x21, x0   (view = r8 view)
        0x52800140,                       # c+0x20 mov  w0, #10   (format = R8Unorm)
        0xB818C3A0,                       # c+0x24 stur w0, [x29, #-0x74]
        _b(c + 0x28, site_addr + 4),      # c+0x28 b    begin+0x70 (0xf7640)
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

    # ---- 3) ClearRenderTargetContext::begin : A8Unorm clear PSO -> R8Unorm view + format ----
    begin_addr = syms.get(BEGIN_SYM)
    assert begin_addr is not None, "ClearRenderTargetContext::begin symbol not found"
    assert begin_addr == 0xF75D0, f"begin moved: {hex(begin_addr)}"
    cvf_addr = syms.get(CVF_SYM)
    assert cvf_addr is not None, "Texture::checkViewUseFormat symbol not found"
    site_addr = begin_addr + BEGIN_SITE_OFF
    assert site_addr == 0xF763C, f"begin layout changed: site {hex(site_addr)}"
    words = cave3_words(begin_addr, cvf_addr, site_addr)
    bl_site = _bl(site_addr, CAVE3_ADDR)
    voff_3 = file_off(site_addr)
    cave3_off = file_off(CAVE3_ADDR)
    assert 0x13C3014 <= CAVE3_ADDR and CAVE3_ADDR + len(words) * 4 <= 0x13C4000, "cave3 outside __TEXT tail"
    cur3, = struct.unpack_from("<I", data, voff_3)
    cave3_now = [struct.unpack_from("<I", data, cave3_off + 4 * i)[0] for i in range(len(words))]
    if cur3 == bl_site and cave3_now == words:
        print(f"already patched: ClearRenderTargetContext::begin trampoline at cave {hex(CAVE3_ADDR)}")
    else:
        assert cur3 == ORIG_SITE_WORD, f"unexpected instruction at begin+0x6c ({hex(voff_3)}): {hex(cur3)}"
        assert all(w == 0 for w in cave3_now), f"cave3 {hex(CAVE3_ADDR)} not zero: {cave3_now}"
        for i, w in enumerate(words):
            struct.pack_into("<I", data, cave3_off + 4 * i, w)
        struct.pack_into("<I", data, voff_3, bl_site)
        print(f"patched: begin {hex(site_addr)} @ file {hex(voff_3)}: stur -> bl {hex(CAVE3_ADDR)} "
              f"(cave3 @ file {hex(cave3_off)}, {len(words)} words)")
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