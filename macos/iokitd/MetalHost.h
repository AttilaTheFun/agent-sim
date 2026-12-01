// The GPU's host: where Metal's commands are executed. A virtual Mac's paravirtual GPU hands them to the Mac that
// hosts it; here they go to mtlvk, x86Sim's Metal on Vulkan (Mesa's lavapipe without a GPU), which the iOS phones
// draw with too, over its own wire protocol, VKMTL (x86Sim's host/metalhostd/vkmtl_proto.h): a Unix socket, one
// message after another as {u32 operation, u32 size, u64 sequence} and that many bytes, replies with the request's
// sequence and the operation's top bit set, events (a command buffer is done) in between, and the memory of
// buffers as descriptors beside their message. The socket's path is in IOKITD_MTLVK_SOCKET (macos/boot.sh starts
// an mtlvk for the boot); without it nothing is drawn and command buffers are only said to be done.
#ifndef AGENT_SIM_METAL_HOST_H
#define AGENT_SIM_METAL_HOST_H

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <vector>

namespace vkmtl
{
enum : uint32_t
{
	kReply = 0x80000000u,
	kHello = 1, kBufferNew = 2, kObjectDelete = 3, kTextureNew = 4, kTextureReplace = 5, kTextureGetBytes = 6, kQueueNew = 7, kCommit = 8, kSync = 14,
	kLibraryNew = 15, kFunctionNew = 16, kSamplerNew = 18, kRenderPipelineNew = 19, kDepthStencilNew = 20, kTextureNewOverBuffer = 21, kTextureView = 22,
	kEventCommandBufferDone = 100,
	kBlitTextureToBuffer = 3, kBlitTextureToTexture = 4, kBlitMipmaps = 6,
	kCommandRenderPass = 7, kRenderPipeline = 30, kRenderBuffer = 31, kRenderBytes = 32, kRenderTexture = 33, kRenderSampler = 34,
	kRenderBufferOffset = 35, kRenderViewport = 36, kRenderScissor = 37, kRenderCull = 38, kRenderWinding = 39, kRenderDraw = 46,
	kRenderDrawIndexed = 47, kRenderEnd = 48, kRenderDepthStencil = 44, kRenderStencilReference = 42, kRenderBlendColor = 43,
	// a compute pipeline (what is asked: its ID, its function's, the most threads of a threadgroup or 0, whether a
	// threadgroup is a multiple of the execution width; answered: a status, then the execution width, the most threads
	// of a threadgroup and the static threadgroup memory's length), and a compute pass's commands
	kComputePipelineNew = 17,
	kComputeBegin = 10, kComputePipeline = 11, kComputeBuffer = 12, kComputeBytes = 13, kComputeTexture = 14, kComputeSampler = 15,
	kComputeThreadgroupMemory = 16, kComputeDispatch = 17, kComputeBarrier = 18, kComputeEnd = 20, kComputeBufferOffset = 21, kComputeImageblockSize = 23,
};

struct Header { uint32_t operation, size; uint64_t sequence; };

struct TextureDescription
{
	uint32_t textureType, pixelFormat;
	uint64_t width, height, depth;
	uint32_t mipmapLevelCount, sampleCount;
	uint64_t arrayLength, resourceOptions, usage;
	uint32_t swizzle, allowGPUOptimizedContents;
};

// (VKMTL_RPS_NEW: a render pipeline, then its vertex layouts and attributes)
struct ColorAttachment { uint32_t pixelFormat, blendingEnabled, sourceRGB, destinationRGB, rgbOperation, sourceAlpha, destinationAlpha, alphaOperation, writeMask, pad; };
struct RenderPipeline
{
	uint64_t vertexFunction, fragmentFunction;
	ColorAttachment color[8];
	uint32_t depthFormat, stencilFormat, rasterSampleCount, alphaToCoverage, alphaToOne, rasterizationEnabled;
	uint32_t inputPrimitiveTopology, hasVertexDescriptor, layouts, attributes;
};
struct Sampler
{
	uint32_t minFilter, magFilter, mipFilter, sAddress, tAddress, rAddress, borderColor, normalized;
	float lodMinClamp, lodMaxClamp;
	uint32_t lodAverage, maxAnisotropy, compareFunction, supportArgumentBuffers;
};
struct Stencil { uint32_t enabled, compare, stencilFail, depthFail, depthStencilPass, readMask, writeMask, pad; };
struct DepthStencil { uint32_t depthCompare, depthWrite; Stencil front, back; };
struct VertexLayout { uint32_t index, stride, stepFunction, stepRate; };
struct VertexAttribute { uint32_t index, format, offset, bufferIndex; };

struct Attachment
{
	uint64_t texture;
	uint32_t level, slice, depthPlane, loadAction, storeAction, pad;
	double clear[4];
	uint64_t resolveTexture;
	uint32_t resolveLevel, resolveSlice;
};

struct Pass
{
	Attachment color[8], depth, stencil;
	uint64_t renderTargetWidth, renderTargetHeight, renderTargetArrayLength, defaultRasterSampleCount;
};

// Bytes of a message, written one field after another
struct Writer
{
	std::vector<uint8_t> bytes;
	Writer& put(const void* data, size_t size) { bytes.insert(bytes.end(), (const uint8_t*) data, (const uint8_t*) data + size); return *this; }
	Writer& u32(uint32_t v) { return put(&v, 4); }
	Writer& u64(uint64_t v) { return put(&v, 8); }
	// a command of a command buffer: its kind, its size, its bytes
	Writer& command(uint32_t kind, const void* data, uint32_t size) { u32(kind); u32(size); return put(data, size); }
};
}

