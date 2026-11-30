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
	kHello = 1, kBufferNew = 2, kObjectDelete = 3, kTextureNew = 4, kTextureGetBytes = 6, kQueueNew = 7, kCommit = 8, kSync = 14,
	kLibraryNew = 15, kFunctionNew = 16, kSamplerNew = 18, kRenderPipelineNew = 19, kDepthStencilNew = 20, kTextureNewOverBuffer = 21,
	kEventCommandBufferDone = 100,
	kCommandRenderPass = 7, kRenderPipeline = 30, kRenderBuffer = 31, kRenderBytes = 32, kRenderTexture = 33, kRenderSampler = 34,
	kRenderBufferOffset = 35, kRenderViewport = 36, kRenderScissor = 37, kRenderCull = 38, kRenderWinding = 39, kRenderDraw = 46,
	kRenderDrawIndexed = 47, kRenderEnd = 48,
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

#endif
