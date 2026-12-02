#!/usr/bin/env python3
# Between iokitd and a metalhost on another machine (macos/metalhost/main.swift): iokitd speaks VKMTL on a Unix
# socket and hands its buffers over as memory (descriptors beside BUF_NEW), which no Mac across a network can map.
# This keeps the memory here and the far host's copies the same as it:
#   - BUF_NEW goes on without its descriptor (the host makes a buffer of its own, zeroed);
#   - before every command buffer, what changed in a buffer since it was last sent goes as BUF_WRITE;
#   - what the GPU wrote comes back as message 102 {u64 buffer, u64 offset, u64 length, bytes}, before the command
#     buffer's "done", and is put into the memory here.
# Everything else passes through as it is.
#
#   relay.py <unix socket path> <tcp port>
#   RELAY_RECORD=<file>: every message for the host is kept there too (macos/metalhost/replay.py)
#
# iokitd connects to the path (IOKITD_MTLVK_SOCKET; macos/boot.sh leaves it alone with METAL_HOST_READY=1),
# the host dials the port (a Nimbus VM reaches a container's forwarded port, not the other way round). One iokitd
# and one host at a time; when either goes, both are closed and the next pair is waited for.
# (A development tool: its place in the end is inside iokitd.)
import array, mmap, os, socket, struct, sys, threading

PAGE = 16384
RECORD = open(os.environ["RELAY_RECORD"], "wb") if os.environ.get("RELAY_RECORD") else None
HEADER = struct.Struct("<IIQ")


def read_exactly(sock, count):
    data = bytearray()
    while len(data) < count:
        piece = sock.recv(count - len(data))
        if not piece:
            return None
        data += piece
    return bytes(data)


class Pair:
    def __init__(self, program, host):
        self.program, self.host = program, host
        self.buffers = {}          # buffer -> (mmap, what the host has)
        self.descriptors = []
        self.lock = threading.Lock()
        self.to_host = threading.Lock()
        self.sent = self.received = 0

    def read_program(self, count):
        # (descriptors arrive beside the bytes they were sent with)
        data = bytearray()
        while len(data) < count:
            piece, ancillary, _, _ = self.program.recvmsg(count - len(data), socket.CMSG_LEN(16 * 4))
            if not piece:
                return None
            for level, kind, payload in ancillary:
                if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                    fds = array.array("i")
                    fds.frombytes(payload[: len(payload) - len(payload) % 4])
                    self.descriptors += list(fds)
            data += piece
        return bytes(data)

    def send_host(self, operation, sequence, payload):
        with self.to_host:
            self.host.sendall(HEADER.pack(operation, len(payload), sequence) + payload)
            if RECORD:
                # (what the host is sent, as it is sent: replay.py plays it into any host again)
                RECORD.write(HEADER.pack(operation, len(payload), sequence) + payload)

    def sync(self):
        # what the program wrote into its buffers since the host was last told
        with self.lock:
            for buffer, (memory, shadow) in self.buffers.items():
                now = bytes(memory[:])
                if now == shadow:
                    continue
                start = -1
                for at in range(0, len(now), PAGE):
                    same = now[at : at + PAGE] == shadow[at : at + PAGE]
                    if not same and start < 0:
                        start = at
                    last = at + PAGE >= len(now)
                    if start >= 0 and (same or last):
                        stop = at if same else len(now)
                        self.send_host(12, 0, struct.pack("<QQQ", buffer, start, stop - start) + now[start:stop])
                        self.sent += stop - start
                        start = -1
                self.buffers[buffer] = (memory, now)

    def from_program(self):
        while True:
            header = self.read_program(16)
            if header is None:
                return
            operation, size, sequence = HEADER.unpack(header)
            payload = self.read_program(size) if size else b""
            if payload is None:
                return
            if operation == 2 and size >= 40:  # BUF_NEW
                buffer, length, options, offset, has_fd, shared = struct.unpack_from("<QQQQII", payload)
                if has_fd and self.descriptors:
                    fd = self.descriptors.pop(0)
                    try:
                        memory = mmap.mmap(fd, length, offset=offset - offset % mmap.ALLOCATIONGRANULARITY)
                        skip = offset % mmap.ALLOCATIONGRANULARITY
                        if skip:
                            memory.close()
                            memory = mmap.mmap(fd, length + skip, offset=offset - skip)
                        with self.lock:
                            # (the host's buffer starts zeroed: whatever is here already is sent at the next command buffer)
                            self.buffers[buffer] = (memory if not skip else memoryview(memory)[skip:], bytes(length))
                    except (ValueError, OSError) as error:
                        print(f"relay: buffer {buffer:#x} ({length} bytes) is not mapped: {error}", flush=True)
                    os.close(fd)
                payload = struct.pack("<QQQQII", buffer, length, options, 0, 0, 0) + payload[40:]
            elif operation == 3 and size >= 8:  # OBJ_DEL
                with self.lock:
                    self.buffers.pop(struct.unpack_from("<Q", payload)[0], None)
            elif operation == 8:  # CB_COMMIT
                self.sync()
            self.send_host(operation, sequence, payload)

    def from_host(self):
        while True:
            header = read_exactly(self.host, 16)
            if header is None:
                return
            operation, size, sequence = HEADER.unpack(header)
            payload = read_exactly(self.host, size) if size else b""
            if payload is None:
                return
            if operation == 102 and size >= 24:
                buffer, offset, length = struct.unpack_from("<QQQ", payload)
                with self.lock:
                    held = self.buffers.get(buffer)
                    if held and offset + length <= len(held[0]):
                        memory, shadow = held
                        memory[offset : offset + length] = payload[24 : 24 + length]
                        self.buffers[buffer] = (memory, shadow[:offset] + payload[24 : 24 + length] + shadow[offset + length :])
                        self.received += length
                continue
            self.program.sendall(header + payload)


