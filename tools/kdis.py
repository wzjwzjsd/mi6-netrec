#!/usr/bin/env python3
"""kd.py - arm64 Image raw-binary helpers (no capstone needed).

Subcommands:
  sym  <pattern>          grep kallsyms
  xref <target-sym>       scan BL instructions whose target == symbol address
  wrap <out.elf>          wrap raw Image into minimal ELF64 so llvm-objdump -d works
  dis  <sym> [n]          disassemble function starting at symbol (uses llvm-objdump)
"""
import sys, re, struct, subprocess, os

IMG = os.path.expanduser(os.environ.get('MI6_IMAGE', '~/mi6/Image'))
KALL = os.path.expanduser(os.environ.get('MI6_KALLSYMS', '~/mi6/Image.kallsyms'))
BASE = 0xffffff8008080000


def load_syms():
    syms = []
    for line in open(KALL, errors='replace'):
        p = line.split()
        if len(p) >= 3:
            try:
                a = int(p[0], 16)
            except ValueError:
                continue
            syms.append((a, p[2], p[1]))
    syms.sort()
    return syms


def sym_for(syms, addr):
    lo, hi = 0, len(syms) - 1
    best = None
    while lo <= hi:
        mid = (lo + hi) // 2
        if syms[mid][0] <= addr:
            best = syms[mid]
            lo = mid + 1
        else:
            hi = mid - 1
    return best


def bl_targets(data):
    """yield (vaddr_insn, target) for BL/BLX instructions (opcode 0b100101 / 0b100001? )"""
    n = len(data) // 4
    w = struct.unpack('<%dI' % n, data[:n * 4])
    for i, ins in enumerate(w):
        if (ins & 0xFC000000) == 0x94000000:  # BL
            imm = ins & 0x03FFFFFF
            if imm & 0x02000000:
                imm -= 0x04000000
            va = BASE + i * 4
            yield va, (va + imm * 4) & 0xFFFFFFFFFFFFFFFF


def cmd_sym(pat):
    syms = load_syms()
    for a, name, t in syms:
        if pat in name:
            print('0x%016x %s %s' % (a, t, name))


def cmd_xref(target):
    syms = load_syms()
    taddr = None
    for a, name, t in syms:
        if name == target:
            taddr = a
            break
    if taddr is None:
        for a, name, t in syms:
            if target in name:
                taddr = a
                print('# using %s 0x%x' % (name, a))
                break
    if taddr is None:
        print('symbol not found')
        return
    data = open(IMG, 'rb').read()
    hits = 0
    for va, tgt in bl_targets(data):
        if tgt == taddr:
            s = sym_for(syms, va)
            print('0x%016x  (file off 0x%x)  in %s  [sym+0x%x]' % (va, va - BASE, s[1], va - s[0]))
            hits += 1
    print('# %d direct BL hits for %s @ 0x%x' % (hits, target, taddr))


def build_elf(data, text_off, text_addr, path):
    # ELF64 little endian, 1 PT_LOAD + 2 sections (.text, .shstrtab)
    ehsize, phentsize, shentsize = 64, 56, 64
    phoff = ehsize
    shstr = b'\x00.text\x00.shstrtab\x00'
    shstr_off = ehsize + phentsize  # after headers
    text_file_off = shstr_off + len(shstr)
    # pad to 8
    pad = (8 - (text_file_off % 8)) % 8
    text_file_off += pad
    shoff = text_file_off + len(data)
    shoff += (8 - shoff % 8) % 8
    total = shoff + shentsize * 3

    e_ident = b'\x7fELF' + bytes([2, 1, 1, 0]) + b'\x00' * 8
    ehdr = e_ident + struct.pack('<HHIQQQIHHHHHH',
                                 2, 183, 1, text_addr, phoff, shoff, 0,
                                 ehsize, phentsize, 1, shentsize, 3, 2)
    phdr = struct.pack('<IIQQQQQQ', 1, 5, text_file_off, text_addr, text_addr,
                       len(data), len(data), 0x1000)
    sh_null = b'\x00' * shentsize
    sh_text = struct.pack('<IIQQQQIIQQ', 1, 1, 6, text_addr, text_file_off,
                          len(data), 0, 0, 4, 0)
    sh_shstr = struct.pack('<IIQQQQIIQQ', 7, 3, 0, 0, shstr_off, len(shstr),
                           0, 0, 1, 0)
    buf = bytearray(total)
    buf[0:len(ehdr)] = ehdr
    buf[phoff:phoff + len(phdr)] = phdr
    buf[shstr_off:shstr_off + len(shstr)] = shstr
    buf[text_file_off:text_file_off + len(data)] = data
    buf[shoff:shoff + shentsize] = sh_null
    buf[shoff + shentsize:shoff + 2 * shentsize] = sh_text
    buf[shoff + 2 * shentsize:shoff + 3 * shentsize] = sh_shstr
    open(path, 'wb').write(buf)


