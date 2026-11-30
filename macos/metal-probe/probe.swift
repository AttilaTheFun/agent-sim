import Metal
import Foundation

let stage = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "device"
guard let device = MTLCreateSystemDefaultDevice() else { print("no device"); exit(1) }
print("device:", device.name)
if stage == "device" { exit(0) }
let queue = device.makeCommandQueue()!
print("queue made")
if stage == "queue" { exit(0) }
let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
descriptor.usage = [.renderTarget, .shaderRead]
descriptor.storageMode = .shared
let texture = device.makeTexture(descriptor: descriptor)!
print("texture made")
if stage == "texture" { exit(0) }
let pass = MTLRenderPassDescriptor()
pass.colorAttachments[0].texture = texture
pass.colorAttachments[0].loadAction = .clear
pass.colorAttachments[0].clearColor = MTLClearColor(red: 1, green: 0.5, blue: 0.25, alpha: 1)
pass.colorAttachments[0].storeAction = .store
let commands = queue.makeCommandBuffer()!
let encoder = commands.makeRenderCommandEncoder(descriptor: pass)!
encoder.endEncoding()
commands.commit()
commands.waitUntilCompleted()
print("commands done, status", commands.status.rawValue)
var bytes = [UInt8](repeating: 0, count: 64 * 64 * 4)
texture.getBytes(&bytes, bytesPerRow: 64 * 4, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
print("first pixel (BGRA):", bytes[0], bytes[1], bytes[2], bytes[3])
