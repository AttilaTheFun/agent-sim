// metalhost: the GPU's host on a Mac. What mtlvk is on Linux (Metal's commands run on Vulkan), this is where the
// machine has Metal itself: it takes the same wire protocol, VKMTL (x86Sim's host/metalhostd/vkmtl_proto.h, the
// operations macos/iokitd/MetalHost.h sends), and runs every command on the Mac's own GPU. A macOS container's
// drawing is then the Mac's, to the pixel, where mtlvk's on a software or another vendor's Vulkan is only close.
//
// The container and the Mac share no memory, so buffers are copies here (the protocol's own fallback: BUF_NEW
// without a descriptor, BUF_WRITE, BUF_READ). macos/metalhost/relay.py stands between iokitd, which hands its
// buffers over as memory, and this program: it sends what changed in them before a command buffer and takes back
// what the GPU wrote (the one message this program adds, 102: {u64 buffer, u64 offset, u64 length, bytes}, sent
// before the command buffer's "done").
//
//   metalhost --connect <host>:<port>     dial a relay that listens (a Nimbus VM reaches a container this way)
//   metalhost --listen <port>             or wait for one
//   (METALHOST_PATCH=<file> changes a bound buffer's bytes before a draw: see `patches`)
//   metalhost --replay <file>             or do again what METALHOST_RECORD=<file> kept of an earlier run (every
//                                         message as it came), answering no one: seconds, where the program that
//                                         drew takes minutes, for looking at one drawing again and again
//   METALHOST_LOG=1                       every operation on stderr
//
// Built with: swiftc -O -o metalhost main.swift
import Foundation
import Metal

// MARK: Bytes

struct Reader {
    let data: Data
    var at = 0
    init(_ data: Data) { self.data = data }
    var remaining: Int { data.count - at }
    mutating func raw<T>(_ type: T.Type) -> T {
        let size = MemoryLayout<T>.size
        guard at + size <= data.count else { at = data.count; return unsafeBitCast(Array(repeating: UInt8(0), count: size).withUnsafeBytes { $0.load(as: T.self) }, to: T.self) }
        let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: T.self) }
        at += size
        return value
    }
    mutating func u32() -> UInt32 { raw(UInt32.self) }
    mutating func i32() -> Int32 { raw(Int32.self) }
    mutating func u64() -> UInt64 { raw(UInt64.self) }
    mutating func f32() -> Float { raw(Float.self) }
    mutating func f64() -> Double { raw(Double.self) }
    mutating func int() -> Int { Int(truncatingIfNeeded: u64()) }
    mutating func bytes(_ count: Int) -> Data {
        let n = max(0, min(count, remaining))
        let piece = data.subdata(in: data.startIndex + at ..< data.startIndex + at + n)
        at += n
        return piece
    }
}

struct Writer {
    var data = Data()
    mutating func raw<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { raw(v) }
    mutating func i32(_ v: Int32) { raw(v) }
    mutating func u64(_ v: UInt64) { raw(v) }
    mutating func f64(_ v: Double) { raw(v) }
    mutating func text(_ s: String) { let b = Array(s.utf8); u32(UInt32(b.count)); data.append(contentsOf: b) }
}

// MARK: The connection

final class Wire {
    let fd: Int32
    private let lock = NSLock()
    var silent = false
    init(fd: Int32) { self.fd = fd }

    func read(_ count: Int) -> Data? {
        var out = Data(count: count)
        var got = 0
        while got < count {
            let n = out.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + got, count - got) }
            if n <= 0 { return nil }
            got += n
        }
        return out
    }

    func send(_ operation: UInt32, _ sequence: UInt64, _ payload: Data) {
        var header = Writer()
        header.u32(operation); header.u32(UInt32(payload.count)); header.u64(sequence)
        if silent { return }
        lock.lock(); defer { lock.unlock() }
        for piece in [header.data, payload] where !piece.isEmpty {
            var sent = 0
            while sent < piece.count {
                let n = piece.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, piece.count - sent) }
                if n <= 0 { return }
                sent += n
            }
        }
    }
}

func dial(_ target: String) -> Int32 {
    let parts = target.split(separator: ":")
    guard parts.count == 2, let port = UInt16(parts[1]) else { return -1 }
    var hints = addrinfo(); hints.ai_socktype = SOCK_STREAM; hints.ai_family = AF_INET
    var found: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(String(parts[0]), String(port), &hints, &found) == 0, let info = found else { return -1 }
    defer { freeaddrinfo(found) }
    let fd = socket(info.pointee.ai_family, SOCK_STREAM, 0)
    if connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) != 0 { close(fd); return -1 }
    return fd
}

func listen(on port: UInt16) -> Int32 {
    let server = socket(AF_INET, SOCK_STREAM, 0)
    var yes: Int32 = 1
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &yes, 4)
    var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian
    let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard bound == 0, Darwin.listen(server, 1) == 0 else { return -1 }
    return accept(server, nil, nil)
}

// MARK: The host

let log = ProcessInfo.processInfo.environment["METALHOST_LOG"] != nil
func say(_ text: @autoclosure () -> String) { if log { FileHandle.standardError.write((text() + "\n").data(using: .utf8)!) } }
func complain(_ text: String) { FileHandle.standardError.write(("metalhost: " + text + "\n").data(using: .utf8)!) }

// (values of the GPU family's own, outside Metal's public enumerations: pixel formats, the bicubic filter)
func format(_ raw: UInt32) -> MTLPixelFormat { unsafeBitCast(UInt(raw), to: MTLPixelFormat.self) }
func cast<T>(_ raw: UInt32, to type: T.Type) -> T {
    precondition(MemoryLayout<T>.size == MemoryLayout<UInt>.size, "cast: \(T.self) is not as wide as UInt")
    return unsafeBitCast(UInt(raw), to: T.self)
}
// (a texture's four channels, a byte each: red, green, blue, alpha)
func channels(_ packed: UInt32) -> MTLTextureSwizzleChannels {
    func one(_ byte: UInt32) -> MTLTextureSwizzle { MTLTextureSwizzle(rawValue: UInt8(byte & 0xff)) ?? .zero }
    return MTLTextureSwizzleChannels(red: one(packed), green: one(packed >> 8), blue: one(packed >> 16), alpha: one(packed >> 24))
}

struct Link { let buffer: UInt64; let offset: Int; let bytesPerRow: Int }

