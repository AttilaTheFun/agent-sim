# The commands of the paravirtual GPU's command stream, read out of Apple's Metal plugin for it: every Metal call
# its encoders serialize asks for room with [getCommandBytesRetry:<size> forCommand:<command>] and writes its
# arguments there. From a disassembly of the plugin's arm64e part with ObjC names:
#   llvm-lipo -thin arm64e <root>/System/Library/Extensions/AppleParavirtGPUMetalIOGPUFamily.bundle/Contents/MacOS/AppleParavirtGPUMetalIOGPUFamily -output pv.arm64e
#   ipsw macho disass pv.arm64e > pv.full.dis
#   python3 ops.py pv.full.dis
# prints, for each call: the command's number, its size in bytes ("?" when it varies) and the method that writes it.
# (The plugin stays Apple's: only what was learnt, the numbers, goes into the code that reads the stream.)
import re, sys

lines = open(sys.argv[1]).read().split("\n")
method = None
w = {}
out = []
for l in lines:
    if re.match(r"^[-+]\[", l):
        method = l.rstrip(":")
        w = {}
        continue
    m = re.search(r"mov\s+w([0-9]+), #(0x[0-9a-f]+|[0-9]+)$", l)
    if m:
        w[int(m.group(1))] = int(m.group(2), 0)
        continue
    m = re.search(r'bl\s+j__objc_msgSend\(x0, "(getCommandBytes[A-Za-z:]*)"\)', l)
    if m and method:
        out.append((w.get(3, -1), w.get(2, -1), method))
        w = {}
for op, size, method in sorted(out):
    print("%5s %5s  %s" % (hex(op) if op >= 0 else "?", size if size >= 0 else "?", method))
