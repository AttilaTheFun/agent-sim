import sys, struct
# ObjC methods of a thin arm64(e) Mach-O with their implementations' addresses: "<address> -[Class selector]"
d = open(sys.argv[1], 'rb').read()
ncmds = struct.unpack_from('<I', d, 16)[0]
off = 32; sects = {}; segs = []
for _ in range(ncmds):
    cmd, size = struct.unpack_from('<II', d, off)
    if cmd == 0x19:
        vmaddr, vmsize, fileoff, filesize = struct.unpack_from('<QQQQ', d, off+24)
        segs.append((vmaddr, vmsize, fileoff))
        for i in range(struct.unpack_from('<I', d, off+64)[0]):
            so = off + 72 + i*80
            sects[d[so:so+16].rstrip(b'\0').decode()] = struct.unpack_from('<QQI', d, so+32)
    off += size
def fo(a):
    for v, s, f in segs:
        if v <= a < v + s: return a - v + f
    raise KeyError(hex(a))
def ptr(a):
    v = struct.unpack_from('<Q', d, fo(a))[0]
    # chained fixups: an auth or plain rebase holds the target in its low bits
    return v & 0xffffffff if (v >> 63) else v & 0x7ffffffffff
def cstr(a):
    o = fo(a); e = d.index(b'\0', o); return d[o:e].decode('latin1')
def methods(ml, cls, sign):
    if not ml: return
    entsize, count = struct.unpack_from('<II', d, fo(ml))
    rel = entsize & 0x80000000
    for i in range(count):
        e = ml + 8 + i * (entsize & 0xffff)
        if rel:
            n, t, imp = struct.unpack_from('<iii', d, fo(e))
            sel = cstr(ptr(e + n)); imp = e + 8 + imp
        else:
            sel = cstr(ptr(e)); imp = ptr(e + 16)
        print('%x %s[%s %s]' % (imp, sign, cls, sel))
addr, size, _ = sects['__objc_classlist']
for i in range(0, size, 8):
    c = ptr(addr + i)
    for sign, cc in (('-', c), ('+', ptr(c))):
        ro = ptr(cc + 32) & ~7
        name = cstr(ptr(ro + 24))
        methods(ptr(ro + 32), name, sign)