final class Host {
    let device: MTLDevice
    let wire: Wire
    var objects: [UInt64: AnyObject] = [:]
    var links: [UInt64: Link] = [:]            // a texture over a buffer's bytes: which bytes
    var before: [UInt64: Data] = [:]           // buffers a command buffer may write, as they were
    var uploaded: Set<UInt64> = []             // linked textures given their bytes for this command buffer
    var written: Set<UInt64> = []              // linked textures it draws or copies into
    var names: [UInt64: String] = [:]          // functions and pipelines, for what is said of a command buffer that fails
    let check = ProcessInfo.processInfo.environment["METALHOST_CHECK"] != nil
    var needs: [UInt64: [String]] = [:]        // a render pipeline -> the bindings its shaders use ("ft3", "v1", "fs0")
    var bindingNames: [String: String] = [:]
    var bound: Set<String> = []                // what the render pass being built has bound
    var pipelineNow: UInt64 = 0
    var told: Set<String> = []
    var dumped = 0
    let dumpReads = ProcessInfo.processInfo.environment["METALHOST_DUMP_READS"] != nil // (with METALHOST_DUMP: also what is only read)
    var shaderWrites: [UInt64: Set<String>] = [:] // a pipeline -> the texture slots its shaders write ("ft3", "t1")
    var boundTextures: [String: UInt64] = [:]  // the encoder's textures now, by slot
    var roots: [UInt64: UInt64] = [:]          // a view -> the texture it is a view of
    var gpuOwned: Set<UInt64> = []             // linked textures a command buffer has written
    var current: [String: (UInt64, Int)] = [:]  // the render pass's buffers now ("f3" -> buffer, offset), for METALHOST_HEX
    var hexing = false
    /// METALHOST_PATCH=<file>: bytes of a bound buffer changed before a draw, for trying a shader with inputs of one's
    /// choosing while everything else is the record's. A line: `<command buffer, hex> <draw, from 1> <slot: v0, f0,
    /// f3, ...> <offset from where the slot is bound> <bytes, hex>`; `#` starts a comment. The bytes are written into
    /// the buffer itself when that draw is reached, so they are what the GPU reads when the command buffer runs
    /// (every draw that reads those bytes sees them, and so do later command buffers). Not for bytes given inline
    /// (setVertexBytes, setFragmentBytes).
    struct Patch { let commandBuffer: UInt64; let draw: Int; let slot: String; let offset: Int; let bytes: [UInt8] }
    lazy var patches: [Patch] = {
        guard let path = ProcessInfo.processInfo.environment["METALHOST_PATCH"], let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        var found: [Patch] = []
        for line in text.split(separator: "\n") {
            let words = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first?.split(separator: " ") ?? []
            guard words.count >= 5, let cb = UInt64(words[0], radix: 16), let draw = Int(words[1]), let offset = Int(words[3]) else {
                if !words.isEmpty { complain("METALHOST_PATCH: not understood: \(line)") }
                continue
            }
            let digits = Array(words[4...].joined())
            var bytes: [UInt8] = []
            var i = 0
            while i + 1 < digits.count, let byte = UInt8(String(digits[i ... i + 1]), radix: 16) { bytes.append(byte); i += 2 }
            found.append(Patch(commandBuffer: cb, draw: draw, slot: String(words[2]), offset: offset, bytes: bytes))
        }
        return found
    }()
    var commandBufferNow: UInt64 = 0
    func patch() {
        for p in patches where p.commandBuffer == commandBufferNow && p.draw == draws + 1 {
            guard let (id, bound) = current[p.slot], let b = buffer(id), bound + p.offset >= 0, bound + p.offset + p.bytes.count <= b.length else {
                complain("METALHOST_PATCH: draw \(p.draw) of \(String(p.commandBuffer, radix: 16)) has no buffer at \(p.slot) with room at \(p.offset)")
                continue
            }
            p.bytes.withUnsafeBytes { memcpy(b.contents() + bound + p.offset, $0.baseAddress!, p.bytes.count) }
            story.append("   patched \(p.slot)+\(p.offset): \(p.bytes.count) bytes")
        }
    }
    var draws = 0, drawLimit = Int.max        // METALHOST_LIMIT=<n>: the METALHOST_HEX command buffer stops drawing after n draws
    /// METALHOST_HEX=<command buffer, hex>: the first bytes of every buffer bound at each of its draws, into its story
    func hex() {
        guard hexing else { return }
        if let wanted = needs[pipelineNow] { story.append("   reads " + wanted.map { "\($0) (\(bindingNames["\(pipelineNow):\($0)"] ?? "?"))" }.joined(separator: ", ")) }
        for (slot, (id, offset)) in current.sorted(by: { $0.key < $1.key }) {
            guard let b = buffer(id), offset < b.length else { continue }
            let n = min(160, b.length - offset)
            let bytes = UnsafeBufferPointer(start: (b.contents() + offset).assumingMemoryBound(to: UInt8.self), count: n)
            let far = min(8224, b.length - offset)
            let all = UnsafeBufferPointer(start: (b.contents() + offset).assumingMemoryBound(to: UInt8.self), count: far)
            story.append("   \(slot)@\(offset): \(all.reduce(0) { $0 + ($1 != 0 ? 1 : 0) }) of the next \(far) bytes are not zero; the first of them at \(all.firstIndex { $0 != 0 } ?? -1)")
            story.append("   \(slot)@\(offset): " + stride(from: 0, to: n, by: 4).map { i in bytes[i ..< min(i + 4, n)].map { String(format: "%02x", $0) }.joined() }.joined(separator: " "))
        }
    }
    var drawn: Set<UInt64> = []
    var story: [String] = []                   // the command buffer being built, in short

    init(device: MTLDevice, wire: Wire) { self.device = device; self.wire = wire }

    func buffer(_ id: UInt64) -> MTLBuffer? { objects[id] as? MTLBuffer }
    func texture(_ id: UInt64) -> MTLTexture? { objects[id] as? MTLTexture }

    func reply(_ operation: UInt32, _ sequence: UInt64, _ writer: Writer) {
        if sequence != 0 { wire.send(operation | 0x8000_0000, sequence, writer.data) }
    }

    func describe(_ r: inout Reader) -> MTLTextureDescriptor {
        let d = MTLTextureDescriptor()
        d.textureType = cast(r.u32(), to: MTLTextureType.self)
        d.pixelFormat = format(r.u32())
        d.width = max(1, r.int()); d.height = max(1, r.int()); d.depth = max(1, r.int())
        d.mipmapLevelCount = max(1, Int(r.u32())); d.sampleCount = max(1, Int(r.u32()))
        d.arrayLength = max(1, r.int())
        let options = r.u64()
        d.usage = MTLTextureUsage(rawValue: UInt(r.u64()))
        let swizzle = r.u32()
        _ = r.u32()
        d.resourceOptions = MTLResourceOptions(rawValue: UInt(options))
        // (What a program may do with a texture is the GPU family's to say in bits Metal's public ones do not all
        // cover: a compute kernel writes textures made without "shader write", and the Mac's GPU then stops the
        // command buffer as a hang. Every texture that can take the use gets it.)
        let raw = d.pixelFormat.rawValue
        let depthOrStencil = (raw >= 250 && raw <= 262)
        let extendedRange = raw == 550 || (raw >= 552 && raw <= 555) // (no kernel writes those)
        if d.sampleCount == 1 && !depthOrStencil && !extendedRange { d.usage.insert([.shaderRead, .shaderWrite]) }
        if swizzle != 0 { d.swizzle = channels(swizzle) }
        return d
    }

    func region(_ r: inout Reader) -> MTLRegion {
        let x = r.int(), y = r.int(), z = r.int(), w = r.int(), h = r.int(), d = r.int()
        return MTLRegion(origin: MTLOrigin(x: x, y: y, z: z), size: MTLSize(width: w, height: h, depth: max(1, d)))
    }