def main():
    path, port = sys.argv[1], int(sys.argv[2])
    if os.path.exists(path):
        os.unlink(path)
    programs = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    programs.bind(path)
    programs.listen(4)
    hosts = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    hosts.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    hosts.bind(("0.0.0.0", port))
    hosts.listen(4)
    print(f"relay: programs at {path}, a host at port {port}", flush=True)
    # (the newest host that dialed in is the one a program gets: a host that has since gone leaves its connection
    # behind in the queue, and a program paired with that one lost its GPU at the first message)
    latest = {"host": None}
    waiting = threading.Lock()

    def take_hosts():
        while True:
            host, where = hosts.accept()
            host.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            print(f"relay: a host from {where[0]}", flush=True)
            with waiting:
                if latest["host"] is not None:
                    latest["host"].close()
                latest["host"] = host

    threading.Thread(target=take_hosts, daemon=True).start()

    # (A relay whose socket is no longer the one at its path, removed or replaced by a boot that started mtlvk, would
    # go on taking hosts that no program ever reaches: a boot beside it then draws nothing. It ends instead; a
    # relay is started afresh for a boot.)
    own = os.stat(path).st_ino

    def watch_path():
        import time
        while True:
            time.sleep(2)
            try:
                same = os.stat(path).st_ino == own
            except OSError:
                same = False
            if not same:
                print(f"relay: {path} is no longer this relay's socket: ended", flush=True)
                os._exit(1)

    threading.Thread(target=watch_path, daemon=True).start()
    while True:
        program, _ = programs.accept()
        with waiting:
            host, latest["host"] = latest["host"], None
        if host is None:
            print("relay: a program, and no host: closed", flush=True)
            program.close()
            continue
        print("relay: a program", flush=True)
        pair = Pair(program, host)
        threads = [threading.Thread(target=pair.from_program, daemon=True), threading.Thread(target=pair.from_host, daemon=True)]
        for thread in threads:
            thread.start()
        while all(thread.is_alive() for thread in threads):
            threads[0].join(0.5)
        print(f"relay: closed ({pair.sent} bytes of buffers sent, {pair.received} received)", flush=True)
        if RECORD:
            RECORD.flush()
        for sock in (program, host):
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            sock.close()


if __name__ == "__main__":
    main()