class MetalHost
{
public:
	// the one connection of this iokitd (null: no host)
	static MetalHost* shared()
	{
		static MetalHost* host;
		static bool tried;
		if (!tried)
		{
			tried = true;
			const char* path = getenv("IOKITD_MTLVK_SOCKET");
			if (path && *path)
			{
				MetalHost* made = new MetalHost();
				if (made->connectTo(path))
					host = made;
				else
					delete made;
			}
		}
		return host;
	}

	// IDs of the host's objects: each connection of a program has its own range
	uint64_t newClient() { return ++m_clients << 40; }

	// A message without an answer (they are handled in order)
	bool send(uint32_t operation, const std::vector<uint8_t>& payload, int fd = -1) { return write(operation, 0, payload, fd); }

	// A message and its answer (events that come before it are kept for waitDone)
	bool call(uint32_t operation, const std::vector<uint8_t>& payload, std::vector<uint8_t>* answer, int fd = -1)
	{
		uint64_t sequence = ++m_sequence;
		if (!write(operation, sequence, payload, fd))
			return false;
		for (;;)
		{
			vkmtl::Header header;
			std::vector<uint8_t> body;
			if (!read(&header, &body))
				return false;
			if (header.operation == (operation | vkmtl::kReply) && header.sequence == sequence)
			{
				if (answer)
					*answer = body;
				return true;
			}
			event(header, body);
		}
	}

	// Until the host says a command buffer is done: its status (MTLCommandBufferStatus; 4 is completed)
	uint32_t waitDone(uint64_t commandBuffer)
	{
		for (;;)
		{
			auto done = m_done.find(commandBuffer);
			if (done != m_done.end())
			{
				uint32_t status = done->second;
				m_done.erase(done);
				return status;
			}
			vkmtl::Header header;
			std::vector<uint8_t> body;
			if (!read(&header, &body))
				return 5; // (error)
			event(header, body);
		}
	}

private:
	int m_socket = -1;
	uint64_t m_sequence = 0, m_clients = 0;
	std::map<uint64_t, uint32_t> m_done;

	bool connectTo(const char* path)
	{
		m_socket = socket(AF_UNIX, SOCK_STREAM, 0);
		if (m_socket < 0)
			return false;
		struct sockaddr_un address = {};
		address.sun_family = AF_UNIX;
		strncpy(address.sun_path, path, sizeof(address.sun_path) - 1);
		if (connect(m_socket, (struct sockaddr*) &address, sizeof(address)) != 0)
		{
			fprintf(stderr, "iokitd: no Metal host at %s\n", path);
			close(m_socket);
			m_socket = -1;
			return false;
		}
		vkmtl::Writer hello;
		hello.u32(1).u32((uint32_t) getpid());
		std::vector<uint8_t> answer;
		if (!call(vkmtl::kHello, hello.bytes, &answer))
			return false;
		fprintf(stderr, "iokitd: Metal host at %s: %.*s\n", path, answer.size() > 32 ? (int) (answer.size() - 32) : 0,
			answer.size() > 32 ? (const char*) answer.data() + 32 : "");
		return true;
	}

	void event(const vkmtl::Header& header, const std::vector<uint8_t>& body)
	{
		if (header.operation == vkmtl::kEventCommandBufferDone && body.size() >= 12)
		{
			uint64_t commandBuffer;
			uint32_t status;
			memcpy(&commandBuffer, body.data(), 8);
			memcpy(&status, body.data() + 8, 4);
			m_done[commandBuffer] = status;
		}
	}