    // One message. False: the connection is to be closed.
    func handle(_ operation: UInt32, _ sequence: UInt64, _ payload: Data) {
        var r = Reader(payload)
        var w = Writer()
        switch operation {
        case 1: // HELLO
            w.u64(device.registryID); w.u64(UInt64(device.recommendedMaxWorkingSetSize)); w.u64(UInt64(device.maxBufferLength))
            w.u32(device.hasUnifiedMemory ? 1 : 0); w.text(device.name)
            reply(operation, sequence, w)
        case 2: // BUF_NEW
            let id = r.u64(), length = r.int()
            let made = device.makeBuffer(length: max(length, 16), options: .storageModeShared)
            if let made { memset(made.contents(), 0, made.length); objects[id] = made }
            w.i32(made == nil ? -1 : 0); w.u32(1); w.u64(made?.gpuAddress ?? 0)
            reply(operation, sequence, w)
        case 3: // OBJ_DEL
            let id = r.u64()
            objects[id] = nil; links[id] = nil; roots[id] = nil; gpuOwned.remove(id)
        case 4: // TEX_NEW
            let id = r.u64()
            let d = describe(&r)
            let made = device.makeTexture(descriptor: d)
            if let made { objects[id] = made }
            w.i32(made == nil ? -1 : 0); w.u32(0); w.u64(made?.gpuResourceID._impl ?? 0)
            reply(operation, sequence, w)
        case 21: // TEX_NEW_BUF: a texture over a buffer's bytes
            let id = r.u64(), backing = r.u64()
            let d = describe(&r)
            let offset = r.int(), bytesPerRow = r.int()
            // (one of its own, kept the same as those bytes: given them before a command buffer that uses it, and
            // copied back into them after one that wrote it)
            d.storageMode = .shared
            d.usage.insert([.shaderRead, .renderTarget])
            let made = device.makeTexture(descriptor: d)
            if let made { objects[id] = made; gpuOwned.remove(id); links[id] = Link(buffer: backing, offset: offset, bytesPerRow: bytesPerRow) }
            w.i32(made == nil ? -1 : 0); w.u32(0); w.u64(made?.gpuResourceID._impl ?? 0)
            reply(operation, sequence, w)
        case 22: // TEX_VIEW
            let id = r.u64(), parent = r.u64()
            let pixelFormat = format(r.u32()), type = cast(r.u32(), to: MTLTextureType.self)
            let levelStart = r.int(), levelCount = r.int(), sliceStart = r.int(), sliceCount = r.int()
            let hasSwizzle = r.u32(), swizzle = r.u32()
            var made: MTLTexture?
            if let from = texture(parent) {
                made = from.makeTextureView(pixelFormat: pixelFormat, textureType: type, levels: levelStart ..< levelStart + max(1, levelCount),
                                            slices: sliceStart ..< sliceStart + max(1, sliceCount), swizzle: hasSwizzle != 0 ? channels(swizzle) : from.swizzle)
                roots[id] = roots[parent] ?? parent
            }
            if let made { objects[id] = made }
            w.i32(made == nil ? -1 : 0); w.u32(0); w.u64(made?.gpuResourceID._impl ?? 0)
            reply(operation, sequence, w)
        case 5: // TEX_REPLACE
            let id = r.u64()
            let where_ = region(&r)
            let level = Int(r.u32()), slice = Int(r.u32()), bytesPerRow = r.int(), bytesPerImage = r.int(), length = r.int()
            let bytes = r.bytes(length)
            if let t = texture(id), bytes.count == length, length > 0 {
                bytes.withUnsafeBytes { t.replace(region: where_, mipmapLevel: level, slice: slice, withBytes: $0.baseAddress!, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage) }
            }
        case 6: // TEX_GETBYTES
            let id = r.u64()
            let where_ = region(&r)
            let level = Int(r.u32()), slice = Int(r.u32()), bytesPerRow = r.int(), bytesPerImage = r.int(), length = r.int()
            var bytes = Data(count: max(0, length))
            if let t = texture(id), length > 0, t.storageMode == .private {
                // (the GPU's own: its bytes come by way of a buffer; getBytes is for textures the CPU shares)
                if let queue = device.makeCommandQueue(), let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder(),
                   let into = device.makeBuffer(length: length, options: .storageModeShared) {
                    blit.copy(from: t, sourceSlice: slice, sourceLevel: level, sourceOrigin: where_.origin, sourceSize: where_.size,
                              to: into, destinationOffset: 0, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: max(bytesPerImage, bytesPerRow * where_.size.height))
                    blit.endEncoding()
                    commands.commit()
                    commands.waitUntilCompleted()
                    bytes.withUnsafeMutableBytes { _ = memcpy($0.baseAddress!, into.contents(), length) }
                    w.i32(commands.error == nil ? 0 : -1)
                } else { w.i32(-1) }
            } else if let t = texture(id), length > 0 {
                bytes.withUnsafeMutableBytes { t.getBytes($0.baseAddress!, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage, from: where_, mipmapLevel: level, slice: slice) }
                w.i32(0)
            } else { w.i32(-1) }
            w.u32(0); w.u64(UInt64(bytes.count)); w.data.append(bytes)
            reply(operation, sequence, w)
        case 7: // QUEUE_NEW
            let id = r.u64()
            objects[id] = device.makeCommandQueue()
        case 8: // CB_COMMIT
            commit(&r)
        case 12: // BUF_WRITE
            let id = r.u64(), offset = r.int(), length = r.int()
            let bytes = r.bytes(length)
            if let b = buffer(id), offset >= 0, offset + bytes.count <= b.length {
                bytes.withUnsafeBytes { memcpy(b.contents() + offset, $0.baseAddress!, bytes.count) }
            }
        case 13: // BUF_READ
            let id = r.u64(), offset = r.int(), length = r.int()
            if let b = buffer(id), offset >= 0, length >= 0, offset + length <= b.length {
                w.i32(0); w.u32(0); w.data.append(Data(bytes: b.contents() + offset, count: length))
            } else { w.i32(-1); w.u32(0) }
            reply(operation, sequence, w)
        case 14: // SYNC
            reply(operation, sequence, w)
        case 15: // LIB_NEW
            let id = r.u64(), length = r.int()
            let bytes = r.bytes(length)
            do {
                let library = try bytes.withUnsafeBytes { try device.makeLibrary(data: DispatchData(bytes: $0)) }
                objects[id] = library
                w.i32(0); w.u32(UInt32(library.functionNames.count))
                for name in library.functionNames {
                    w.u32(UInt32(library.makeFunction(name: name)?.functionType.rawValue ?? 0)); w.text(name)
                }
                w.text("")
            } catch { w.i32(-1); w.u32(0); w.text("\(error)") }
            reply(operation, sequence, w)
        case 16: // FUNC_NEW
            let id = r.u64(), library = r.u64()
            let nameLength = Int(r.u32()), constants = Int(r.u32())
            let name = String(decoding: r.bytes(nameLength), as: UTF8.self)
            let values = MTLFunctionConstantValues()
            for _ in 0 ..< constants {
                let index = r.u32(), type = r.u32(), size = Int(r.u32()), constantNameLength = Int(r.u32())
                let constantName = String(decoding: r.bytes(constantNameLength), as: UTF8.self)
                let value = r.bytes(size)
                value.withUnsafeBytes {
                    guard let base = $0.baseAddress else { return }
                    if index == UInt32.max { values.setConstantValue(base, type: cast(type, to: MTLDataType.self), withName: constantName) }
                    else { values.setConstantValue(base, type: cast(type, to: MTLDataType.self), index: Int(index)) }
                }
            }
            do {
                guard let from = objects[library] as? MTLLibrary else { throw NSError(domain: "metalhost", code: 1, userInfo: [NSLocalizedDescriptionKey: "no library"]) }
                let function = constants > 0 ? try from.makeFunction(name: name, constantValues: values) : from.makeFunction(name: name)
                guard let function else { throw NSError(domain: "metalhost", code: 2, userInfo: [NSLocalizedDescriptionKey: "no function \(name)"]) }
                objects[id] = function
                names[id] = name
                w.i32(0); w.u32(UInt32(function.functionType.rawValue)); w.text("")
            } catch { w.i32(-1); w.u32(0); w.text("\(error)") }
            reply(operation, sequence, w)
        case 17: // CPS_NEW
            let id = r.u64(), function = r.u64()
            let most = Int(r.u32()), multiple = r.u32() != 0
            do {
                guard let f = objects[function] as? MTLFunction else { throw NSError(domain: "metalhost", code: 1, userInfo: [NSLocalizedDescriptionKey: "no function"]) }
                let d = MTLComputePipelineDescriptor()
                d.computeFunction = f
                if most != 0 { d.maxTotalThreadsPerThreadgroup = most }
                d.threadGroupSizeIsMultipleOfThreadExecutionWidth = multiple
                var reflection: MTLComputePipelineReflection?
                let state = try device.makeComputePipelineState(descriptor: d, options: [.bindingInfo], reflection: &reflection)
                objects[id] = state
                if let reflection { shaderWrites[id] = Set(reflection.bindings.filter { $0.type == .texture && $0.access != .readOnly }.map { "t\($0.index)" }) }
                names[id] = names[function] ?? "?"
                w.i32(0); w.u32(UInt32(state.threadExecutionWidth)); w.u32(UInt32(state.maxTotalThreadsPerThreadgroup)); w.u32(UInt32(state.staticThreadgroupMemoryLength)); w.text("")
            } catch { w.i32(-1); w.u32(0); w.u32(0); w.u32(0); w.text("\(error)") }
            reply(operation, sequence, w)
        case 18: // SAMPLER_NEW
            let id = r.u64()
            let d = MTLSamplerDescriptor()
            d.minFilter = cast(r.u32(), to: MTLSamplerMinMagFilter.self); d.magFilter = cast(r.u32(), to: MTLSamplerMinMagFilter.self)
            d.mipFilter = cast(r.u32(), to: MTLSamplerMipFilter.self)
            d.sAddressMode = cast(r.u32(), to: MTLSamplerAddressMode.self); d.tAddressMode = cast(r.u32(), to: MTLSamplerAddressMode.self)
            d.rAddressMode = cast(r.u32(), to: MTLSamplerAddressMode.self)
            d.borderColor = cast(r.u32(), to: MTLSamplerBorderColor.self)
            d.normalizedCoordinates = r.u32() != 0
            if !d.normalizedCoordinates { d.mipFilter = .notMipmapped } // (Metal's own rule for coordinates in pixels)
            d.lodMinClamp = r.f32(); d.lodMaxClamp = r.f32()
            d.lodAverage = r.u32() != 0
            d.maxAnisotropy = max(1, Int(r.u32()))
            let compare = r.u32()
            d.compareFunction = cast(compare, to: MTLCompareFunction.self)
            d.supportArgumentBuffers = r.u32() != 0
            let made = device.makeSamplerState(descriptor: d)
            if let made { objects[id] = made }
            w.i32(made == nil ? -1 : 0); w.u32(0); w.u64(d.supportArgumentBuffers ? (made?.gpuResourceID._impl ?? 0) : 0)
            reply(operation, sequence, w)
        case 19: // RPS_NEW
            let id = r.u64()
            let vertex = r.u64(), fragment = r.u64()
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = objects[vertex] as? MTLFunction
            d.fragmentFunction = objects[fragment] as? MTLFunction
            for i in 0 ..< 8 {
                let pixelFormat = r.u32(), blending = r.u32(), sourceRGB = r.u32(), destinationRGB = r.u32(), rgbOperation = r.u32()
                let sourceAlpha = r.u32(), destinationAlpha = r.u32(), alphaOperation = r.u32(), writeMask = r.u32()
                _ = r.u32()
                guard pixelFormat != 0, let a = d.colorAttachments[i] else { continue }
                a.pixelFormat = format(pixelFormat)
                a.isBlendingEnabled = blending != 0
                a.sourceRGBBlendFactor = cast(sourceRGB, to: MTLBlendFactor.self); a.destinationRGBBlendFactor = cast(destinationRGB, to: MTLBlendFactor.self)
                a.rgbBlendOperation = cast(rgbOperation, to: MTLBlendOperation.self)
                a.sourceAlphaBlendFactor = cast(sourceAlpha, to: MTLBlendFactor.self); a.destinationAlphaBlendFactor = cast(destinationAlpha, to: MTLBlendFactor.self)
                a.alphaBlendOperation = cast(alphaOperation, to: MTLBlendOperation.self)
                a.writeMask = MTLColorWriteMask(rawValue: UInt(writeMask))
            }
            let depthFormat = r.u32(), stencilFormat = r.u32()
            d.depthAttachmentPixelFormat = format(depthFormat); d.stencilAttachmentPixelFormat = format(stencilFormat)
            d.rasterSampleCount = max(1, Int(r.u32()))
            d.isAlphaToCoverageEnabled = r.u32() != 0; d.isAlphaToOneEnabled = r.u32() != 0
            d.isRasterizationEnabled = r.u32() != 0
            d.inputPrimitiveTopology = cast(r.u32(), to: MTLPrimitiveTopologyClass.self)
            let hasVertexDescriptor = r.u32() != 0, layouts = Int(r.u32()), attributes = Int(r.u32())
            let vertexDescriptor = MTLVertexDescriptor()
            for _ in 0 ..< layouts {
                let index = Int(r.u32()), stride = Int(r.u32()), step = r.u32(), rate = Int(r.u32())
                guard index < 31, let l = vertexDescriptor.layouts[index] else { continue }
                l.stride = stride; l.stepFunction = cast(step, to: MTLVertexStepFunction.self); l.stepRate = rate
            }
            for _ in 0 ..< attributes {
                let index = Int(r.u32()), attributeFormat = r.u32(), offset = Int(r.u32()), bufferIndex = Int(r.u32())
                guard index < 31, let a = vertexDescriptor.attributes[index] else { continue }
                a.format = cast(attributeFormat, to: MTLVertexFormat.self); a.offset = offset; a.bufferIndex = bufferIndex
            }
            if hasVertexDescriptor { d.vertexDescriptor = vertexDescriptor }
            do {
                var reflection: MTLRenderPipelineReflection?
                objects[id] = try device.makeRenderPipelineState(descriptor: d, options: [.bindingInfo], reflection: &reflection)
                if let reflection {
                    // what its shaders read, for the check at each draw (METALHOST_CHECK)
                    var wanted: [String] = []
                    var writes: Set<String> = []
                    for (stage, bindings) in [("v", reflection.vertexBindings), ("f", reflection.fragmentBindings)] {
                        for b in bindings where b.isUsed {
                            if b.type == .texture, b.access != .readOnly { writes.insert("\(stage)t\(b.index)") }
                            let kind = b.type == .texture ? "t" : b.type == .sampler ? "s" : b.type == .buffer ? "" : "?\(b.type.rawValue):"
                            wanted.append("\(stage)\(kind)\(b.index)")
                            bindingNames["\(id):\(stage)\(kind)\(b.index)"] = b.name
                        }
                    }
                    needs[id] = wanted
                    shaderWrites[id] = writes
                }
                names[id] = (names[vertex] ?? "?") + "+" + (names[fragment] ?? "-")
                w.i32(0); w.u32(0); w.text("")
            } catch { w.i32(-1); w.u32(0); w.text("\(error)") }
            reply(operation, sequence, w)
        case 20: // DSS_NEW
            let id = r.u64()
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = cast(r.u32(), to: MTLCompareFunction.self)
            d.isDepthWriteEnabled = r.u32() != 0
            for face in 0 ..< 2 {
                let enabled = r.u32(), compare = r.u32(), stencilFail = r.u32(), depthFail = r.u32(), pass = r.u32(), readMask = r.u32(), writeMask = r.u32()
                _ = r.u32()
                guard enabled != 0 else { continue }
                let s = MTLStencilDescriptor()
                s.stencilCompareFunction = cast(compare, to: MTLCompareFunction.self)
                s.stencilFailureOperation = cast(stencilFail, to: MTLStencilOperation.self); s.depthFailureOperation = cast(depthFail, to: MTLStencilOperation.self)
                s.depthStencilPassOperation = cast(pass, to: MTLStencilOperation.self)
                s.readMask = readMask; s.writeMask = writeMask
                if face == 0 { d.frontFaceStencil = s } else { d.backFaceStencil = s }
            }
            let made = device.makeDepthStencilState(descriptor: d)
            if let made { objects[id] = made }
            w.i32(made == nil ? -1 : 0); w.u32(0)
            reply(operation, sequence, w)
        default:
            complain("operation \(operation) is not built (\(payload.count) bytes)")
            if sequence != 0 { w.i32(-1); w.u32(0); reply(operation, sequence, w) }
        }
    }

