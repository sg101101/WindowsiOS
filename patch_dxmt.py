#!/usr/bin/env python3
"""Binary-patch dxmt-native (UTM v5.0.8 / utmapp/dxmt 66e27f3) so DXGI_FORMAT_A8_UNORM
is no longer advertised as a colour render target.

Why: on iPadOS 16.6.1 (Apple M2) Metal's always-on pipeline descriptor validation
aborts the app when DXMT builds a render pipeline whose colour attachment 0 is
MTLPixelFormatA8Unorm ("MTLPixelFormatA8Unorm is not color renderable / not
blendable").  MTL_DEBUG_LAYER=0 does not turn this validation off (verified: the
crash report of the env-var build still shows validateWithDevice ->
MTLReportFailure -> abort).  DXMT's FormatCapabilityInspector::Inspect
(src/dxmt/dxmt_format.cpp, Apple7 branch) marks A8Unorm with
ALL_CAP | TEXTURE_BUFFER_ALL_CAP = 0xefe; it is the first record inserted
(key = WMTPixelFormatA8Unorm = 1).  Clearing Color(0x08), Blend(0x10),
MSAA(0x20), Resolve(0x80) leaves 0xe46, so CheckFormatSupport(DXGI_FORMAT_A8_UNORM)
no longer reports D3D11_FORMAT_SUPPORT_RENDER_TARGET / BLENDABLE /
MULTISAMPLE_RENDERTARGET / MULTISAMPLE_RESOLVE and clients (DWM / Direct2D ...)
stop creating A8 render targets.

Patch: ARM64 instruction `mov w10, #0xefe` at Inspect+0xd0 -> `mov w10, #0xe46`.
The address is resolved from the Mach-O symbol table (not a raw byte search).

Usage: python3 patch_dxmt.py <path/to/WindowsiOS.app>   (CI, after frameworks are copied)
Idempotent.
"""
import pathlib
import struct
import sys

SYM = b"__ZN4dxmt25FormatCapabilityInspector7InspectEN3WMT6DeviceE"
OFF_FROM_FUNC = 0xD0
OLD_WORD = 0x5281DFCA  # mov w10, #0xefe   (ALL_CAP | TEXTURE_BUFFER_ALL_CAP)
NEW_WORD = 0x5281C8CA  # mov w10, #0xe46   (same minus Color/Blend/MSAA/Resolve)


def patch_binary(path: pathlib.Path) -> bool:
    data = bytearray(path.read_bytes())
    magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, res = struct.unpack_from("<IiiIIIII", data, 0)
    assert magic == 0xFEEDFACF and cputype == 0x0100000C, f"not an arm64 Mach-O: {path}"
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
                text = (vmaddr, fileoff)
        off += cmdsize
    assert symtab and text, "no symtab / __TEXT"
    symoff, nsyms, stroff, strsize = symtab
    strtab = bytes(data[stroff:stroff + strsize])
    func_addr = None
    for i in range(nsyms):
        n_strx, n_type, n_sect, n_desc, n_value = struct.unpack_from("<IBBHQ", data, symoff + i * 16)
        if n_strx < strsize and strtab[n_strx:n_strx + len(SYM)] == SYM and strtab[n_strx + len(SYM):n_strx + len(SYM) + 1] == b"\0":
            func_addr = n_value
            break
    assert func_addr is not None, "FormatCapabilityInspector::Inspect symbol not found"
    voff = text[1] + (func_addr - text[0]) + OFF_FROM_FUNC
    cur, = struct.unpack_from("<I", data, voff)
    if cur == NEW_WORD:
        print(f"already patched at {hex(voff)} (Inspect {hex(func_addr)}+0x{OFF_FROM_FUNC:x})")
        return False
    assert cur == OLD_WORD, f"unexpected instruction at {hex(voff)}: {hex(cur)} (expected {hex(OLD_WORD)})"
    struct.pack_into("<I", data, voff, NEW_WORD)
    path.write_bytes(data)
    print(f"patched {path.name}: Inspect {hex(func_addr)}+0x{OFF_FROM_FUNC:x} @ file {hex(voff)}: mov w10,#0xefe -> mov w10,#0xe46")
    return True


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