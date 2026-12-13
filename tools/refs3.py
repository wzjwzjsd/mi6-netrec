import struct, sys, os
BASE = 0xffffff8008080000
data = open(os.path.expanduser('~/mi6/Image'), 'rb').read()
syms = []
for line in open(os.path.expanduser('~/mi6/Image.kallsyms'), errors='replace'):
    p = line.split()
    if len(p) >= 3:
        try:
            a = int(p[0], 16)
        except ValueError:
            continue
        syms.append((a, p[2]))
syms.sort()


def near(a):
    lo, hi = 0, len(syms) - 1
    best = None
    while lo <= hi:
        m = (lo + hi) // 2
        if syms[m][0] <= a:
            best = syms[m]
            lo = m + 1
        else:
            hi = m - 1
    return best


n = len(data) // 4
W = struct.unpack('<%dI' % n, data[:n * 4])
targets = {int(x, 0): nm for x, nm in (a.split('=') for a in sys.argv[1:])}
print('# insns %d targets %r' % (n, targets), file=sys.stderr)

for i, w in enumerate(W):
    if (w & 0x9F000000) != 0x90000000:
        continue
    rd = w & 0x1f
    immlo = (w >> 29) & 3
    immhi = (w >> 5) & 0x7ffff
    imm = (immhi << 2) | immlo
    if imm & (1 << 20):
        imm -= (1 << 21)
    va = BASE + i * 4
    cur = (va & ~0xFFF) + (imm << 12)
    reg = rd
    hit = cur if cur in targets else None
    for j in range(1, 13):
        if i + j >= n:
            break
        w2 = W[i + j]
        if (w2 & 0x9F000000) == 0x90000000 and (w2 & 0x1f) == reg:
            break  # reg redefined
        if (w2 & 0x7F800000) == 0x11000000 and (w2 & 0x1f) == reg:
            imm12 = (w2 >> 10) & 0xfff
            if ((w2 >> 22) & 3) == 1:
                imm12 <<= 12
            cur += imm12
        elif (w2 & 0x7F800000) == 0x51000000 and (w2 & 0x1f) == reg:
            cur -= (w2 >> 10) & 0xfff
        else:
            continue
        if cur in targets:
            hit = cur
            break
    if hit is not None:
        s = near(va)
        print('0x%x %s+0x%x -> 0x%x %s' % (va, s[1] if s else '?', va - s[0] if s else 0, hit, targets[hit]))
