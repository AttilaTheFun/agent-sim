#!/usr/bin/env python3
# The iOS simulator runtime's dyld cache, made ready for a macOS container: the two rewrites dscbake makes in the
# macOS cache and applehost makes in code outside any cache, done once in the cache's files (it has no other need of
# baking: its pointers are absolute and it is mapped where it was built for).
#
#   mrs xN, tpidrro_el0  ->  mrs xN, tpidr_el0     the thread's TSD base, which only a kernel can put in TPIDRRO_EL0;
#                                                   applehost keeps it in TPIDR_EL0 while Apple's code runs
#   mrs xN, tpidr_el0    ->  mov xN, #0            (what Apple's code reads there is the CPU number)
#
# Without them a thread-local variable of a simulator process is looked up from address 0 (libdyld's tlv_get_addr):
# backboardd, securityd, locationd and others stopped with SIGSEGV at their first one.
#
#   macos/bake-sim-cache.py <RuntimeRoot/System/Library/Caches/com.apple.dyld/dyld_sim_shared_cache_arm64> [more files]
#
# Each file is changed in place, once: a file beside it (<file>.agent-sim-baked) says it was done, since a second pass
# would take the rewritten thread register reads for reads of the CPU number. Apple's runtime stays where it is.
import mmap, os, re, struct, sys

def bake(path):
    if os.path.exists(path + ".agent-sim-baked"):
        print(f"{path}: already done")
        return
    with open(path, "r+b") as f:
        m = mmap.mmap(f.fileno(), 0)
        if m[:7] != b"dyld_v1":
            m.close()
            print(f"{path}: not a dyld cache's file, left as it is")  # (its .atlas, its .map, a marker of this script's)
            return
        offset, count = struct.unpack_from("<II", m, 0x10)
        base = thread = cpu = 0
        for i in range(count):
            address, size, file_offset, max_prot, init_prot = struct.unpack_from("<QQQII", m, offset + 32 * i)
            if not init_prot & 4:  # instructions only
                continue
            end = file_offset + size
            # (the low byte holds the register: 0x60-0x7f for TPIDRRO_EL0, 0x40-0x5f for TPIDR_EL0)
            for found in re.finditer(rb"[\x40-\x7f]\xd0\x3b\xd5", m[file_offset:end]):
                at = file_offset + found.start()
                if at % 4:
                    continue
                low = m[at]
                if low >= 0x60:
                    m[at] = 0x40 | (low & 0x1f)
                    thread += 1
                else:
                    m[at:at + 4] = struct.pack("<I", 0xd2800000 | (low & 0x1f))
                    cpu += 1
        m.flush()
        m.close()
    open(path + ".agent-sim-baked", "w").write(f"{thread} {cpu}\n")
    print(f"{path}: {thread} reads of the thread register rewritten, {cpu} of the CPU number")

for path in sys.argv[1:] or sys.exit(__doc__ or "usage: bake-sim-cache.py <cache file>..."):
    bake(path)
