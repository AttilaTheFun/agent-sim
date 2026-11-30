# lldb -b -o "command script import trace.py" -o "pgtrace ./probe <stage> <out>"
import lldb, os

NAMES = ["IOServiceOpen", "IOConnectCallMethod", "IOConnectCallAsyncMethod", "IOConnectMapMemory64",
         "IOConnectTrap0", "IOConnectTrap1", "IOConnectTrap2", "IOConnectTrap3", "IOConnectTrap4", "IOConnectTrap5", "IOConnectTrap6",
         "IOConnectSetNotificationPort", "IOServiceGetMatchingServices", "IOConnectUnmapMemory64",
         "IOServiceClose", "IOConnectAddClient", "IOConnectSetCFProperties", "IORegistryEntrySetCFProperties"]

def hexs(process, address, size, most=4096):
    if not address or not size:
        return ""
    error = lldb.SBError()
    data = process.ReadMemory(address, min(size, most), error)
    return data.hex() if error.Success() and data else "?"

def reg(frame, name):
    return frame.FindRegister(name).GetValueAsUnsigned()

def u32(process, address):
    error = lldb.SBError()
    return process.ReadUnsignedFromMemory(address, 4, error) if address else 0

def u64(process, address):
    error = lldb.SBError()
    return process.ReadUnsignedFromMemory(address, 8, error) if address else 0

REGIONS = {}   # address -> (size, what)
FULL = False   # pgtrace ... full: each region whole (up to 64 KB), as its non-zero words

def nonzero_prefix(process, address, size, most=2048):
    error = lldb.SBError()
    data = process.ReadMemory(address, min(size, most), error)
    if not error.Success() or not data:
        return "?"
    end = len(data)
    while end > 0 and data[end - 1] == 0:
        end -= 1
    return data[:end].hex() + (" (+%d zero)" % (len(data) - end) if end < len(data) else "")

def sparse(process, address, size, most=0x10000, words=1500):
    # the non-zero 32-bit words of a region, as offset:value
    import struct
    error = lldb.SBError()
    data = process.ReadMemory(address, min(size, most), error)
    if not error.Success() or not data:
        return "?"
    out = []
    for o in range(0, len(data) - 3, 4):
        w = struct.unpack_from("<I", data, o)[0]
        if w:
            out.append("%x:%x" % (o, w))
            if len(out) >= words:
                out.append("...")
                break
    return " ".join(out)

def extent(process, address):
    info = lldb.SBMemoryRegionInfo()
    if process.GetMemoryRegionInfo(address, info).Success():
        return info.GetRegionEnd() - address
    return 0x4000

def dump_regions(process, log):
    for address in sorted(REGIONS):
        size, what = REGIONS[address]
        if FULL:
            log.write("   region %s 0x%x sparse {%s}\n" % (what, address, sparse(process, address, extent(process, address))))
        else:
            log.write("   region %s 0x%x+0x%x [%s]\n" % (what, address, size, nonzero_prefix(process, address, size)))

