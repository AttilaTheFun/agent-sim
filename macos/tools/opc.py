import re, sys, bisect
meth = sorted((int(l.split()[0], 16), l.split(' ', 1)[1].strip()) for l in open('pv.meth'))
addrs = [a for a, _ in meth]
want = sys.argv[1]
lines = open('pv.dis').read().split('\n')
ins = []
for l in lines:
    m = re.match(r'\s*([0-9a-f]+):\s+(\S+)\s*(.*)', l)
    if m: ins.append((int(m.group(1), 16), m.group(2), m.group(3)))
iaddr = [a for a, _, _ in ins]
for k, (a, name) in enumerate(meth):
    if want not in name: continue
    end = addrs[k + 1] if k + 1 < len(addrs) else a + 0x400
    i = bisect.bisect_left(iaddr, a); out = []
    w2 = w3 = None
    while i < len(ins) and ins[i][0] < end:
        _, op, args = ins[i]
        m = re.match(r'w([23]), #(0x[0-9a-f]+|\d+)', args)
        if op == 'mov' and m:
            v = int(m.group(2), 0)
            if m.group(1) == '2': w2 = v
            else: w3 = v
        if op == 'bl' and w3 is not None:
            out.append('op 0x%x size %s' % (w3, w2)); w2 = w3 = None
        i += 1
    print('%-95s %s' % (name[:95], '; '.join(out)))
