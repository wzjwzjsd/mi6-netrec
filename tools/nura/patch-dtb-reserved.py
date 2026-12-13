#!/usr/bin/env python3
"""Patch the sagit DTB reserved-memory layout to the Xiaomi downstream values.

The upstream msm8998.dtsi reserved-memory defaults are MTP addresses; the
Xiaomi-signed modem/ADSP/venus/... firmware uses the addresses hard-coded in
the downstream device tree (degdag's 5.15 sagit dtsi).  Loading MPSS at the
wrong physical address makes the Q6 boot but never signal "ready"
(qcom-q6v5-mss: start timed out).

This tool edits the prebuilt DT B in place (same-size reg values + node unit
address strings), then re-parses it to verify.

usage: patch-dtb-reserved.py <in.dtb> <out.dtb>
"""
import struct, sys

OLD2NEW = [
    # (old_base, new_base, new_size or None)
    (0x8b200000, 0x8b200000, 0x1e00000),  # adsp_mem: grown by 4 MiB
    (0x8cc00000, 0x8d000000, 0x7000000),  # mpss_mem
    (0x93c00000, 0x94000000, None),       # venus_mem
    (0x94100000, 0x94500000, None),       # mba_mem
    (0x94300000, 0x94700000, None),       # slpi_mem
    (0x95200000, 0x95600000, None),       # ipa_fw_mem
    (0x95210000, 0x95610000, None),       # ipa_gsi_mem
    (0x95600000, 0x95615000, None),       # gpu_mem
    (0x95700000, 0x95715000, None),       # wlan_msa_mem
]

FDT_MAGIC = 0xd00dfeed
FDT_BEGIN_NODE, FDT_END_NODE, FDT_PROP, FDT_NOP, FDT_END = 1, 2, 3, 4, 9


class Fdt:
    def __init__(self, data):
        self.data = bytearray(data)
        (self.magic, self.totalsize, self.off_struct, self.off_strings,
         self.off_rsvmap, self.version, self.last_comp, self.boot_cpuid,
         self.size_strings, self.size_struct) = struct.unpack('>10I', self.data[:40])
        assert self.magic == FDT_MAGIC, 'not a DTB'
        self.props = []   # (path, name, value_start, value_len)
        self.nodes = []   # (path, begin_off, name_off, name_len)
        self._parse()

    def _cstr(self, off, limit=None):
        end = self.data.index(b'\x00', off)
        return bytes(self.data[off:end]).decode('utf-8', 'replace')

    def _parse(self):
        pos = self.off_struct
        path = []
        while True:
            tok = struct.unpack('>I', self.data[pos:pos + 4])[0]; pos += 4
            if tok == FDT_BEGIN_NODE:
                name = self._cstr(pos)
                name_len = len(name) + 1
                full = '/' + '/'.join([p for p in path + [name] if p])
                self.nodes.append((full, pos, name, name_len))
                path.append(name)
                pos += name_len
                pos = (pos + 3) & ~3
            elif tok == FDT_END_NODE:
                if path: path.pop()
                if not path: break
            elif tok == FDT_PROP:
                plen, nameoff = struct.unpack('>II', self.data[pos:pos + 8]); pos += 8
                pname = self._cstr(self.off_strings + nameoff)
                self.props.append(('/' + '/'.join([p for p in path if p]), pname, pos, plen))
                pos += plen
                pos = (pos + 3) & ~3
            elif tok == FDT_NOP:
                continue
            else:
                raise SystemExit('bad fdt token %d at %d' % (tok, pos))

    def get_reg(self, path):
        for p, n, off, ln in self.props:
            if p == path and n == 'reg':
                return off, ln
        return None

    def patch(self):
        changed = []
        # #address-cells/#size-cells of /reserved-memory
        ac = sc = 2
        for p, n, off, ln in self.props:
            if p == '/reserved-memory' and n == '#address-cells': ac = struct.unpack('>I', self.data[off:off+4])[0]
            if p == '/reserved-memory' and n == '#size-cells': sc = struct.unpack('>I', self.data[off:off+4])[0]
        for path, boff, name, nlen in list(self.nodes):
            if not path.startswith('/reserved-memory/memory@'):
                continue
            r = self.get_reg(path)
            if not r:
                continue
            off, ln = r
            cells = ln // 4
            if cells != ac + sc:
                continue
            vals = list(struct.unpack('>%dI' % cells, self.data[off:off + ln]))
            old_base = (vals[0] << 32) | vals[1] if ac == 2 else vals[0]
            old_size = (vals[2] << 32) | vals[3] if sc == 2 else vals[2]
            for ob, nb, ns in OLD2NEW:
                if old_base != ob:
                    continue
                new = list(vals)
                if ac == 2:
                    new[0], new[1] = nb >> 32, nb & 0xffffffff
                else:
                    new[0] = nb
                if ns is not None:
                    if sc == 2:
                        new[2], new[3] = ns >> 32, ns & 0xffffffff
                    else:
                        new[2] = ns
                self.data[off:off + ln] = struct.pack('>%dI' % cells, *new)
                # rename the node unit address (same length strings)
                new_name = 'memory@%08x' % nb
                if len(new_name) == len(name):
                    nb_off = boff
                    self.data[nb_off:nb_off + len(new_name)] = new_name.encode()
                changed.append((old_base, old_size, nb, ns if ns is not None else old_size, path))
                break
        return changed


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    src, dst = sys.argv[1], sys.argv[2]
    f = Fdt(open(src, 'rb').read())
    changed = f.patch()
    open(dst, 'wb').write(f.data)
    g = Fdt(open(dst, 'rb').read())  # verify re-parse
    print('patched %d reserved-memory regions:' % len(changed))
    for ob, os_, nb, ns, path in changed:
        print('  %-40s 0x%08x+0x%x -> 0x%08x+0x%x' % (path, ob, os_, nb, ns))
    # verify all regions non-overlapping at the new layout
    regs = []
    for path, boff, name, nlen in g.nodes:
        if not path.startswith('/reserved-memory/memory@'):
            continue
        r = g.get_reg(path)
        if not r:
            continue
        off, ln = r
        cells = ln // 4
        vals = struct.unpack('>%dI' % cells, g.data[off:off + ln])
        base = (vals[0] << 32) | vals[1]; size = (vals[2] << 32) | vals[3]
        regs.append((base, size, path))
    regs.sort()
    for i in range(1, len(regs)):
        if regs[i - 1][0] + regs[i - 1][1] > regs[i][0]:
            raise SystemExit('OVERLAP: %s and %s' % (regs[i - 1][2], regs[i][2]))
    print('ok: %d reserved regions, no overlap' % len(regs))


if __name__ == '__main__':
    main()
