#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""向 thin arm64 Mach-O 可执行文件追加一条 LC_LOAD_DYLIB 加载命令。

用法: python3 inject_dylib.py <binary> <dylib_path>
例:   python3 inject_dylib.py Payload/leapmotor.app/leapmotor @executable_path/Frameworks/libxiaolingcfg.dylib
"""
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0xC
CPU_ARM64 = 0x0100000C


def align8(x):
    return (x + 7) & ~7


def inject(path, dylib_path):
    with open(path, "rb") as f:
        d = bytearray(f.read())

    magic = struct.unpack_from("<I", d, 0)[0]
    if magic != MH_MAGIC_64:
        raise SystemExit("只支持 thin 64-bit Mach-O (magic=%#x)" % magic)
    cpu = struct.unpack_from("<i", d, 4)[0]
    if cpu != CPU_ARM64:
        raise SystemExit("只支持 arm64 (cputype=%#x)" % cpu)

    ncmds, sizeofcmds = struct.unpack_from("<II", d, 16)
    cmds_start, cmds_end = 32, 32 + sizeofcmds

    # 检查是否已存在同名 dylib
    off = cmds_start
    min_sect_off = None
    for _ in range(ncmds):
        cmd, csz = struct.unpack_from("<II", d, off)
        if cmd == LC_LOAD_DYLIB:
            name_off = struct.unpack_from("<I", d, off + 8)[0]
            end = d.index(b"\0", off + name_off)
            name = d[off + name_off:end].decode("utf-8", "replace")
            if name == dylib_path:
                print("已存在 LC_LOAD_DYLIB:", name)
                return
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", d, off + 64)[0]
            so = off + 72
            for _j in range(nsects):
                sname = d[so:so + 16].split(b"\0")[0].decode("latin1")
                seg = d[so + 16:so + 32].split(b"\0")[0].decode("latin1")
                sect_off, sect_sz = struct.unpack_from("<II", d, so + 48)
                if sect_off and seg == "__TEXT" and sect_sz:
                    if min_sect_off is None or sect_off < min_sect_off:
                        min_sect_off = sect_off
                so += 80
        off += csz
    if off != cmds_end:
        raise SystemExit("load commands 解析长度不一致: %#x vs %#x" % (off, cmds_end))

    # 新命令
    name_b = dylib_path.encode("utf-8") + b"\0"
    cmdsize = align8(24 + len(name_b))
    new_cmd = bytearray(cmdsize)
    struct.pack_into("<II", new_cmd, 0, LC_LOAD_DYLIB, cmdsize)
    # dylib.name.offset = 24, timestamp = 2, current_version = 1.0.0, compatibility_version = 1.0.0
    struct.pack_into("<IIII", new_cmd, 8, 24, 2, 0x00010000, 0x00010000)
    new_cmd[24:24 + len(name_b)] = name_b

    new_off = align8(cmds_end)
    limit = min_sect_off if min_sect_off else len(d)
    if new_off + cmdsize > limit:
        raise SystemExit("头部空闲空间不足: 需要到 %#x, 上限 %#x" % (new_off + cmdsize, limit))
    if any(d[new_off:new_off + cmdsize]):
        raise SystemExit("头部空隙不是全零, 拒绝覆盖")

    d[new_off:new_off + cmdsize] = new_cmd
    struct.pack_into("<II", d, 16, ncmds + 1, (new_off + cmdsize) - cmds_start)

    with open(path, "wb") as f:
        f.write(d)
    print("已注入 LC_LOAD_DYLIB: %s (ncmds %d -> %d, sizeofcmds %d -> %d)" % (
        dylib_path, ncmds, ncmds + 1, sizeofcmds, (new_off + cmdsize) - cmds_start))


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("用法: inject_dylib.py <binary> <dylib_path>")
    inject(sys.argv[1], sys.argv[2])