    // MARK: Command buffers

    // A texture is used by the command buffer being built: one over a buffer's bytes is given them first
    func use(_ id: UInt64, writes: Bool) -> MTLTexture? {
        if writes || (hexing && replaying) || dumpReads { drawn.insert(id) } // (a replay's examined command buffer: what it reads is dumped too)
        guard let t = texture(id) else { return nil }
        // (a view's bytes are its texture's: taken for one of its own, a view of a mask the GPU had just drawn was
        // given the program's zeros again, into the mask itself, and an icon's shadow was not drawn)
        let id = roots[id] ?? id
        if let link = links[id], let backing = buffer(link.buffer), let t = texture(id) {
            // (what the GPU has drawn into is the GPU's from then on: the program's bytes for it are older. Given
            // them again, an icon's distance field, drawn in one command buffer and sampled in a later one, was
            // zeros when sampled, and its highlights and shadow were not drawn.)
            if !uploaded.contains(id), !gpuOwned.contains(id) {
                uploaded.insert(id)
                let rows = t.height, needed = link.offset + link.bytesPerRow * rows
                if link.bytesPerRow > 0, needed <= backing.length, t.textureType == .type2D, t.sampleCount == 1 {
                    t.replace(region: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0, withBytes: backing.contents() + link.offset, bytesPerRow: link.bytesPerRow)
                }
            }
            if writes { written.insert(id); gpuOwned.insert(id); touch(link.buffer) }
        }
        return t
    }