def pgtrace(debugger, command, result, internal_dict):
    args = command.split()
    exe, stage, out = args[0], args[1], args[2]
    global FULL
    FULL = len(args) > 3 and args[3] == "full"
    debugger.SetAsync(False)
    target = debugger.CreateTarget(exe)
    for name in NAMES:
        target.BreakpointCreateByName(name)
    process = target.LaunchSimple([stage], None, os.getcwd())
    log = open(out, "w")
    count = 0
    while process.GetState() == lldb.eStateStopped and count < 4000:
        thread = None
        for t in process:
            if t.GetStopReason() == lldb.eStopReasonBreakpoint:
                thread = t
                break
        if thread is None:
            log.write("stop: %s\n" % str(process.GetSelectedThread()))
            break
        process.SetSelectedThread(thread)
        frame = thread.GetFrameAtIndex(0)
        name = frame.GetFunctionName() or "?"
        x = [reg(frame, "x%d" % i) for i in range(8)]
        sp = reg(frame, "sp")
        caller = thread.GetFrameAtIndex(1)
        where = (caller.GetFunctionName() or "?") if caller else "?"
        count += 1
        line = "%d %s tid %d from %s:" % (count, name, thread.GetIndexID(), where)
        after = None
        if name in ("IOConnectCallMethod", "IOConnectCallAsyncMethod"):
            shift = 3 if name == "IOConnectCallAsyncMethod" else 0   # wake port, reference, count come after the selector
            if shift:
                # connection, selector, wakePort, reference, referenceCnt, input, inputCnt, inputStruct | stack: inputStructCnt, output, outputCnt, outputStruct, outputStructCnt
                inputs, input_count, in_struct = x[5], x[6] & 0xffffffff, x[7]
                in_size = u64(process, sp)
                outputs, out_count_p, out_struct, out_size_p = u64(process, sp + 8), u64(process, sp + 16), u64(process, sp + 24), u64(process, sp + 32)
                line += " async wake 0x%x ref %s" % (x[2] & 0xffffffff, hexs(process, x[3], 8 * (x[4] & 0xffffffff)))
            else:
                inputs, input_count, in_struct, in_size = x[2], x[3] & 0xffffffff, x[4], x[5]
                outputs, out_count_p = x[6], x[7]
                out_struct, out_size_p = u64(process, sp), u64(process, sp + 8)
            out_count = u32(process, out_count_p)
            out_size = u64(process, out_size_p)
            line += " connection 0x%x selector %d; %d scalars in [%s]; %d bytes in [%s]; asks %d scalars, %d bytes" % (
                x[0] & 0xffffffff, x[1] & 0xffffffff, input_count,
                " ".join("0x%x" % u64(process, inputs + 8 * i) for i in range(min(input_count, 16))),
                in_size, hexs(process, in_struct, in_size), out_count, out_size)
            after = (outputs, out_count_p, out_struct, out_size_p)
        elif name == "IOServiceOpen":
            line += " service 0x%x type %d" % (x[0] & 0xffffffff, x[2] & 0xffffffff)
            after = ("open", x[3])
        elif name.startswith("IOConnectMapMemory"):
            line += " connection 0x%x type %d options 0x%x" % (x[0] & 0xffffffff, x[1] & 0xffffffff, x[5] & 0xffffffff)
            after = ("map", x[3], x[4])
        elif name.startswith("IOConnectTrap"):
            count_args = int(name[-1])
            line += " connection 0x%x index %d args %s" % (x[0] & 0xffffffff, x[1] & 0xffffffff, " ".join("0x%x" % v for v in x[2:2 + count_args]))
            for v in x[2:2 + count_args]:
                if v > 0x100000000 and v < 0x800000000000:
                    line += "\n   at 0x%x [%s]" % (v, hexs(process, v, 256))
            log.write(line + "\n")
            dump_regions(process, log)
            line = "   (returns)"
            after = ("trap", x[2:2 + count_args])
        else:
            line += " " + " ".join("0x%x" % v for v in x[:6])
            after = ("plain",)
        thread.StepOut()
        if thread.GetStopReason() != lldb.eStopReasonPlanComplete:
            log.write(line + "\n   (another stop before it returned: reason %d)\n" % thread.GetStopReason())
            log.flush()
            continue
        frame = thread.GetFrameAtIndex(0)
        ret = reg(frame, "x0")
        line += "\n   = 0x%x" % (ret & 0xffffffffffffffff)
        if after and len(after) == 4:
            outputs, out_count_p, out_struct, out_size_p = after
            n = u32(process, out_count_p)
            size = u64(process, out_size_p)
            line += "; %d scalars out [%s]; %d bytes out [%s]" % (n, " ".join("0x%x" % u64(process, outputs + 8 * i) for i in range(min(n, 16))), size, hexs(process, out_struct, size))
            for i in range(min(n, 16)):
                w = u64(process, outputs + 8 * i)
                if w > 0x100000000 and w < 0x800000000000 and (w & 0xfff) == 0 and w not in REGIONS:
                    info = lldb.SBMemoryRegionInfo()
                    extent = ""
                    if process.GetMemoryRegionInfo(w, info).Success():
                        extent = " in 0x%x-0x%x %s%s" % (info.GetRegionBase(), info.GetRegionEnd(),
                            "r" if info.IsReadable() else "-", "w" if info.IsWritable() else "-")
                    REGIONS[w] = (0x4000, "selector %d scalar %d%s" % (x[1] & 0xffffffff, i, extent))
            # shared memory the kernel side maps into the program: an address and a size among the first words out
            if size >= 16 and size <= 128 and out_struct:
                words = [u64(process, out_struct + 8 * i) for i in range(size // 8)]
                for i, w in enumerate(words):
                    if w > 0x100000000 and w < 0x800000000000 and (w & 0x3fff) == 0 and w not in REGIONS:
                        length = 0x4000
                        for other in words[i + 1:i + 6]:
                            if 0x4000 <= (other & 0xffffffff) <= 0x4000000 and (other & 0xfff) == 0:
                                length = other & 0xffffffff
                                break
                        info = lldb.SBMemoryRegionInfo()
                        extent = ""
                        if process.GetMemoryRegionInfo(w, info).Success():
                            extent = " in 0x%x-0x%x %s%s" % (info.GetRegionBase(), info.GetRegionEnd(),
                                "r" if info.IsReadable() else "-", "w" if info.IsWritable() else "-")
                        REGIONS[w] = (length, "selector %d word %d%s" % (x[1] & 0xffffffff, i, extent))
        elif after and after[0] == "open":
            line += "; connection 0x%x" % u32(process, after[1])
        elif after and after[0] == "trap":
            for v in after[1]:
                if v > 0x100000000 and v < 0x800000000000:
                    line += "\n   after, at 0x%x [%s]" % (v, hexs(process, v, 256))
                    # what a trap wrote may be an address itself (trap 257's three): that memory too, from here on
                    p = u64(process, v)
                    if (x[1] & 0xffffffff) == 257 and p > 0x100000000 and p < 0x800000000000:
                        REGIONS[p] = (0x800, "trap 257 names")
                        info = lldb.SBMemoryRegionInfo()
                        if process.GetMemoryRegionInfo(p, info).Success():
                            line += "\n   0x%x is in 0x%x-0x%x %s%s" % (p, info.GetRegionBase(), info.GetRegionEnd(),
                                "r" if info.IsReadable() else "-", "w" if info.IsWritable() else "-")
            log.write(line + "\n")
            dump_regions(process, log)
            line = "   (regions after)"
        elif after and after[0] == "map":
            address, size = u64(process, after[1]), u64(process, after[2])
            line += "; at 0x%x size 0x%x first [%s]" % (address, size, hexs(process, address, min(size, 256)))
        log.write(line + "\n")
        log.flush()
        process.Continue()
    log.write("ended: state %d exit %d after %d calls\n" % (process.GetState(), process.GetExitStatus(), count))
    log.close()

def __lldb_init_module(debugger, internal_dict):
    debugger.HandleCommand("command script add -f trace.pgtrace pgtrace")
