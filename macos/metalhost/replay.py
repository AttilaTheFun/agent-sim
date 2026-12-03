#!/usr/bin/env python3
# Plays a recorded run (relay.py's RELAY_RECORD, or metalhost's METALHOST_RECORD: the messages a GPU host was sent)
# into a host again, any host that speaks the protocol, and reads back what each command buffer drew through the
# protocol itself (TEX_GETBYTES), so that two hosts' drawings of the same commands can be compared byte by byte:
# Metal on a Mac against mtlvk on lavapipe, pass by pass.
#
#   replay.py play <record> --unix <socket> | --listen <port>  [--only <program>] [--patch <file>] [--dump <dir>] [--all]
#       --unix: a host that listens at a path (mtlvk <path>); --listen: wait for one that dials (metalhost --connect)
#       --only: of the record's programs (a command buffer's ID >> 40), only that one's command buffers
#       --patch: a file of lines `<command buffer, hex> <buffer id, hex> <offset in the buffer> <bytes, hex>`: those
#               bytes are put into the buffer just before that command buffer is committed (what a shader or a
#               rasteriser makes of inputs of one's choosing, the same for every host)
#       --dump: after each command buffer, its passes' first color attachments (--all: every color attachment and
#               every texture bound to a compute pass) as <ordinal>-<command buffer>-<texture>-<W>x<H>-f<format>.raw
#   replay.py compare <dir of one host> <dir of another>
#       each dump the two have in common: equal or not, how many values differ and by how much
import array, mmap, os, socket, struct, sys

HEADER = struct.Struct("<IIQ")
SIZES = {1: 1, 10: 1, 20: 2, 25: 2, 30: 2, 55: 4, 65: 4, 70: 4, 71: 4, 80: 4, 81: 4, 90: 4, 105: 8, 110: 8, 115: 8, 125: 16}


def read_exactly(sock, count):
    data = bytearray()
    while len(data) < count:
        piece = sock.recv(min(1 << 20, count - len(data)))
        if not piece:
            raise EOFError("the host closed the connection")
        data += piece
    return bytes(data)


def messages(path):
    with open(path, "rb") as f:
        while True:
            header = f.read(16)
            if len(header) < 16:
                return
            operation, size, sequence = HEADER.unpack(header)
            yield operation, sequence, f.read(size)


class Host:
    def __init__(self, sock):
        self.sock = sock
        self.sequence = 1 << 40  # (our own questions: above any a record has)

    def send(self, operation, sequence, payload):
        self.sock.sendall(HEADER.pack(operation, len(payload), sequence) + payload)

    def wait(self, wanted):
        # until the message `wanted` says is the one; what the GPU wrote into buffers (102) and other events pass by
        while True:
            operation, size, sequence = HEADER.unpack(read_exactly(self.sock, 16))
            payload = read_exactly(self.sock, size) if size else b""
            if wanted(operation, sequence, payload):
                return payload

    def ask(self, operation, payload):
        self.sequence += 1
        mine = self.sequence
        self.send(operation, mine, payload)
        return self.wait(lambda o, s, p: s == mine and o & 0x80000000)