    // A buffer the command buffer may write: as it is now, to say afterwards what changed
    /// A texture a shader may write where it is bound (not a pass's attachment): what the GPU leaves in it goes back
    /// to the program's bytes as an attachment's does. (SwiftUI's renderer writes a tinted icon's artwork into a
    /// surface from a fragment shader and reads the surface back; not copied back, the artwork was missing.)
    func wrote(_ id: UInt64) {
        drawn.insert(id)
        let id = roots[id] ?? id
        if let link = links[id] { written.insert(id); gpuOwned.insert(id); touch(link.buffer) }
    }
    func wroteBound(_ pipeline: UInt64, all: Bool) {
        for (slot, id) in boundTextures where all || shaderWrites[pipeline]?.contains(slot) == true { wrote(id) }
    }

    func touch(_ id: UInt64) {
        guard before[id] == nil, let b = buffer(id) else { return }
        before[id] = Data(bytes: b.contents(), count: b.length)
    }

    func attachment(_ r: inout Reader, _ a: MTLRenderPassAttachmentDescriptor) -> [Double] {
        let id = r.u64()
        let level = Int(r.u32()), slice = Int(r.u32()), plane = Int(r.u32()), load = r.u32(), store = r.u32()
        _ = r.u32()
        let clear = [r.f64(), r.f64(), r.f64(), r.f64()]
        let resolve = r.u64()
        let resolveLevel = Int(r.u32()), resolveSlice = Int(r.u32())
        guard id != 0, let t = use(id, writes: true) else { return clear }
        if t.label == nil { t.label = String(id, radix: 16) }
        if resolve != 0, let into = texture(resolve), into.label == nil { into.label = String(resolve, radix: 16) }
        a.texture = t; a.level = level; a.slice = slice; a.depthPlane = plane
        a.loadAction = cast(load, to: MTLLoadAction.self); a.storeAction = cast(store, to: MTLStoreAction.self)
        if hexing, replaying, a.storeAction == .dontCare { a.storeAction = .store } // (to look at what a pass keeps only while it draws)
        if resolve != 0, let into = use(resolve, writes: true) { a.resolveTexture = into; a.resolveLevel = resolveLevel; a.resolveSlice = resolveSlice }
        return clear
    }