	bool write(uint32_t operation, uint64_t sequence, const std::vector<uint8_t>& payload, int fd)
	{
		if (m_socket < 0)
			return false;
		vkmtl::Header header = { operation, (uint32_t) payload.size(), sequence };
		std::vector<uint8_t> message(sizeof(header) + payload.size());
		memcpy(message.data(), &header, sizeof(header));
		if (!payload.empty())
			memcpy(message.data() + sizeof(header), payload.data(), payload.size());
		size_t sent = 0;
		if (fd >= 0)
		{
			// (the descriptor goes with the message's first bytes)
			struct iovec piece = { message.data(), message.size() };
			char control[CMSG_SPACE(sizeof(int))] = {};
			struct msghdr with = {};
			with.msg_iov = &piece;
			with.msg_iovlen = 1;
			with.msg_control = control;
			with.msg_controllen = sizeof(control);
			struct cmsghdr* rights = CMSG_FIRSTHDR(&with);
			rights->cmsg_level = SOL_SOCKET;
			rights->cmsg_type = SCM_RIGHTS;
			rights->cmsg_len = CMSG_LEN(sizeof(int));
			memcpy(CMSG_DATA(rights), &fd, sizeof(int));
			ssize_t n = sendmsg(m_socket, &with, 0);
			if (n <= 0)
				return lost();
			sent = (size_t) n;
		}
		while (sent < message.size())
		{
			ssize_t n = ::send(m_socket, message.data() + sent, message.size() - sent, 0);
			if (n <= 0)
				return lost();
			sent += (size_t) n;
		}
		return true;
	}

	bool read(vkmtl::Header* header, std::vector<uint8_t>* body)
	{
		if (!readAll(header, sizeof(*header)))
			return false;
		body->resize(header->size);
		return header->size == 0 || readAll(body->data(), header->size);
	}

	bool readAll(void* into, size_t size)
	{
		size_t got = 0;
		while (m_socket >= 0 && got < size)
		{
			ssize_t n = recv(m_socket, (char*) into + got, size - got, 0);
			if (n <= 0)
				return lost();
			got += (size_t) n;
		}
		return got == size;
	}

	bool lost()
	{
		fprintf(stderr, "iokitd: the Metal host is gone\n");
		if (m_socket >= 0)
			close(m_socket);
		m_socket = -1;
		return false;
	}
};

// Metal's own packing of a pipeline's description (MTLSerializer's compact property list): a count, then that many
// properties as a key, a size and the value; a value that is an object is the offset of it from the list's start,
// a list of objects is a count and that many such offsets from its own start.
struct PropertyList
{
	const uint8_t* start = nullptr;
	size_t size = 0;

	bool valid() const { return start && size >= 1; }

	// a property's value, by its key
	const uint8_t* find(uint8_t key, uint8_t* length) const
	{
		if (!valid())
			return nullptr;
		size_t at = 1;
		for (uint32_t i = 0; i < start[0] && at + 2 <= size; i++)
		{
			uint8_t k = start[at], n = start[at + 1];
			if (at + 2 + n > size)
				return nullptr;
			if (k == key)
			{
				*length = n;
				return start + at + 2;
			}
			at += 2 + n;
		}
		return nullptr;
	}

	uint32_t number(uint8_t key, uint32_t otherwise) const
	{
		uint8_t length = 0;
		const uint8_t* value = find(key, &length);
		if (!value || length == 0)
			return otherwise;
		uint32_t v = 0;
		memcpy(&v, value, length < 4 ? length : 4);
		return v;
	}

	// an object of this list (what is left of the list from its offset on)
	PropertyList object(uint8_t key) const
	{
		PropertyList found;
		uint32_t offset = number(key, 0);
		if (offset && offset < size)
		{
			found.start = start + offset;
			found.size = size - offset;
		}
		return found;
	}

	// (this, taken as a list of objects) how many, and one of them
	uint32_t count() const { uint32_t n = 0; if (start && size >= 4) memcpy(&n, start, 4); return n; }
	PropertyList element(uint32_t index) const
	{
		PropertyList found;
		uint32_t offset = 0;
		if (index < count() && 4 + 4 * (index + 1) <= size)
			memcpy(&offset, start + 4 + 4 * index, 4);
		if (offset && offset < size)
		{
			found.start = start + offset;
			found.size = size - offset;
		}
		return found;
	}
};

#endif