def cmd_wrap(out):
    data = open(IMG, 'rb').read()
    build_elf(data, 0, BASE, out)
    print('wrote %s (%d bytes)' % (out, os.path.getsize(out)))


def cmd_dis(sym, n='120'):
    syms = load_syms()
    addr = None
    for a, name, t in syms:
        if name == sym:
            addr = a
            break
    if addr is None:
        for a, name, t in syms:
            if sym in name:
                addr = a
                print('# using %s 0x%x' % (name, a))
                break
    if addr is None:
        print('not found')
        return
    nxt = None
    for a, name, t in syms:
        if a > addr:
            nxt = a
            break
    end = min(addr + int(n) * 4, nxt if nxt else addr + 0x2000)
    elf = '/tmp/kimg.elf'
    if not os.path.exists(elf) or os.path.getmtime(elf) < os.path.getmtime(IMG):
        cmd_wrap(elf)
    out = subprocess.run(['llvm-objdump', '-d', '--triple=aarch64', '--no-show-raw-insn',
                          '--start-address=0x%x' % addr, '--stop-address=0x%x' % end, elf],
                         capture_output=True, text=True)
    print(out.stdout)
    if out.stderr.strip():
        print(out.stderr[:2000], file=sys.stderr)


def cmd_str(addr):
    import struct as _s
    a = int(addr, 0)
    off = a - BASE
    data = open(IMG, 'rb').read()
    if off < 0 or off >= len(data):
        print('addr outside image (off=0x%x len=0x%x)' % (off, len(data)))
        return
    seg = data[off:off+400]
    z = seg.find(b'\x00')
    print(repr(seg[:z if z >= 0 else 400]))


def cmd_near(addr):
    syms = load_syms()
    a = int(addr, 0)
    s = sym_for(syms, a)
    print('0x%x is in %s +0x%x (sym 0x%x)' % (a, s[1], a - s[0], s[0]))


def cmd_calls(sym, n='200'):
    """list BL targets inside a function range"""
    syms = load_syms()
    addr = None
    for a, name, t in syms:
        if name == sym:
            addr = a
            break
    if addr is None:
        print('not found'); return
    nxt = None
    for a, name, t in syms:
        if a > addr:
            nxt = a; break
    end = nxt if nxt else addr + 0x2000
    data = open(IMG, 'rb').read()
    for va, tgt in bl_targets(data):
        if addr <= va < end:
            s = sym_for(syms, tgt)
            print('0x%x: bl 0x%x %s+0x%x' % (va, tgt, s[1], tgt - s[0]))


if __name__ == '__main__':
    c = sys.argv[1]
    if c == 'sym':
        cmd_sym(sys.argv[2])
    elif c == 'xref':
        cmd_xref(sys.argv[2])
    elif c == 'wrap':
        cmd_wrap(sys.argv[2])
    elif c == 'dis':
        cmd_dis(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else '120')
    elif c == 'str':
        cmd_str(sys.argv[2])
    elif c == 'near':
        cmd_near(sys.argv[2])
    elif c == 'calls':
        cmd_calls(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else '200')