    func commit(_ r: inout Reader) {
        let queueID = r.u64(), id = r.u64()
        let count = Int(r.u32())
        _ = r.u32()
        // METALHOST_ONLY=<n>: of a replay, only the command buffers of the program numbered n (the others' drawing,
        // a desktop's that hangs the GPU for seconds, is not what is being looked at)
        if let only = ProcessInfo.processInfo.environment["METALHOST_ONLY"].flatMap({ UInt64($0) }), id >> 40 != only { dumped += 1; return }
        guard let queue = objects[queueID] as? MTLCommandQueue, let commands = queue.makeCommandBuffer() else {
            done(id, status: 5, error: 1, start: 0, end: 0)
            return
        }
        before = [:]; uploaded = []; written = []; drawn = []
        story = []
        hexing = ProcessInfo.processInfo.environment["METALHOST_HEX"] == String(id, radix: 16)
        draws = 0
        commandBufferNow = id
        drawLimit = hexing ? ProcessInfo.processInfo.environment["METALHOST_LIMIT"].flatMap { Int($0) } ?? Int.max : Int.max
        var blit: MTLBlitCommandEncoder?
        var render: MTLRenderCommandEncoder?
        var compute: MTLComputeCommandEncoder?
        func end() { blit?.endEncoding(); blit = nil; render?.endEncoding(); render = nil; compute?.endEncoding(); compute = nil }
        func blitter() -> MTLBlitCommandEncoder? {
            if blit == nil { end(); blit = commands.makeBlitCommandEncoder() }
            return blit
        }
        for _ in 0 ..< count {
            let kind = r.u32(), size = Int(r.u32())
            var c = Reader(r.bytes(size))
            say("  command \(kind), \(size) bytes")
            switch kind {
            case 1: // COPY_BB
                let source = c.u64(), sourceOffset = c.int(), destination = c.u64(), destinationOffset = c.int(), length = c.int()
                if let from = buffer(source), let to = buffer(destination) {
                    touch(destination)
                    blitter()?.copy(from: from, sourceOffset: sourceOffset, to: to, destinationOffset: destinationOffset, size: length)
                }
            case 2: // COPY_BT
                let source = c.u64(), sourceOffset = c.int(), bytesPerRow = c.int(), bytesPerImage = c.int()
                let w = c.int(), h = c.int(), d = c.int(), destination = c.u64()
                let slice = Int(c.u32()), level = Int(c.u32()), x = c.int(), y = c.int(), z = c.int(), options = c.u64()
                if let from = buffer(source), let to = use(destination, writes: true) {
                    blitter()?.copy(from: from, sourceOffset: sourceOffset, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: bytesPerImage, sourceSize: MTLSize(width: w, height: h, depth: max(1, d)),
                                    to: to, destinationSlice: slice, destinationLevel: level, destinationOrigin: MTLOrigin(x: x, y: y, z: z), options: MTLBlitOption(rawValue: UInt(options)))
                }
            case 3: // COPY_TB
                let source = c.u64()
                let slice = Int(c.u32()), level = Int(c.u32()), x = c.int(), y = c.int(), z = c.int(), w = c.int(), h = c.int(), d = c.int()
                let destination = c.u64(), destinationOffset = c.int(), bytesPerRow = c.int(), bytesPerImage = c.int(), options = c.u64()
                if let from = use(source, writes: false), let to = buffer(destination) {
                    touch(destination)
                    blitter()?.copy(from: from, sourceSlice: slice, sourceLevel: level, sourceOrigin: MTLOrigin(x: x, y: y, z: z), sourceSize: MTLSize(width: w, height: h, depth: max(1, d)),
                                    to: to, destinationOffset: destinationOffset, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerImage, options: MTLBlitOption(rawValue: UInt(options)))
                }
            case 4: // COPY_TT
                let source = c.u64()
                let slice = Int(c.u32()), level = Int(c.u32()), x = c.int(), y = c.int(), z = c.int(), w = c.int(), h = c.int(), d = c.int()
                let destination = c.u64()
                let toSlice = Int(c.u32()), toLevel = Int(c.u32()), toX = c.int(), toY = c.int(), toZ = c.int()
                if let from = use(source, writes: false), let to = use(destination, writes: true) {
                    blitter()?.copy(from: from, sourceSlice: slice, sourceLevel: level, sourceOrigin: MTLOrigin(x: x, y: y, z: z), sourceSize: MTLSize(width: w, height: h, depth: max(1, d)),
                                    to: to, destinationSlice: toSlice, destinationLevel: toLevel, destinationOrigin: MTLOrigin(x: toX, y: toY, z: toZ))
                }
            case 5: // FILL
                let target = c.u64(), start = c.int(), length = c.int(), value = c.u32()
                if let b = buffer(target) { touch(target); blitter()?.fill(buffer: b, range: start ..< start + length, value: UInt8(truncatingIfNeeded: value)) }
            case 6: // MIPMAPS
                if let t = use(c.u64(), writes: true) { blitter()?.generateMipmaps(for: t) }
            case 7: // RENDER_PASS
                end()
                let pass = MTLRenderPassDescriptor()
                for i in 0 ..< 8 {
                    let clear = attachment(&c, pass.colorAttachments[i])
                    pass.colorAttachments[i].clearColor = MTLClearColor(red: clear[0], green: clear[1], blue: clear[2], alpha: clear[3])
                }
                let depthClear = attachment(&c, pass.depthAttachment)
                pass.depthAttachment.clearDepth = depthClear[0]
                let stencilClear = attachment(&c, pass.stencilAttachment)
                pass.stencilAttachment.clearStencil = UInt32(max(0, stencilClear[1]))
                let width = c.int(), height = c.int(), layers = c.int(), samples = c.int()
                if width != 0 { pass.renderTargetWidth = width }
                if height != 0 { pass.renderTargetHeight = height }
                if layers != 0 { pass.renderTargetArrayLength = layers }
                if samples != 0 { pass.defaultRasterSampleCount = samples }
                render = commands.makeRenderCommandEncoder(descriptor: pass)
                bound = []; current = [:]; boundTextures = [:]; pipelineNow = 0
                story.append("pass " + (0 ..< 8).compactMap { i in pass.colorAttachments[i].texture.map { "c\(i)=\($0.label ?? "") \($0.width)x\($0.height) format \($0.pixelFormat.rawValue) s\($0.sampleCount) load \(pass.colorAttachments[i].loadAction.rawValue) store \(pass.colorAttachments[i].storeAction.rawValue)\(pass.colorAttachments[i].resolveTexture.map { " resolve " + ($0.label ?? "") } ?? "")" } }.joined(separator: ", ")
                             + (pass.depthAttachment.texture != nil ? " depth" : "") + (pass.stencilAttachment.texture != nil ? " stencil" : ""))
            case 10: // CS_BEGIN
                end()
                compute = commands.makeComputeCommandEncoder(dispatchType: c.u32() == 1 ? .concurrent : .serial)
                boundTextures = [:]; pipelineNow = 0
            case 11:
                let pipeline = c.u64()
                story.append("compute " + (names[pipeline] ?? "?"))
                pipelineNow = pipeline
                if let state = objects[pipeline] as? MTLComputePipelineState { compute?.setComputePipelineState(state) }
            case 12:
                let id = c.u64(), offset = c.int(), index = Int(c.u32())
                if id != 0 { touch(id) }
                compute?.setBuffer(buffer(id), offset: offset, index: index)
            case 13:
                let index = Int(c.u32()), length = Int(c.u32())
                let bytes = c.bytes(length)
                bytes.withUnsafeBytes { if let base = $0.baseAddress { compute?.setBytes(base, length: length, index: index) } }
            case 14:
                let id = c.u64(), index = Int(c.u32())
                let t = id == 0 ? nil : use(id, writes: false)
                boundTextures["t\(index)"] = id == 0 ? nil : id
                story.append("t\(index)=\(String(id, radix: 16)) \(t.map { "\($0.width)x\($0.height) f\($0.pixelFormat.rawValue)" } ?? "none")")
                compute?.setTexture(t, index: index)
            case 15:
                let id = c.u64(), index = Int(c.u32()), hasClamps = c.u32() != 0, low = c.f32(), high = c.f32()
                let sampler = objects[id] as? MTLSamplerState
                if hasClamps, let sampler { compute?.setSamplerState(sampler, lodMinClamp: low, lodMaxClamp: high, index: index) }
                else { compute?.setSamplerState(sampler, index: index) }
            case 16:
                let length = Int(c.u32()), index = Int(c.u32())
                compute?.setThreadgroupMemoryLength(length, index: index)
            case 17:
                let threadgroups = c.u32() == 1
                _ = c.u32()
                let grid = MTLSize(width: c.int(), height: c.int(), depth: c.int()), group = MTLSize(width: c.int(), height: c.int(), depth: c.int())
                story.append("dispatch \(threadgroups ? "groups" : "threads") \(grid.width)x\(grid.height)x\(grid.depth) of \(group.width)x\(group.height)x\(group.depth)")
                wroteBound(pipelineNow, all: shaderWrites[pipelineNow] == nil)
                if threadgroups { compute?.dispatchThreadgroups(grid, threadsPerThreadgroup: group) } else { compute?.dispatchThreads(grid, threadsPerThreadgroup: group) }
            case 18: compute?.memoryBarrier(scope: MTLBarrierScope(rawValue: UInt(c.u64() & 3))) // (buffers and textures: all a compute pass has)
            case 19, 49: break // (a resource is used: nothing to tell Metal beyond its being bound)
            case 20, 48: end()
            case 21:
                let offset = c.int(), index = Int(c.u32())
                compute?.setBufferOffset(offset, index: index)
            case 22:
                let indirect = c.u64(), offset = c.int()
                let group = MTLSize(width: c.int(), height: c.int(), depth: c.int())
                wroteBound(pipelineNow, all: shaderWrites[pipelineNow] == nil)
                if let b = buffer(indirect) { compute?.dispatchThreadgroups(indirectBuffer: b, indirectBufferOffset: offset, threadsPerThreadgroup: group) }
            case 23:
                let width = Int(c.u32()), height = Int(c.u32())
                compute?.setImageblockWidth(width, height: height)
            case 30:
                let pipeline = c.u64()
                story.append("render " + (names[pipeline] ?? "?"))
                pipelineNow = pipeline
                if let state = objects[pipeline] as? MTLRenderPipelineState { render?.setRenderPipelineState(state) }
            case 31:
                let id = c.u64(), offset = c.int(), stage = c.u32(), index = Int(c.u32())
                current["\(stage == 0 ? "v" : "f")\(index)"] = (id, offset)
                if buffer(id) != nil { bound.insert("\(stage == 0 ? "v" : "f")\(index)") } else { bound.remove("\(stage == 0 ? "v" : "f")\(index)") }
                story.append("\(stage == 0 ? "v" : "f")\(index)=\(String(id, radix: 16))+\(offset)/\(buffer(id)?.length ?? -1)")
                if stage == 0 { render?.setVertexBuffer(buffer(id), offset: offset, index: index) } else { render?.setFragmentBuffer(buffer(id), offset: offset, index: index) }
            case 32:
                let stage = c.u32(), index = Int(c.u32()), length = Int(c.u32())
                _ = c.u32()
                let bytes = c.bytes(length)
                bytes.withUnsafeBytes {
                    guard let base = $0.baseAddress else { return }
                    bound.insert("\(stage == 0 ? "v" : "f")\(index)")
                    story.append("\(stage == 0 ? "v" : "f")\(index)=bytes \(length)")
                    if stage == 0 { render?.setVertexBytes(base, length: length, index: index) } else { render?.setFragmentBytes(base, length: length, index: index) }
                }
            case 33:
                let id = c.u64(), stage = c.u32(), index = Int(c.u32())
                let t = id == 0 ? nil : use(id, writes: false)
                boundTextures["\(stage == 0 ? "vt" : "ft")\(index)"] = id == 0 ? nil : id
                if t != nil { bound.insert("\(stage == 0 ? "vt" : "ft")\(index)") } else { bound.remove("\(stage == 0 ? "vt" : "ft")\(index)") }
                story.append("\(stage == 0 ? "vt" : "ft")\(index)=\(String(id, radix: 16)) \(t.map { "\($0.width)x\($0.height) f\($0.pixelFormat.rawValue) m\($0.mipmapLevelCount) s\($0.sampleCount)" } ?? "none")")
                if stage == 0 { render?.setVertexTexture(t, index: index) } else { render?.setFragmentTexture(t, index: index) }
            case 34:
                let id = c.u64(), stage = c.u32(), index = Int(c.u32()), hasClamps = c.u32() != 0, low = c.f32(), high = c.f32()
                let sampler = objects[id] as? MTLSamplerState
                if sampler != nil { bound.insert("\(stage == 0 ? "vs" : "fs")\(index)") } else { bound.remove("\(stage == 0 ? "vs" : "fs")\(index)") }
                if hasClamps, let sampler {
                    if stage == 0 { render?.setVertexSamplerState(sampler, lodMinClamp: low, lodMaxClamp: high, index: index) }
                    else { render?.setFragmentSamplerState(sampler, lodMinClamp: low, lodMaxClamp: high, index: index) }
                } else if stage == 0 { render?.setVertexSamplerState(sampler, index: index) } else { render?.setFragmentSamplerState(sampler, index: index) }
            case 35:
                let offset = c.int(), stage = c.u32(), index = Int(c.u32())
                story.append("\(stage == 0 ? "v" : "f")\(index)+=\(offset)")
                if let was = current["\(stage == 0 ? "v" : "f")\(index)"] { current["\(stage == 0 ? "v" : "f")\(index)"] = (was.0, offset) }
                if stage == 0 { render?.setVertexBufferOffset(offset, index: index) } else { render?.setFragmentBufferOffset(offset, index: index) }
            case 36: render?.setViewport(MTLViewport(originX: c.f64(), originY: c.f64(), width: c.f64(), height: c.f64(), znear: c.f64(), zfar: c.f64()))
            case 37: render?.setScissorRect(MTLScissorRect(x: c.int(), y: c.int(), width: c.int(), height: c.int()))
            case 38: render?.setCullMode(cast(c.u32(), to: MTLCullMode.self))
            case 39: render?.setFrontFacing(cast(c.u32(), to: MTLWinding.self))
            case 40: render?.setTriangleFillMode(cast(c.u32(), to: MTLTriangleFillMode.self))
            case 41: render?.setDepthBias(c.f32(), slopeScale: c.f32(), clamp: c.f32())
            case 42: render?.setStencilReferenceValues(front: c.u32(), back: c.u32())
            case 43: render?.setBlendColor(red: c.f32(), green: c.f32(), blue: c.f32(), alpha: c.f32())
            case 44: render?.setDepthStencilState(objects[c.u64()] as? MTLDepthStencilState)
            case 45: render?.setDepthClipMode(cast(c.u32(), to: MTLDepthClipMode.self))
            case 46:
                let primitive = cast(c.u32(), to: MTLPrimitiveType.self), start = Int(c.u32()), vertices = Int(c.u32()), instances = Int(c.u32()), base = Int(c.u32())
                patch(); missing(); hex(); wroteBound(pipelineNow, all: false)
                story.append("draw \(primitive.rawValue) \(start)+\(vertices) x\(instances) base \(base)")
                draws += 1
                if draws <= drawLimit { render?.drawPrimitives(type: primitive, vertexStart: start, vertexCount: vertices, instanceCount: max(1, instances), baseInstance: base) }
            case 47:
                let primitive = cast(c.u32(), to: MTLPrimitiveType.self), indices = Int(c.u32()), type = cast(c.u32(), to: MTLIndexType.self), instances = Int(c.u32())
                let indexBuffer = c.u64(), offset = c.int(), baseVertex = Int(c.i32()), baseInstance = Int(c.u32())
                patch(); missing(); hex(); wroteBound(pipelineNow, all: false)
                story.append("indexed \(primitive.rawValue) \(indices) type \(type.rawValue) x\(instances) in \(String(indexBuffer, radix: 16))+\(offset)/\(buffer(indexBuffer)?.length ?? -1) base \(baseVertex) \(baseInstance)")
                draws += 1
                if draws <= drawLimit, let b = buffer(indexBuffer) {
                    render?.drawIndexedPrimitives(type: primitive, indexCount: indices, indexType: type, indexBuffer: b, indexBufferOffset: offset,
                                                  instanceCount: max(1, instances), baseVertex: baseVertex, baseInstance: baseInstance)
                }
            default:
                complain("command \(kind) of a command buffer is not built")
            }
        }
        end()
        commands.commit()
        commands.waitUntilCompleted()
        // What it wrote, back to where the program reads it: textures over a buffer's bytes into those bytes, then
        // every buffer it may have written, as far as it changed
        for id in written {
            guard let t = texture(id), let link = links[id], let backing = buffer(link.buffer), t.textureType == .type2D, t.sampleCount == 1,
                  link.bytesPerRow > 0, link.offset + link.bytesPerRow * t.height <= backing.length else { continue }
            t.getBytes(backing.contents() + link.offset, bytesPerRow: link.bytesPerRow, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
        }
        let page = 16384
        for (id, old) in before {
            guard let b = buffer(id), b.length == old.count else { continue }
            let now = b.contents()
            old.withUnsafeBytes { was in
                var start = -1, at = 0
                while at < b.length {
                    let n = min(page, b.length - at)
                    let same = memcmp(was.baseAddress! + at, now + at, n) == 0
                    if !same, start < 0 { start = at }
                    if (same || at + n >= b.length), start >= 0 {
                        let stop = same ? at : at + n
                        var w = Writer()
                        w.u64(id); w.u64(UInt64(start)); w.u64(UInt64(stop - start)); w.data.append(Data(bytes: now + start, count: stop - start))
                        wire.send(102, 0, w.data)
                        start = -1
                    }
                    at += n
                }
            }
        }
        before = [:]
        // METALHOST_DUMP=<directory>: every texture this command buffer may have written, as raw bytes
        // (<command buffer>-<texture>-<width>x<height>-f<format>.raw), for looking at a drawing pass by pass
        if let directory = ProcessInfo.processInfo.environment["METALHOST_DUMP"], commands.error == nil, hexing || ProcessInfo.processInfo.environment["METALHOST_HEX"] == nil {
            for id in drawn.sorted() {
                guard let t = texture(id), t.textureType == .type2D, t.sampleCount == 1, t.storageMode != .private, t.width >= 64, t.width <= 1280 else { continue }
                let size: Int
                switch t.pixelFormat.rawValue {
                case 1, 10: size = 1
                case 65, 70, 71, 80, 81, 90, 55: size = 4
                case 115, 105, 110: size = 8
                case 125: size = 16
                default: continue
                }
                var bytes = [UInt8](repeating: 0, count: t.width * t.height * size)
                t.getBytes(&bytes, bytesPerRow: t.width * size, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
                FileManager.default.createFile(atPath: "\(directory)/\(String(format: "%05d", dumped))-\(String(id, radix: 16))-\(t.width)x\(t.height)-f\(t.pixelFormat.rawValue).raw", contents: Data(bytes))
            }
        }
        dumped += 1
        if hexing, replaying { complain("story \(String(id, radix: 16)): \(story.joined(separator: "; "))"); exit(0) } // (a replay is for that one)
        if ProcessInfo.processInfo.environment["METALHOST_STORIES"] != nil { complain("story \(dumped) \(String(id, radix: 16)) status \(commands.status.rawValue): \(story.joined(separator: "; "))") }
        if let error = commands.error {
            complain("command buffer \(String(id, radix: 16)): \(error.localizedDescription): \(story.joined(separator: "; "))")
            // (a queue whose command buffer hung the GPU has its later ones ignored: a new one in its place)
            objects[queueID] = device.makeCommandQueue()
        }
        done(id, status: UInt32(commands.status.rawValue), error: UInt32((commands.error as NSError?)?.code ?? 0), start: commands.gpuStartTime, end: commands.gpuEndTime)
    }

    /// A draw whose shaders read what the pass has not bound: said once for each pipeline and set of bindings.
    func missing() {
        guard check, let wanted = needs[pipelineNow] else { return }
        let absent = wanted.filter { !bound.contains($0) }
        guard !absent.isEmpty else { return }
        let line = "pipeline \(names[pipelineNow] ?? "?") draws without " + absent.map { "\($0) (\(bindingNames["\(pipelineNow):\($0)"] ?? "?"))" }.joined(separator: ", ") + "; bound: " + bound.sorted().joined(separator: " ")
        if told.insert(line).inserted { complain(line) }
    }

    func done(_ id: UInt64, status: UInt32, error: UInt32, start: Double, end: Double) {
        var w = Writer()
        w.u64(id); w.u32(status); w.u32(error); w.f64(start); w.f64(end)
        wire.send(100, 0, w.data)
    }
}

// MARK: Main

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)
let arguments = CommandLine.arguments
var fd: Int32 = -1
var replaying = false
if arguments.count == 3, arguments[1] == "--connect" { fd = dial(arguments[2]) }
else if arguments.count == 3, arguments[1] == "--replay" { fd = open(arguments[2], O_RDONLY); replaying = true }
else if arguments.count == 3, arguments[1] == "--listen", let port = UInt16(arguments[2]) { fd = listen(on: port) }
else { complain("usage: metalhost --connect <host>:<port> | --listen <port> | --replay <file>"); exit(2) }
guard fd >= 0 else { complain("no connection"); exit(1) }
guard let device = MTLCreateSystemDefaultDevice() else { complain("no Metal device"); exit(1) }
print("metalhost: \(device.name), connected")
let wire = Wire(fd: fd)
wire.silent = replaying
let record = ProcessInfo.processInfo.environment["METALHOST_RECORD"].flatMap { path -> FileHandle? in
    FileManager.default.createFile(atPath: path, contents: nil)
    return FileHandle(forWritingAtPath: path)
}
let host = Host(device: device, wire: wire)
while let header = wire.read(16) {
    var h = Reader(header)
    let operation = h.u32(), size = Int(h.u32()), sequence = h.u64()
    guard let payload = size == 0 ? Data() : wire.read(size) else { break }
    say("operation \(operation), \(size) bytes, sequence \(sequence)")
    if let record { record.write(header); record.write(payload) }
    autoreleasepool { host.handle(operation, sequence, payload) }
}
print("metalhost: the connection closed")