def play(arguments):
    record = arguments[0]
    options = dict(zip(arguments[1::2], arguments[2::2])) if "--all" not in arguments else None
    everything = "--all" in arguments
    if options is None:
        rest = [a for a in arguments[1:] if a != "--all"]
        options = dict(zip(rest[0::2], rest[1::2]))
    only = int(options["--only"]) if "--only" in options else None
    dump = options.get("--dump")
    if dump:
        os.makedirs(dump, exist_ok=True)
    if "--unix" in options:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(options["--unix"])
    else:
        server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        server.bind(("0.0.0.0", int(options["--listen"])))
        server.listen(1)
        print(f"replay: waiting for a host at port {options['--listen']}", flush=True)
        sock, _ = server.accept()
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    host = Host(sock)
    shared = "--unix" in options  # (a host on this machine takes buffers as memory)
    memory = {}
    patches = {}
    if "--patch" in options:
        for line in open(options["--patch"]):
            words = line.split("#")[0].split()
            if len(words) >= 4:
                patches.setdefault(int(words[0], 16), []).append((int(words[1], 16), int(words[2]), bytes.fromhex("".join(words[3:]))))
    textures = {}  # texture -> (width, height, format, samples, type)
    ordinal = failed = played = 0
    for operation, sequence, payload in messages(record):
        if operation == 4 and len(payload) >= 48:  # TEX_NEW: id, then type, format, width, height, depth, levels, samples
            kind, pixel_format, width, height, depth, levels, samples = struct.unpack_from("<IIQQQII", payload, 8)
            textures[struct.unpack_from("<Q", payload)[0]] = (width, height, pixel_format, max(1, samples), kind)
        elif operation == 21 and len(payload) >= 56:  # TEX_NEW_BUF: id, buffer, then the same
            kind, pixel_format, width, height, depth, levels, samples = struct.unpack_from("<IIQQQII", payload, 16)
            textures[struct.unpack_from("<Q", payload)[0]] = (width, height, pixel_format, max(1, samples), kind)
        elif operation == 22 and len(payload) >= 24:  # TEX_VIEW: id, its texture, format, type
            view, parent, pixel_format, kind = struct.unpack_from("<QQII", payload)
            if parent in textures:
                width, height, _, samples, _ = textures[parent]
                textures[view] = (width, height, pixel_format, samples, kind)
        if operation == 8:  # CB_COMMIT: queue, command buffer, how many commands
            queue, command_buffer, count, _ = struct.unpack_from("<QQII", payload)
            ordinal += 1
            if only is not None and command_buffer >> 40 != only:
                continue
            for buffer, offset, data in patches.get(command_buffer, []):
                # (the same bytes for any host: into the memory a host on this machine shares, or as a BUF_WRITE)
                if shared and buffer in memory and offset + len(data) <= len(memory[buffer]):
                    memory[buffer][offset : offset + len(data)] = data
                else:
                    host.send(12, 0, struct.pack("<QQQ", buffer, offset, len(data)) + data)
            host.send(operation, sequence, payload)
            done = host.wait(lambda o, s, p: o == 100 and len(p) >= 12 and struct.unpack_from("<Q", p)[0] == command_buffer)
            status = struct.unpack_from("<I", done, 8)[0]
            played += 1
            failed += status != 4
            if not dump or status != 4:
                continue
            wanted, at = [], 24
            for _ in range(count):
                kind, size = struct.unpack_from("<II", payload, at)
                body = payload[at + 8 : at + 8 + size]
                at += 8 + size
                if kind == 7:  # a render pass: eight color attachments of 80 bytes, the texture first
                    for i in range(8 if everything else 1):
                        texture = struct.unpack_from("<Q", body, 80 * i)[0]
                        if texture:
                            wanted.append(texture)
                elif kind == 14 and everything:  # a compute pass's texture
                    wanted.append(struct.unpack_from("<Q", body)[0])
            for texture in dict.fromkeys(wanted):
                width, height, pixel_format, samples, kind = textures.get(texture, (0, 0, 0, 1, 0))
                each = SIZES.get(pixel_format)
                if not each or samples != 1 or kind != 2 or not width or not height:
                    continue
                length = width * height * each
                answer = host.ask(6, struct.pack("<Q6QIIQQQ", texture, 0, 0, 0, width, height, 1, 0, 0, width * each, length, length))
                if len(answer) < 16 or struct.unpack_from("<i", answer)[0] != 0:
                    print(f"replay: texture {texture:#x} of command buffer {command_buffer:#x} was not read back", flush=True)
                    continue
                name = f"{ordinal:05d}-{command_buffer:x}-{texture:x}-{width}x{height}-f{pixel_format}.raw"
                with open(os.path.join(dump, name), "wb") as f:
                    f.write(answer[16 : 16 + length])
            continue
        if shared and operation == 2 and len(payload) >= 40:
            # A buffer as iokitd gives one to a host on its own machine: memory of ours, handed over as a descriptor,
            # which the host maps (the same pages, as on a Mac; what a record's BUF_WRITE then says is written here).
            # Given copies instead, mtlvk does not draw what it draws for a running system.
            buffer, length = struct.unpack_from("<QQ", payload)
            fd = os.memfd_create("replay")
            os.ftruncate(fd, max(1, length))
            memory[buffer] = mmap.mmap(fd, max(1, length))
            payload = struct.pack("<QQQQII", buffer, length, struct.unpack_from("<Q", payload, 16)[0], 0, 1, 1) + payload[40:]
            sock.sendmsg([HEADER.pack(operation, len(payload), sequence) + payload], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))])
            os.close(fd)
            if sequence:
                host.wait(lambda o, s, p: s == sequence and o & 0x80000000)
            continue
        if shared and operation == 12 and len(payload) >= 24:
            buffer, offset, length = struct.unpack_from("<QQQ", payload)
            if buffer in memory and offset + length <= len(memory[buffer]):
                memory[buffer][offset : offset + length] = payload[24 : 24 + length]
                continue
        host.send(operation, sequence, payload)
        if sequence:
            host.wait(lambda o, s, p: s == sequence and o & 0x80000000)
    print(f"replay: {played} command buffers played, {failed} did not complete", flush=True)


def values(data, pixel_format):
    if pixel_format in (115, 65, 25):
        return struct.unpack(f"<{len(data) // 2}e", data)
    if pixel_format == 105:
        return struct.unpack(f"<{len(data) // 4}f", data)
    return data


def compare(arguments):
    one, other = arguments[0], arguments[1]
    names = sorted(set(os.listdir(one)) & set(os.listdir(other)))
    same = 0
    for name in names:
        a = open(os.path.join(one, name), "rb").read()
        b = open(os.path.join(other, name), "rb").read()
        if a == b:
            same += 1
            print(f"{name}: equal")
            continue
        pixel_format = int(name.rsplit("-f", 1)[1].split(".")[0])
        va, vb = values(a, pixel_format), values(b, pixel_format)
        differing = [(abs(x - y), i) for i, (x, y) in enumerate(zip(va, vb)) if x != y and not (x != x and y != y)]
        most, where = max(differing) if differing else (0, 0)
        print(f"{name}: {len(differing)} of {len(va)} values differ ({100.0 * len(differing) / max(1, len(va)):.3f}%), the most by {most:.6g} (value {where}: {va[where]:.6g} against {vb[where]:.6g})")
    print(f"{same} of {len(names)} dumps equal; {len(set(os.listdir(one)) ^ set(os.listdir(other)))} in one directory only")


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "play":
        play(sys.argv[2:])
    elif len(sys.argv) == 4 and sys.argv[1] == "compare":
        compare(sys.argv[2:])
    else:
        sys.exit(__doc__ or "usage: replay.py play <record> --unix <socket> | --listen <port> [--only n] [--dump dir] [--all]; replay.py compare <dir> <dir>")
