import sys, struct, re
# for a thin arm64(e) Mach-O: the objc stub of a selector and the functions that call it
path, sel, dis = sys.argv[1], sys.argv[2].encode(), sys.argv[3]
d = open(path, 'rb').read()
ncmds = struct.unpack_from('<I', d, 16)[0]
off = 32; segs = []
for _ in range(ncmds):
    cmd, size = struct.unpack_from('<II', d, off)
    if cmd == 0x19:
        name = d[off+8:off+24].rstrip(b'\0').decode()
        vmaddr, vmsize, fileoff, filesize = struct.unpack_from('<QQQQ', d, off+24)
        nsects = struct.unpack_from('<I', d, off+64)[0]
        for i in range(nsects):
            so = off + 72 + i*80
            sn = d[so:so+16].rstrip(b'\0').decode()
            addr, sz, fo = struct.unpack_from('<QQI', d, so+32)
            segs.append((sn, addr, sz, fo))
    off += size
def sect(n): return [s for s in segs if s[0] == n][0]
i = d.find(b'\0' + sel + b'\0') + 1
ms = sect('__objc_methname'); straddr = ms[1] + (i - ms[3])
sr = sect('__objc_selrefs'); ref = None
for k in range(0, sr[2], 8):
    v = struct.unpack_from('<Q', d, sr[3] + k)[0]
    if (v & 0xffffffffff) == straddr or (v & 0xffffffff) == (straddr & 0xffffffff):
        ref = sr[1] + k
print('string', hex(straddr), 'selref', hex(ref) if ref else None)
lines = open(dis).read().split('\n')
page, lo = ref & ~0xfff, ref & 0xfff
stub = None
for n, l in enumerate(lines):
    if 'adrp\tx1, ' + hex(page) in l and n + 1 < len(lines) and ('#' + hex(lo) + ']') in lines[n+1]:
        stub = int(l.split(':')[0], 16); break
print('stub', hex(stub) if stub else None)
if stub:
    for n, l in enumerate(lines):
        if re.search(r'\tbl?\t' + hex(stub) + r'\b', l):
            k = n
            while k > 0 and 'pacibsp' not in lines[k]: k -= 1
            print('called at', l.split(':')[0].strip(), 'in the function at', lines[k].split(':')[0].strip())
