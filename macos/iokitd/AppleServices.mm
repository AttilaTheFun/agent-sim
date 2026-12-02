// Built into Darling's iokitd by macos/install.sh (under iokitd's own licence, the GPL version 3 or later).
//
// The services of a Mac's IOKit that Apple's own programs look for at start and that iokitd, made for programs
// running on Darling's libraries, does not have. Each is here as far as its first client needs it: WindowServer
// stops at once without IOHIDSystem.

#include "IOService.h"
#include "IOUserClient.h"
#include "ServiceRegistry.h"
#include <IOKit/IOKitKeys.h>
#include <IOKit/hidsystem/IOHIDShared.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <cstring>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <map>
#include <IOKit/IOCFUnserialize.h>
#include <mach/mach_time.h>
#include "MetalHost.h"
#include "IOAsyncCompletion.h"
#import <Foundation/Foundation.h>

// The service each connection was opened on (IOConnectGetService)
static std::map<IOObject*, IOService*> gClientServices;

// A connection that takes every call (said to the trace, answered with zeroes and success) and lends one piece of
// shared memory: enough for a client that only needs the service to be there.
class AppleUserClient : public IOUserClient
{
public:
	AppleUserClient(const char* service, uint32_t type, size_t memorySize, void (*initMemory)(void*, size_t))
		: m_name(std::string(service) + "UserClient"), m_type(type), m_memorySize(memorySize), m_initMemory(initMemory) {}

	const char* className() const override { return m_name.c_str(); }
	NSDictionary* matchingDictionary() override { return @{}; }
	IOExternalMethod* getExternalMethodForIndex(UInt32 index) override { return nullptr; }

	IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments* arguments) override
	{
		if (getenv("IOKITD_TRACE"))
		{
			std::string scalars;
			for (uint32_t i = 0; i < arguments->scalarInputCount && i < 8; i++)
			{
				char word[32];
				snprintf(word, sizeof(word), "%s0x%llx", i ? " " : "", (unsigned long long) arguments->scalarInput[i]);
				scalars += word;
			}
			std::string bytes;
			for (uint32_t i = 0; arguments->structureInput && i < arguments->structureInputSize && i < 256; i++)
			{
				char byte[4];
				snprintf(byte, sizeof(byte), "%02x", ((const uint8_t*) arguments->structureInput)[i]);
				bytes += byte;
			}
			fprintf(stderr, "iokitd: %s (type %u) method %u: %u scalars in (%s), %u bytes in [%s]; %u scalars out, %u bytes out\n",
				m_name.c_str(), m_type, selector, arguments->scalarInputCount, scalars.c_str(),
				arguments->structureInputSize, bytes.c_str(), arguments->scalarOutputCount, arguments->structureOutputSize);
		}
		for (uint32_t i = 0; i < arguments->scalarOutputCount; i++)
			arguments->scalarOutput[i] = 0;
		if (arguments->structureOutput && arguments->structureOutputSize)
			memset(arguments->structureOutput, 0, arguments->structureOutputSize);
		return kIOReturnSuccess;
	}

	IOReturn clientMemory(uint32_t type, int* fd, uint64_t* size) override
	{
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: %s (type %u) memory %u\n", m_name.c_str(), m_type, type);
		if (m_memorySize == 0)
			return kIOReturnUnsupported;
		if (m_fd < 0)
		{
			char name[64];
			snprintf(name, sizeof(name), "/iokitd-%d-%p", getpid(), (void*) this);
			m_fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
			if (m_fd < 0)
				return kIOReturnNoMemory;
			shm_unlink(name);
			if (ftruncate(m_fd, m_memorySize) != 0)
				return kIOReturnNoMemory;
			void* memory = mmap(nullptr, m_memorySize, PROT_READ | PROT_WRITE, MAP_SHARED, m_fd, 0);
			if (memory == MAP_FAILED)
				return kIOReturnNoMemory;
			if (m_initMemory)
				m_initMemory(memory, m_memorySize);
		}
		*fd = m_fd;
		*size = m_memorySize;
		return kIOReturnSuccess;
	}

private:
	std::string m_name;
	uint32_t m_type;
	size_t m_memorySize;
	void (*m_initMemory)(void*, size_t);
	int m_fd = -1;
};

class AppleService : public IOService
{
public:
	AppleService(const char* name, NSDictionary* properties) : m_name(name), m_properties([properties retain]) {}

	const char* className() const override { return m_name.c_str(); }

	NSDictionary* matchingDictionary() override
	{
		NSString* name = [NSString stringWithUTF8String: m_name.c_str()];
		NSMutableDictionary* matching = [NSMutableDictionary dictionaryWithDictionary: @{ @"IOProviderClass": name, @"IOClass": name }];
		// (properties a matching dictionary may name directly, as IOBSDNameMatching does)
		for (NSString* key in @[ @"BSD Name", @"Whole", @"Content", @"UUID" ])
			if (m_properties[key])
				matching[key] = m_properties[key];
		return matching;
	}

	// a class this one inherits from (AppleAPFSVolume is an IOMedia)
	const char* superclass = nullptr;

	bool conformsTo(const char* className) override
	{
		bool conforms = (superclass && strcmp(className, superclass) == 0) || strcmp(className, m_name.c_str()) == 0 || IOService::conformsTo(className);
		if (getenv("IOKITD_TRACE") && !conforms && strncmp(className, "IOBlock", 7) == 0)
			fprintf(stderr, "iokitd: %s (a %s) is asked whether it is a %s: no\n", m_name.c_str(), superclass ? superclass : "service", className);
		return conforms;
	}

	NSDictionary* getProperties() override { return m_properties; }

	// what a connection of each type lends as memory (none unless set)
	size_t memorySize = 0;
	void (*initMemory)(void*, size_t) = nullptr;

	// a connection of the service's own kind (the display's), where taking every call is not enough
	IOUserClient* (*makeClient)(uint32_t type) = nullptr;

	IOReturn newUserClient(uint32_t type, IOUserClient** client) override
	{
		*client = makeClient ? makeClient(type) : new AppleUserClient(m_name.c_str(), type, memorySize, initMemory);
		gClientServices[*client] = this;
		return kIOReturnSuccess;
	}

private:
	std::string m_name;
	NSDictionary* m_properties;
};

// Surfaces for Apple's IOSurface framework. A Mac's kernel maps a surface's memory into the process that creates or
// looks it up and answers the addresses; iokitd is a process and cannot. It keeps each surface's memory as a file
// (the pixels, and two 16 KB shared regions the framework reads its state from), answers a record whose first
// word names the surface (kAppleSurfaceMagic | ID) instead of an address, and lends the three files as the
// connection's memory (types ID * 4 + 0, 1, 2). applehost, on the caller's side, sees the record go by, maps the
// files and writes the addresses in (macos/applehost.c).
static const uint64_t kAppleSurfaceMagic = 0x4153524600000000ull; // "ASRF", the ID below
static const uint32_t kAppleSurfacePortBase = 0x53000000;          // a surface's "Mach port" as a number: this | ID

struct AppleSurface
{
	uint32_t id, width, height, bytesPerRow, bytesPerElement, format;
	uint64_t size;
	int fd[3];
	uint64_t fdSize[3];
	void* pixels;
	// (a surface of several planes, a video frame's or a picture's being decoded: each plane's size in elements,
	// where it starts in the surface's memory, its bytes a row and an element)
	struct Plane { uint64_t width, height, offset, bytesPerRow, size; uint32_t bytesPerElement; };
	uint32_t planeCount;
	Plane planes[4];
	void* shared; // the first shared region, mapped here
};

static std::map<uint32_t, AppleSurface*> gAppleSurfaces;

static int appleSurfaceFile(uint64_t size, void** mapped)
{
	static int counter;
	char name[64];
	snprintf(name, sizeof(name), "/iokitd-surface-%d-%d", getpid(), counter++);
	int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
	if (fd < 0)
		return -1;
	shm_unlink(name);
	if (ftruncate(fd, size) != 0)
	{
		close(fd);
		return -1;
	}
	if (mapped)
		*mapped = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	return fd;
}

static AppleSurface* appleSurfaceCreate(uint32_t width, uint32_t height, uint32_t bytesPerElement, uint32_t format, uint32_t bytesPerRow, uint64_t size)
{
	static uint32_t nextID = 1;
	AppleSurface* surface = new AppleSurface();
	surface->id = nextID++;
	surface->width = width;
	surface->height = height;
	surface->bytesPerElement = bytesPerElement ? bytesPerElement : 4;
	surface->format = format;
	// (rows and the allocation rounded as the kernel was seen to: 64 x 32 x 4 gave 256 bytes a row, 0x2000 in all)
	surface->bytesPerRow = bytesPerRow ? bytesPerRow : (width * surface->bytesPerElement + 0x7f) & ~0x7fu;
	surface->size = size ? size : ((uint64_t) surface->bytesPerRow * height + 0x3fff) & ~0x3fffull;
	if (surface->size == 0)
		surface->size = 0x4000;
	void* pixels = nullptr;
	surface->fd[0] = appleSurfaceFile(surface->size, &pixels);
	// (The first of the two shared regions holds, at +0x2c, whether a texture over the surface may have a pixel of
	// another size than the surface's element: IOSurfaceAllowsPixelSizeCasting, true unless the surface was made
	// with IOSurfacePixelSizeCastingAllowed false. Left 0, Metal stopped the program that made a texture of a
	// two-plane format over a decoded picture's surface: "Pixel format bytes per pixel doesn't match IOSurface
	// bytes per pixel (size casting disallowed by this IOSurface)", which is how every HEIF picture failed.)
	void* shared = nullptr;
	surface->fd[1] = appleSurfaceFile(0x4000, &shared);
	surface->shared = shared == MAP_FAILED ? nullptr : shared;
	if (surface->shared)
		((uint8_t*) surface->shared)[0x2c] = 1;
	surface->fd[2] = appleSurfaceFile(0x4000, nullptr);
	surface->fdSize[0] = surface->size;
	surface->fdSize[1] = surface->fdSize[2] = 0x4000;
	surface->pixels = pixels == MAP_FAILED ? nullptr : pixels;
	gAppleSurfaces[surface->id] = surface;
	if (getenv("IOKITD_TRACE"))
		fprintf(stderr, "iokitd: surface %u: %u x %u, %u bytes a row, format 0x%x, 0x%llx bytes\n", surface->id, width, height, surface->bytesPerRow, format,
			(unsigned long long) surface->size);
	return surface;
}

// the record a create or a lookup answers (3176 bytes on macOS 27), as far as its fields are known
static void appleSurfaceRecord(const AppleSurface* surface, void* out, size_t size)
{
	uint64_t* q = (uint64_t*) out;
	memset(out, 0, size);
	q[0] = kAppleSurfaceMagic | surface->id; // the pixels' address, once applehost has mapped them
	q[1] = 0;                                // (and the two shared regions')
	q[2] = 0;
	q[3] = surface->id;
	q[4] = surface->size;
	q[5] = surface->width;
	q[6] = surface->height;
	q[7] = surface->bytesPerRow;
	q[9] = surface->format;
	q[10] = surface->size;
	q[12] = 0x1010000 | surface->bytesPerElement;
	q[15] = 0x100000000000042ull;
	// (the planes: how many at +0x58, then 0x98 bytes each from +0x88: width, height, a word, the offset, the bytes
	// a row, a word, and the bytes an element with the element's width and height, as the surface's own at +0x60.
	// Read from IOSurface's own accessors (IOSurfaceClientGetBaseAddressOfPlane and the like), which look at its
	// copy of the record 0x70 bytes further on. Without them a decoder that works through a two-plane surface,
	// CMPhoto's for a JPEG, had no second plane, and the picture it made was empty: the wallpaper's.)
	if (surface->planeCount && size >= 0x88 + surface->planeCount * 0x98)
	{
		*(uint32_t*) ((uint8_t*) out + 0x58) = surface->planeCount;
		for (uint32_t i = 0; i < surface->planeCount; i++)
		{
			uint64_t* plane = (uint64_t*) ((uint8_t*) out + 0x88 + i * 0x98);
			plane[0] = surface->planes[i].width;
			plane[1] = surface->planes[i].height;
			plane[3] = surface->planes[i].offset;
			plane[4] = surface->planes[i].bytesPerRow;
			plane[5] = surface->planes[i].size;
			plane[6] = 0x1010000 | surface->planes[i].bytesPerElement;
		}
	}
}

static AppleSurface* gDisplaySurface;

static AppleSurface* displaySurface(void)
{
	if (!gDisplaySurface)
		gDisplaySurface = appleSurfaceCreate(1920, 1200, 4, 'BGRA', 0, 0);
	return gDisplaySurface;
}

// Memory the kernel would map into the program that asks (the GPU's shared pages and queues): a file here, named in
// an answer by a word applehost knows (the top 24 bits say so, then 16 bits of which memory, the connection's
// "client memory" type, and 24 bits of an offset into it). applehost maps the file where the answer goes and writes
// the address in the word's place (macos/applehost.c, client memory words).
static const uint64_t kClientMemoryWord = 0x415056ull << 40;
static inline uint64_t clientMemoryWord(uint32_t type, uint32_t offset = 0)
{
	return kClientMemoryWord | ((uint64_t) (type & 0xffff) << 24) | (offset & 0xffffff);
}

struct SharedMemory
{
	int fd = -1;
	uint8_t* bytes = nullptr;
	size_t size = 0;

	bool make(size_t length)
	{
		static unsigned made;
		char name[64];
		snprintf(name, sizeof(name), "/iokitd-gpu-%d-%u", getpid(), ++made);
		fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
		if (fd < 0)
			return false;
		shm_unlink(name);
		if (ftruncate(fd, length) != 0)
			return false;
		void* memory = mmap(nullptr, length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		if (memory == MAP_FAILED)
			return false;
		bytes = (uint8_t*) memory;
		size = length;
		return true;
	}
};

// IOSurfaceRoot as macOS's IOSurface framework speaks to it (iokitd's own IOSurfaceRoot answers Darling's framework:
// the same selector numbers, other structures). What a Mac's kernel was seen to answer (macOS 27, a virtual Mac):
//   13  no input; 40 bytes out: the limits (two alignment masks, then the page mask and the largest sizes)
//   44  one scalar in; "not found" for a process that has nothing registered
//    0  create: one scalar in (0), the properties as a binary-serialized dictionary; 3176 bytes out, with the
//       surface's memory and two shared read-only regions mapped in the caller (addresses at +0x00, +0x08, +0x10),
//       its ID (+0x18), allocation size (+0x20), width, height, bytes per row (+0x28, +0x30, +0x38) and pixel
//       format (+0x48)
//    4  lookup by ID, 34 lookup by Mach port (here: the number the display gave for its surface): the same record
class AppleSurfaceClient : public AppleUserClient
{
public:
	AppleSurfaceClient(uint32_t type) : AppleUserClient("IOSurfaceRoot", type, 0, nullptr) {}

	IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments* arguments) override
	{
		if (selector == 13 && arguments->structureOutput && arguments->structureOutputSize >= 40)
		{
			struct { uint32_t addressMask, rowMask; uint64_t pageMask, maxWidth, maxHeight, more; } limits = { 0x7f, 0x7f, 0x7fff, 0x4000, 0x4000, 0x10000 };
			memcpy(arguments->structureOutput, &limits, sizeof(limits));
			arguments->structureOutputSize = sizeof(limits);
			return kIOReturnSuccess;
		}
		if (selector >= 0x10000 && selector <= 0x10009)
		{
			// The connection's traps (applehost sends one as selector 0x10000 + its index; the answer's first
			// scalar is what the trap returns): 0 and 1 a surface's use count up and down, 2 and 3 a surface is
			// locked and unlocked, 4 and 5 it is let go and kept, 8 and 9 values taken off. Nothing is kept of
			// any but the first two here: a surface's memory is the program's to read and write at any time. They must succeed
			// all the same: IOSurfaceLock fails otherwise, and nothing the processor draws (text, pictures: a
			// layer's contents made by CoreGraphics) is ever put into a surface.
			if (arguments->scalarOutputCount >= 1)
				arguments->scalarOutput[0] = 0;
			arguments->structureOutputSize = 0; // (nothing to write back through the trap's arguments)
			// (0 and 1: a program's first use of a surface and the end of its last. Whether a surface is in use by
			// anyone is what IOSurfaceIsInUse reads, 8 bytes at +0x18 of the first shared region: a pool of pixel
			// buffers gives out again a surface that is not. Never counted, a decoder's pool gave its one output
			// surface to the next tile while the program was still turning the last one into colors, and a HEIF
			// picture's tiles came out in each other's places.)
			if ((selector == 0x10000 || selector == 0x10001) && arguments->scalarInputCount >= 1)
			{
				auto used = gAppleSurfaces.find((uint32_t) arguments->scalarInput[0]);
				if (used != gAppleSurfaces.end() && used->second->shared)
				{
					uint64_t* count = (uint64_t*) ((uint8_t*) used->second->shared + 0x18);
					if (selector == 0x10000)
						__atomic_add_fetch(count, 1, __ATOMIC_SEQ_CST);
					else if (__atomic_load_n(count, __ATOMIC_SEQ_CST))
						__atomic_sub_fetch(count, 1, __ATOMIC_SEQ_CST);
				}
			}
			if (getenv("IOKITD_TRACE") && selector != 0x10000 && arguments->scalarInputCount >= 1)
			{
				// (how much of the surface is written by now: of 4096 words spread over it, those not zero)
				auto found = gAppleSurfaces.find((uint32_t) arguments->scalarInput[0]);
				if (found != gAppleSurfaces.end() && found->second->pixels && found->second->size >= 0x4000)
				{
					const AppleSurface* surface = found->second;
					uint64_t step = (surface->size / 4096) & ~7ull, set = 0;
					if (step < 8)
						step = 8;
					for (uint64_t at = 0; at + 8 <= surface->size; at += step)
						set += *(const uint64_t*) ((const uint8_t*) surface->pixels + at) != 0;
					fprintf(stderr, "iokitd: surface %u at its trap %u: %llu of 4096 sampled words set\n", surface->id, selector - 0x10000,
						(unsigned long long) set);
				}
			}
			return kIOReturnSuccess;
		}
		if (selector == 44)
			return kIOReturnNotFound;
		if (selector == 32 && arguments->scalarOutputCount >= 1)
		{
			// the graphics comm page (IOSurfaceGetGraphicsCommPageAddress): a page every program shares with the
			// kernel's graphics drivers. Metal's plugin reads through the address without looking at it.
			static SharedMemory page;
			if (!page.bytes && !page.make(0x4000))
				return kIOReturnNoMemory;
			gCommPage = &page;
			arguments->scalarOutput[0] = clientMemoryWord(kCommPageMemory);
			return kIOReturnSuccess;
		}
		AppleSurface* surface = nullptr;
		if (selector == 0 && arguments->structureInput && arguments->structureInputSize)
		{
			CFStringRef error = nullptr;
			CFTypeRef properties = IOCFUnserializeBinary((const char*) arguments->structureInput, arguments->structureInputSize, kCFAllocatorDefault, 0, &error);
			if (!properties || CFGetTypeID(properties) != CFDictionaryGetTypeID())
			{
				if (properties)
					CFRelease(properties);
				return kIOReturnBadArgument;
			}
			NSDictionary* d = (NSDictionary*) properties;
			surface = appleSurfaceCreate([d[@"IOSurfaceWidth"] unsignedIntValue], [d[@"IOSurfaceHeight"] unsignedIntValue],
				[d[@"IOSurfaceBytesPerElement"] unsignedIntValue], [d[@"IOSurfacePixelFormat"] unsignedIntValue],
				[d[@"IOSurfaceBytesPerRow"] unsignedIntValue], [d[@"IOSurfaceAllocSize"] unsignedLongLongValue]);
			NSArray* planes = d[@"IOSurfacePlaneInfo"];
			if ([planes isKindOfClass: [NSArray class]])
				for (NSDictionary* plane in planes)
				{
					if (surface->planeCount >= 4 || ![plane isKindOfClass: [NSDictionary class]])
						break;
					AppleSurface::Plane& to = surface->planes[surface->planeCount++];
					to.width = [plane[@"IOSurfacePlaneWidth"] unsignedLongLongValue];
					to.height = [plane[@"IOSurfacePlaneHeight"] unsignedLongLongValue];
					to.offset = [plane[@"IOSurfacePlaneOffset"] unsignedLongLongValue];
					to.bytesPerRow = [plane[@"IOSurfacePlaneBytesPerRow"] unsignedLongLongValue];
					to.size = [plane[@"IOSurfacePlaneSize"] unsignedLongLongValue];
					to.bytesPerElement = [plane[@"IOSurfacePlaneBytesPerElement"] unsignedIntValue];
				}
			if (d[@"IOSurfacePixelSizeCastingAllowed"] && ![d[@"IOSurfacePixelSizeCastingAllowed"] boolValue] && surface->shared)
				((uint8_t*) surface->shared)[0x2c] = 0;
			if (surface->planeCount)
			{
				// (the surface's own row and element are its first plane's: no "bytes a row" is asked for the whole)
				surface->bytesPerRow = (uint32_t) surface->planes[0].bytesPerRow;
				surface->bytesPerElement = surface->planes[0].bytesPerElement ? surface->planes[0].bytesPerElement : 1;
			}
			if (getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: surface %u asked with %s\n", surface->id, [[[d description] stringByReplacingOccurrencesOfString: @"\n" withString: @" "] UTF8String]);
			CFRelease(properties);
		}
		else if ((selector == 4 || selector == 34) && arguments->scalarInputCount >= 1)
		{
			uint32_t id = (uint32_t) arguments->scalarInput[0];
			if (selector == 34 && (id & 0xff000000) == kAppleSurfacePortBase)
				id &= 0xffffff;
			auto found = gAppleSurfaces.find(id);
			if (found == gAppleSurfaces.end())
				return kIOReturnNotFound;
			surface = found->second;
		}
		else if (selector == 35 && arguments->scalarInputCount >= 1 && arguments->scalarOutputCount >= 1)
		{
			// A Mach port for a surface (IOSurfaceCreateMachPort): how one program hands a surface to another,
			// CoreAnimation a layer's contents to WindowServer. A kernel makes a port of its own; here the port is
			// a fileport of a small file that names the surface, which applehost makes on the caller's side from
			// this word ('APOR', the ID below; the file is the surface's memory of kind 3) and reads on the side
			// of whoever looks the port up (selector 34), where it puts the surface's number as iokitd takes it.
			uint32_t id = (uint32_t) arguments->scalarInput[0];
			if (!gAppleSurfaces.count(id))
				return kIOReturnNotFound;
			arguments->scalarOutput[0] = 0x41504f5200000000ull | id;
			return kIOReturnSuccess;
		}
		else if (selector == 1 || selector == 14 || selector == 15)
			return kIOReturnSuccess; // release, the use count up and down: nothing is freed yet
		else if (selector == 5 || selector == 9 || selector == 11 || selector == 20 || selector == 21 || selector == 22 || selector == 24
			|| selector == 27 || selector == 33 || selector == 46 || selector == 47
			|| selector == 43 || selector == 45 || selector == 57 || selector == 61)
			// (what is set on a surface and read by nobody here: its color matrix, values and attachments, whether
			// it may be purged, who owns it, timestamps, its origin and extents; 43 what a connection says of itself
			// when it is made, 45 a surface's detach mode, 57 CoreVideo's bridged keys, 61 the list of a surface's
			// transactions, asked by the simulator's render server for every frame: none are kept, none are listed)
			return kIOReturnSuccess;
		if (!surface)
			return kIOReturnUnsupported;
		if (!arguments->structureOutput || arguments->structureOutputSize < 128)
			return kIOReturnBadArgument;
		appleSurfaceRecord(surface, arguments->structureOutput, arguments->structureOutputSize);
		return kIOReturnSuccess;
	}

	// (client memory types: 1 the graphics comm page; a surface's three pieces are its ID times 4, and up)
	enum : uint32_t { kCommPageMemory = 1 };
	static inline SharedMemory* gCommPage = nullptr;

	IOReturn clientMemory(uint32_t type, int* fd, uint64_t* size) override
	{
		if (type == kCommPageMemory && gCommPage)
		{
			*fd = gCommPage->fd;
			*size = gCommPage->size;
			return kIOReturnSuccess;
		}
		auto found = gAppleSurfaces.find(type / 4);
		if (found != gAppleSurfaces.end() && type % 4 == 3)
		{
			// (the file that names the surface, for its port: selector 35)
			static std::map<uint32_t, int> names;
			if (!names.count(type / 4))
			{
				void* mapped = nullptr;
				int made = appleSurfaceFile(0x1000, &mapped);
				if (made < 0 || !mapped || mapped == MAP_FAILED)
					return kIOReturnNoMemory;
				uint64_t words[2] = { 0x41535246504f5254ull /* "ASRFPORT" */, type / 4 };
				memcpy(mapped, words, sizeof(words));
				munmap(mapped, 0x1000);
				names[type / 4] = made;
			}
			*fd = names[type / 4];
			*size = 0x1000;
			return kIOReturnSuccess;
		}
		if (found == gAppleSurfaces.end() || type % 4 > 2 || found->second->fd[type % 4] < 0)
			return kIOReturnNotFound;
		*fd = found->second->fd[type % 4];
		*size = found->second->fdSize[type % 4];
		return kIOReturnSuccess;
	}
};

// (IOMobileFramebuffer's selectors by name, read out of the framework: 3 GetLayerDefaultSurface, 4 SwapBegin, 5
// SwapEnd, 6 SwapWait, 7 GetID, 8 GetDisplaySize, 12 RequestPowerChange, 17 SetGammaTable, 22 SetDisplayDevice, 25
// GetDigitalOutState, 27 GetGammaTable, 50 SetBrightnessCorrection, 57 GetColorRemapMode, 72 Enable/
// DisableNotifications, 74 SupportedFrameInfo, 78 SetBlock, 83 CopyLayerDisplayedSurface, 84 SetContrast, 88 open)
// WindowServer's connection to the display (IOMobileFramebuffer's user client). Selectors as WindowServer uses them
// on a virtual Mac; the ones answered here: 8 the display's size, 4 a swap begins (its ID comes back), 5 a swap is
// submitted (a 1760-byte record naming the surfaces of its layers). The rest is taken and answered with zeroes.
// A submitted swap's record is kept in /tmp (iomfb-swap-<n>.bin) until the surfaces themselves are read from it.
class ParavirtDisplayClient : public AppleUserClient
{
public:
	ParavirtDisplayClient(uint32_t type) : AppleUserClient("AppleParavirtDisplay", type, 0, nullptr) {}

	// IOConnectSetNotificationPort: the port the display's notifications of one type go to
	void setNotificationPort(uint32_t type, mach_port_t port, uint64_t reference)
	{
		if (type < sizeof(m_ports) / sizeof(m_ports[0]))
		{
			m_ports[type] = port;
			m_references[type] = reference;
		}
	}

	mach_port_t m_ports[16] = {};
	uint64_t m_references[16] = {};
	uint64_t m_callbacks[16][2] = {};

	// One notification of a kind, with its arguments, to the callback registered for it
	void notify(uint32_t type, const uint64_t* arguments, uint32_t count)
	{
		if (type >= sizeof(m_ports) / sizeof(m_ports[0]) || !m_ports[type] || !m_callbacks[type][0])
			return;
		uint64_t reference[8] = { kIOAsyncReference64Flag, m_callbacks[type][0], m_callbacks[type][1] };
		IOReturn sent = iokitSendAsyncCompletion(m_ports[type], reference, 8, kIOReturnSuccess, arguments, count);
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: display notification of kind %u (0x%llx%s) = 0x%x\n", type, count > 0 ? (unsigned long long) arguments[0] : 0,
				count > 1 ? ", ..." : "", sent);
	}

	IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments* arguments) override
	{
		// (what a virtual Mac's display does not do, it says: frame information, the surface a layer shows, the
		// current swap. Taken as done, WindowServer would wait on them.)
		if (selector == 74 || selector == 91)
			return kIOReturnUnsupported;
		IOReturn result = AppleUserClient::externalMethod(selector, arguments);
		static uint32_t swaps;
		if (selector == 8 && arguments->scalarOutputCount >= 2)
		{
			arguments->scalarOutput[0] = 1920;
			arguments->scalarOutput[1] = 1200;
		}
		else if (selector == 4 && arguments->scalarOutputCount >= 1)
			arguments->scalarOutput[0] = ++swaps;
		else if (selector == 83 && arguments->scalarOutputCount >= 1)
			// the display's own surface, as a "port": WindowServer hands the number to IOSurfaceRoot's lookup (34)
			arguments->scalarOutput[0] = kAppleSurfacePortBase | displaySurface()->id;
		else if (selector == 7 && arguments->scalarOutputCount >= 1)
			arguments->scalarOutput[0] = 0x11; // GetID, as a virtual Mac's display answers
		else if (selector == 28 && arguments->scalarOutputCount >= 1)
			arguments->scalarOutput[0] = 80; // GetDotPitch
		else if (selector == 27 && arguments->structureOutput && arguments->structureOutputSize >= 3 * 257 * 4)
		{
			// GetGammaTable: three ramps of 257 steps, the identity as a virtual Mac's has it (each step 4 more)
			uint32_t* table = (uint32_t*) arguments->structureOutput;
			for (uint32_t channel = 0; channel < 3; channel++)
				for (uint32_t i = 0; i < 257; i++)
					table[channel * 257 + i] = i * 4;
		}
		else if (selector == 25 && arguments->scalarOutputCount >= 1)
			// GetDigitalOutState: the display is connected (0, and WindowServer turns its power off again)
			arguments->scalarOutput[0] = getenv("IOKITD_DIGITAL_OUT") ? strtoul(getenv("IOKITD_DIGITAL_OUT"), nullptr, 0) : 1;
		else if (selector == 72 && arguments->scalarInputCount >= 3)
		{
			// A callback is registered: the function, what to hand it, and which kind of notification it is for
			// (0 a display is plugged in or out, 1 power, 9 a reset is asked for). The notifications come as
			// IOKit's completion messages on the port set for that kind, which IOKit's run loop source turns into
			// a call of the function. A display is there from the start: said so at once (hot-plug, state 1).
			uint32_t type = (uint32_t) arguments->scalarInput[2];
			if (type < sizeof(m_ports) / sizeof(m_ports[0]))
			{
				m_callbacks[type][0] = arguments->scalarInput[0];
				m_callbacks[type][1] = arguments->scalarInput[1];
				if (type == 0 && !getenv("IOKITD_NO_HOTPLUG"))
				{
					uint64_t state[2] = { 1, 0 };
					notify(0, state, 2);
				}
			}
		}
		if (selector == 5 && getenv("IOKITD_DUMP_SURFACES"))
		{
			// (for looking at what there is to compose: every surface's pixels as they are at this swap, one file
			// a surface, written over at the next: <directory>/surface-<ID>-f<format>-<width>x<height>-r<bytes a row>.raw)
			for (auto& entry : gAppleSurfaces)
			{
				AppleSurface* surface = entry.second;
				if (!surface || !surface->pixels || !surface->height)
					continue;
				char path[256];
				snprintf(path, sizeof(path), "%s/surface-%u-f%u-%ux%u-r%u.raw", getenv("IOKITD_DUMP_SURFACES"), surface->id, surface->format,
					surface->width, surface->height, surface->bytesPerRow);
				int fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
				if (fd >= 0)
				{
					write(fd, surface->pixels, (size_t) surface->bytesPerRow * surface->height);
					close(fd);
				}
			}
		}
		if (selector == 5 && arguments->structureInput && arguments->structureInputSize && swaps <= 16)
		{
			char path[64];
			snprintf(path, sizeof(path), "/Volumes/SystemRoot/tmp/iomfb-swap-%u.bin", swaps);
			int fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
			if (fd >= 0)
			{
				write(fd, arguments->structureInput, arguments->structureInputSize);
				close(fd);
			}
			// ... and what the display's surface holds at this swap, as a picture (PPM: BGRA to RGB)
			AppleSurface* surface = gDisplaySurface;
			if (surface && surface->pixels)
			{
				snprintf(path, sizeof(path), "/Volumes/SystemRoot/tmp/iomfb-frame-%u.ppm", swaps);
				FILE* f = fopen(path, "wb");
				if (f)
				{
					fprintf(f, "P6\n%u %u\n255\n", surface->width, surface->height);
					std::string row(surface->width * 3, 0);
					for (uint32_t y = 0; y < surface->height; y++)
					{
						const uint8_t* p = (const uint8_t*) surface->pixels + (size_t) y * surface->bytesPerRow;
						for (uint32_t x = 0; x < surface->width; x++)
						{
							row[x * 3] = p[x * 4 + 2];
							row[x * 3 + 1] = p[x * 4 + 1];
							row[x * 3 + 2] = p[x * 4];
						}
						fwrite(row.data(), 1, row.size(), f);
					}
					fclose(f);
				}
			}
		}
		return result;
	}
};

// Metal's connection to a virtual Mac's GPU (AppleParavirtGPU's user client of type 5, the IOGPU family's device
// connection): what Apple's Metal plugin for it, AppleParavirtGPUMetalIOGPUFamily, asks as it makes its device, and
// what a virtual Mac answers (macos/metal-probe: traced on one). Selectors:
//   2    the family's configuration (536 bytes)      0   memory limits (64 bytes)
//   5    the device's ID and two shared regions      265 the host's capabilities (292 bytes, AppleParavirt's own)
//   7    a command queue (its number and ID)         16  a notification queue (shared: an IODataQueue) and its ID
//   28   a command queue takes a notification queue  30  a queue's priority
//   9    a resource and its memory                   6   a pair of IDs
//   14   memory for a command buffer's lists
// and the connection's traps (IOConnectTrap), which applehost sends as selector 0x10000 + the trap's index with the
// trap's six arguments and the caller's Linux process ID as scalars; the answer's first scalar is what the trap
// returns, and its bytes are records (argument index, length, then the bytes, padded to 8) to copy to where that
// argument points:
//   257  three addresses in the second shared region     260  a command queue is ready
//   0    command buffers are submitted                   258  the ring of dirty resources is full
// The rest (submitting commands, shaders) is taken and answered with zeroes for now.
class ParavirtGPUClient : public AppleUserClient
{
public:
	ParavirtGPUClient(uint32_t type) : AppleUserClient("AppleParavirtGPU", type, 0, nullptr) {}

	// (client memory types: the two regions; then a notification queue, a piece of memory for command lists, a
	// further block of resources' slots, a resource's own memory, each by its number)
	enum : uint32_t { kMemoryFirstRegion = 1, kMemorySecondRegion = 2, kMemoryNotificationQueues = 0x100, kMemoryShared = 0x400,
		kMemorySlots = 0x800, kMemoryResources = 0x1000, kMemoryResourceLimit = 0xf000 };
	enum : uint32_t { kTrapBase = 0x10000 };

	void setNotificationPort(uint32_t type, mach_port_t port, uint64_t reference)
	{
		m_notificationPorts[reference] = port;
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU client %p: notification port 0x%x for reference %llu (type %u)\n", this, port, (unsigned long long) reference, type);
	}

	IOReturn clientMemory(uint32_t type, int* fd, uint64_t* size) override
	{
		auto found = m_memory.find(type);
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: AppleParavirtGPUUserClient memory %u%s\n", type, found == m_memory.end() ? ": none" : "");
		if (found == m_memory.end())
			return kIOReturnUnsupported;
		*fd = found->second.fd;
		*size = found->second.size;
		return kIOReturnSuccess;
	}

	IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments* arguments) override
	{
		IOReturn result = AppleUserClient::externalMethod(selector, arguments);
		uint8_t* out = (uint8_t*) arguments->structureOutput;
		uint32_t room = out ? arguments->structureOutputSize : 0;
		const uint64_t* in = arguments->scalarInput;
		switch (selector)
		{
		case 2:
			if (room >= 536)
			{
				uint32_t* words = (uint32_t*) out;
				words[0] = 0x290000;
				words[1] = 1;
				words[2] = 4;
				words[5] = 0x20;
				for (uint32_t i = 0; i < 32; i++)
					words[6 + i] = i * 4;
			}
			break;
		case 0:
			if (room >= 64)
			{
				*(uint32_t*) (out + 0x18) = 1;
				*(uint64_t*) (out + 0x20) = 0x2aaaac000ull; // two thirds of a 16 GB machine's memory
				*(uint32_t*) (out + 0x2c) = 2;
			}
			break;
		case 5:
			if (room >= 32 && region(kMemoryFirstRegion, 0x20000) && region(kMemorySecondRegion, 0x20000))
			{
				// (the second region as a virtual Mac lays it out: 0xc000 bytes of resources' slots, read-only to the
				// program there; then 0xc000 of the ring of "dirty" resources the program writes, whose length in
				// entries, of 36 bytes after 12, is its second word; then where the ring is read and written from)
				*(uint32_t*) (m_memory[kMemorySecondRegion].bytes + 0xc004) = 0x555;
				uint64_t* words = (uint64_t*) out;
				words[0] = globalID();
				words[1] = clientMemoryWord(kMemoryFirstRegion);
				words[2] = clientMemoryWord(kMemorySecondRegion);
				words[3] = 0x4000;
			}
			break;
		case 265:
			if (room >= sizeof(kHostCapabilities))
				memcpy(out, kHostCapabilities, sizeof(kHostCapabilities));
			break;
		case 7:
			if (room >= 16)
			{
				uint64_t* words = (uint64_t*) out;
				words[0] = ++m_commandQueues;
				words[1] = globalID();
			}
			break;
		case 16:
			if (room >= 16)
			{
				// an IODataQueue: its size, where it is read and written from, then its entries
				uint32_t entries = arguments->scalarInputCount > 0 ? (uint32_t) in[0] : 0x100;
				uint32_t entrySize = arguments->scalarInputCount > 1 ? (uint32_t) in[1] : 0x28;
				uint32_t queueSize = (entries + 1) * (entrySize + 4);
				uint32_t number = ++m_notificationQueues;
				SharedMemory* memory = region(kMemoryNotificationQueues + number, (queueSize + 12 + 0x3fff) & ~0x3fffu);
				if (!memory)
					return kIOReturnNoMemory;
				*(uint32_t*) memory->bytes = queueSize;
				uint64_t* words = (uint64_t*) out;
				words[0] = clientMemoryWord(kMemoryNotificationQueues + number);
				words[1] = number;
			}
			break;
		case 30:
			if (arguments->scalarOutputCount >= 1)
				arguments->scalarOutput[0] = arguments->scalarInputCount > 0 ? in[0] : 1;
			break;
		case 9:
			// a resource (a texture's or a buffer's memory): what is asked is 112 bytes, or 224 for a texture with
			// its description (the size in bytes at +0x48); the answer names its memory, mapped into the program, its
			// slot in the device's shared region (0xc0 bytes that are the program's to write), its number and ID
			if (room >= 88 && arguments->structureInput && arguments->structureInputSize >= 0x50)
			{
				uint64_t size = *(const uint64_t*) ((const uint8_t*) arguments->structureInput + 0x48);
				uint64_t mapped = ((size ? size : 1) + 0x3fff) & ~0x3fffull;
				uint32_t number = ++m_resources;
				if (number >= kMemoryResourceLimit || !region(kMemoryResources + number, mapped))
					return kIOReturnNoMemory;
				const uint8_t* asked = (const uint8_t*) arguments->structureInput;
				m_resourceInfo[number] = { *(const uint16_t*) (asked + 8), *(const uint16_t*) (asked + 10), size };
				// (what kind of thing of Metal's the resource is, and the plugin's reference for it: 1 a buffer; 2 a
				// texture; 6 a texture that is an IOSurface, whose ID is at +0x38 and whose description at +0x7c)
				uint32_t kind = *(const uint32_t*) (asked + 0x58), reference = *(const uint32_t*) (asked + 0x5c);
				// (13: a buffer too, the one a compute pipeline's limits are answered into when the pipeline is
				// CoreImage's or CMPhoto's own. Not taken for one, the answer went nowhere, the kernel that turns a
				// decoded HEIF picture's planes into colors was dispatched over 0 by 0 threads, and the picture
				// was black.)
				if (kind == 1 || kind == 13)
					m_buffers[reference] = number;
				else if (kind == 6 && arguments->structureInputSize >= 0x7c + 39)
					hostSurfaceTexture(reference, *(const uint32_t*) (asked + 0x38), asked + 0x7c);
				if (kind == 3)
				{
					// (a texture of several planes: SwiftUI's renderer's, of Apple's 10-bit format with alpha in a
					// second plane. After each plane's layout comes what makes the texture, as for one of the GPU's
					// own: the operation 0x34 and its size, the reference, the packed description. It is one of the
					// host's own there, in the format the host keeps such in: hostFormat.)
					for (size_t at = 0x60; at + 12 + 39 <= arguments->structureInputSize; at += 4)
						if (*(const uint32_t*) (asked + at) == 0x34 && *(const uint32_t*) (asked + at + 4) == 0x34)
						{
							hostPrivateTexture(*(const uint32_t*) (asked + at + 8), asked + at + 12);
							break;
						}
				}
				if (kind == 2 && arguments->structureInputSize >= 0xb8 + 39)
				{
					// (a texture: after the family's 0x88 bytes, a record of 0x24 bytes for each mipmap level: where
					// the level starts in the memory, its size, the bytes from one row to the next, its width, height
					// and depth; then 8 bytes, the plugin's reference for the texture, and its description, packed: a
					// byte of the type and four flags, the pixel format (2 bytes), the usage (4), width, height, depth
					// (4 each), mipmap levels, samples, array length (2 each), 2 and 8 bytes more, the four swizzle
					// channels. A texture of one level is 224 bytes in all; one with nine levels, 512: the wallpaper's
					// picture as its extension draws it. Taken as one level, the reference was read out of the second
					// level's record and no such texture was ever at the host.)
					size_t levels = 1, all = arguments->structureInputSize;
					if (all >= 0x88 + 0x24 + 52 && (all - 0x88 - 52) % 0x24 == 0)
						levels = (all - 0x88 - 52) / 0x24;
					const uint8_t* after = asked + 0x88 + levels * 0x24 + 8;
					uint32_t reference = *(const uint32_t*) after;
					m_textures[reference] = number;
					// (the first level's size and row: the memory is rounded up to whole pages and holds the other
					// levels after it, so its size divided by the height is no stride)
					hostTexture(reference, number, after + 4, levels > 1 ? *(const uint64_t*) (asked + 0x90) : size, *(const uint64_t*) (asked + 0x98));
					if (getenv("IOKITD_TRACE"))
						fprintf(stderr, "iokitd: GPU client %p: texture %u is resource %u: type %u, format %u, usage 0x%x, %u by %u, %zu level(s)\n", this, reference, number, after[4] & 0xf,
							*(const uint16_t*) (after + 5), *(const uint32_t*) (after + 7), *(const uint32_t*) (after + 11), *(const uint32_t*) (after + 15), levels);
				}
				uint64_t* words = (uint64_t*) out;
				words[0] = m_resourceCursor;
				m_resourceCursor += mapped;
				words[1] = clientMemoryWord(kMemoryResources + number);
				words[2] = resourceSlot(number);
				words[4] = (uint64_t) number << 32;
				words[5] = size;
				words[6] = 0x08000000u | (uint32_t) (globalID() & 0xffffff);
				words[7] = 0x1b0 + number;
				words[10] = size;
				if (words[2] == 0)
					return kIOReturnNoMemory;
			}
			break;
		case 6:
			if (room >= 16)
			{
				uint32_t id = (uint32_t) (globalID() & 0xffffff);
				uint64_t* words = (uint64_t*) out;
				words[0] = 0x06000000u | id;
				words[1] = 0x07000000u | id;
			}
			break;
		case 14:
			// memory shared with the kernel for a command buffer's lists (its size, then which kind)
			if (room >= 16)
			{
				uint64_t size = ((arguments->scalarInputCount > 0 ? in[0] : 0x4000) + 0x3fff) & ~0x3fffull;
				uint32_t number = ++m_sharedMemories;
				if (number >= 0x400 || !region(kMemoryShared + number, size))
					return kIOReturnNoMemory;
				uint64_t* words = (uint64_t*) out;
				words[0] = clientMemoryWord(kMemoryShared + number);
				words[1] = size | ((uint64_t) number << 32);
			}
			break;
		case kTrapBase + 257:
		{
			// three addresses in the second shared region (what is there is the program's own to write)
			static const uint32_t offsets[3] = { 0xc000, 0x18000, 0x18004 };
			uint32_t used = 0;
			for (uint32_t i = 0; i < 3 && used + 16 <= room; i++, used += 16)
			{
				uint32_t* record = (uint32_t*) (out + used);
				record[0] = i;
				record[1] = 8;
				*(uint64_t*) (record + 2) = clientMemoryWord(kMemorySecondRegion, offsets[i]);
			}
			arguments->structureOutputSize = used;
			break;
		}
		case 256:
			// A texture with no memory of the program's (the host's own to keep): its reference, then the
			// operation that makes it (0x34: its size, the reference, the packed description)
			if (arguments->structureInput && arguments->structureInputSize >= 0x10 + 39)
			{
				const uint8_t* asked = (const uint8_t*) arguments->structureInput;
				if (*(const uint32_t*) (asked + 4) == 0x34)
					hostPrivateTexture(*(const uint32_t*) (asked + 12), asked + 0x10);
			}
			break;
		case 261:
			// A texture over a buffer's memory (MTLBuffer's newTextureWithDescriptor:offset:bytesPerRow:): a number
			// for it, its reference, the operation that makes it (0x37) and its size, the reference again, the
			// buffer's reference, the offset and the bytes a row (64 bits each), then the packed description.
			// WindowServer draws from such: color ramps, masks, a single pixel of a color.
			// The same call makes two more kinds, told apart by the operation: 0x1b a view of another texture
			// (newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:: the texture's reference where the
			// buffer's is, the format and the type (16 bits each), the levels and the slices as ranges of 64-bit
			// numbers, the four swizzle channels), which iOS draws from all the time (an sRGB view of an image, one
			// slice of an atlas); and 0x38 a texture in a heap (the heap's reference, then the packed description):
			// the host's own, as the heap's memory is nothing the program reads.
			if (arguments->structureInput && arguments->structureInputSize >= 64 && *(const uint32_t*) ((const uint8_t*) arguments->structureInput + 8) == 0x1b)
			{
				const uint8_t* asked = (const uint8_t*) arguments->structureInput;
				uint32_t reference = *(const uint32_t*) (asked + 4), parent = *(const uint32_t*) (asked + 20);
				bool taken = false;
				if (host() && m_hostTextures.count(parent))
				{
					hostForgetTexture(reference);
					uint32_t swizzle = *(const uint32_t*) (asked + 60);
					vkmtl::Writer made;
					made.u64(m_hostBase | kHostTexture | reference).u64(m_hostBase | kHostTexture | parent);
					made.u32(hostFormat(*(const uint16_t*) (asked + 24))).u32(*(const uint16_t*) (asked + 26));
					made.put(asked + 28, 32);
					made.u32(swizzle != 0x05040302).u32(swizzle);
					std::vector<uint8_t> answer;
					taken = host()->call(vkmtl::kTextureView, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
					if (taken)
					{
						m_hostTextures[reference] = true;
						m_formats[reference] = hostFormat(*(const uint16_t*) (asked + 24));
						m_viewOf[reference] = parent;
					}
				}
				noteNot(reference, taken, m_hostTextures.count(parent) ? "a view the host refused" : "a view of a texture that is not there", *(const uint16_t*) (asked + 24), parent, 0);
				if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: GPU texture %u, a view of texture %u (format %u, type %u) at the host: %s\n", reference, parent,
						*(const uint16_t*) (asked + 24), *(const uint16_t*) (asked + 26), taken ? "made" : m_hostTextures.count(parent) ? "refused" : "its texture is not there");
			}
			else if (arguments->structureInput && arguments->structureInputSize >= 24 + 39 && *(const uint32_t*) ((const uint8_t*) arguments->structureInput + 8) == 0x38)
			{
				const uint8_t* asked = (const uint8_t*) arguments->structureInput;
				hostPrivateTexture(*(const uint32_t*) (asked + 4), asked + 24);
			}
			else if (arguments->structureInput && arguments->structureInputSize >= 40 + 39)
			{
				const uint8_t* asked = (const uint8_t*) arguments->structureInput;
				uint32_t reference = *(const uint32_t*) (asked + 4);
				uint64_t buffer = hostBufferFor(*(const uint32_t*) (asked + 20));
				bool taken = false;
				if (buffer && host())
				{
					hostForgetTexture(reference);
					vkmtl::TextureDescription d = described(asked + 40);
					vkmtl::Writer made;
					made.u64(m_hostBase | kHostTexture | reference).u64(buffer).put(&d, sizeof(d));
					made.u64(*(const uint64_t*) (asked + 24)).u64(*(const uint64_t*) (asked + 32)).u32(0).u32(0);
					std::vector<uint8_t> answer;
					taken = host()->call(vkmtl::kTextureNewOverBuffer, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
					if (taken)
						m_hostTextures[reference] = true;
						m_formats[reference] = d.pixelFormat, m_samples[reference] = d.sampleCount ? d.sampleCount : 1;
					auto owner = m_buffers.find(*(const uint32_t*) (asked + 20));
					if (owner != m_buffers.end())
						m_bufferTextures[reference] = { owner->second, *(const uint64_t*) (asked + 24), *(const uint64_t*) (asked + 32) * d.height };
					noteNot(reference, taken, "over a buffer, refused", d.pixelFormat, d.width, d.height);
					if (getenv("IOKITD_TRACE"))
						fprintf(stderr, "iokitd: GPU texture %u over buffer %u (%llu by %llu, format %u, at %llu, %llu bytes a row) at the host: %s\n", reference,
							*(const uint32_t*) (asked + 20), (unsigned long long) d.width, (unsigned long long) d.height, d.pixelFormat,
							(unsigned long long) *(const uint64_t*) (asked + 24), (unsigned long long) *(const uint64_t*) (asked + 32), taken ? "made" : "refused");
				}
				else
				{
					m_whyNot[reference] = "over a buffer that is not at the host";
					if (getenv("IOKITD_TRACE"))
						fprintf(stderr, "iokitd: GPU texture %u over buffer %u: no such buffer at the host\n", reference, *(const uint32_t*) (asked + 20));
				}
			}
			break;
		case 260:
			// A shader function: where its code is (a metallib, in the buffer that is the resource of the second word,
			// from the offset and of the length that follow), then the operation that makes it (0xf, with the
			// function's reference)
			if (arguments->structureInput && arguments->structureInputSize >= 36)
			{
				const uint8_t* asked = (const uint8_t*) arguments->structureInput;
				hostFunction(*(const uint32_t*) (asked + 32), *(const uint32_t*) (asked + 4), *(const uint64_t*) (asked + 8), *(const uint64_t*) (asked + 16));
			}
			break;
		case 257:
			// An object is made: its reference, then the operation that makes it, as a number, a size, the reference
			// again and what describes it. 0xe: a render pipeline, described as Metal itself packs one.
			if (arguments->structureInput && arguments->structureInputSize >= 20)
			{
				const uint8_t* asked = (const uint8_t*) arguments->structureInput;
				uint32_t operation = *(const uint32_t*) (asked + 4), reference = *(const uint32_t*) (asked + 12);
				uint32_t length = *(const uint32_t*) (asked + 16);
				if (operation == 0xe && 20 + (uint64_t) length <= arguments->structureInputSize)
					hostRenderPipeline(reference, asked + 20, length);
				else if (operation == 0xb && 20 + (uint64_t) length <= arguments->structureInputSize)
					hostComputePipeline(reference, asked + 20, length);
				else if (operation == 3 && arguments->structureInputSize >= 0x20)
					hostSampler(reference, *(const uint64_t*) (asked + 0x10), *(const float*) (asked + 0x18), *(const float*) (asked + 0x1c));
				else if (operation == 4 && arguments->structureInputSize >= 0x2c)
					hostDepthStencil(reference, (const uint32_t*) (asked + 0x10));
			}
			break;
		case 29:
			// Several command buffers submitted at once, or one whose record is longer than 64 bytes (IOGPU's
			// IOGPUCommandQueueSubmitCommandBuffers takes the trap for one short record only): the queue, a
			// word, how many and a record's size as scalars, the records one after another as the bytes. Left
			// unanswered, none of them ran and none was reported done: two threads compiling CoreImage kernels
			// at once (an icon agent drawing its first icon) waited in -[_MTLCommandBuffer waitUntilCompleted] for
			// good, and every icon was the placeholder.
			if (arguments->scalarInputCount >= 4 && arguments->structureInput && in[3] >= 0x20)
			{
				const uint8_t* records = (const uint8_t*) arguments->structureInput;
				for (uint64_t i = 0; i < in[2] && (i + 1) * in[3] <= arguments->structureInputSize; i++)
					submit((uint32_t) in[0], records + i * in[3], (uint32_t) in[3]);
				if (arguments->scalarOutputCount >= 1)
					arguments->scalarOutput[0] = 0;
			}
			break;
		case 28:
			// a command queue's notifications go to a notification queue
			if (arguments->scalarInputCount >= 2)
				m_queueNotifications[(uint32_t) in[0]] = (uint32_t) in[1];
				if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: GPU client %p: queue %u notifies on notification queue %u\n", this, (uint32_t) in[0], (uint32_t) in[1]);
			break;
		case kTrapBase + 0:
		{
			// Command buffers are submitted to a queue (its number, the length of what the third argument points to,
			// which applehost sends along as the call's bytes: at +0x10 and +0x18 the two words the program wants
			// back, the first when the commands are scheduled, the second when they are done). Nothing is drawn
			// yet: both notifications go out at once, with the time.
			arguments->structureOutputSize = 0;
			consumeDirtyRing();
			submit((uint32_t) in[0], (const uint8_t*) arguments->structureInput, arguments->structureInputSize);
			break;
		}
		case kTrapBase + 258:
			arguments->structureOutputSize = 0;
			consumeDirtyRing();
			break;
		default:
			if (selector >= kTrapBase)
				arguments->structureOutputSize = 0;
			break;
		}
		return result;
	}

private:
	// One submitted command buffer: its record names the shared memory its commands are in (the first word), and at
	// +0x10 and +0x18 holds what the program wants back when the commands are scheduled and when they are done (the
	// first only if it asked to hear of that: IOGPU counts one notification for a record without it, and calls
	// what it is sent). Both go out at once, with the time.
	void submit(uint32_t queueNumber, const uint8_t* submitted, uint32_t size)
	{
		if (!submitted || size < 0x20)
			return;
		if (getenv("IOKITD_TRACE"))
		{
			char text[2 * 96 + 1] = "";
			for (uint32_t i = 0; i < 96 && i < size; i++)
				snprintf(text + 2 * i, 3, "%02x", submitted[i]);
			fprintf(stderr, "iokitd: GPU submit to queue %u, %u bytes: %s\n", queueNumber, size, text);
		}
		if (getenv("IOKITD_TRACE"))
		{
			auto second = m_memory.find(kMemoryShared + *(const uint32_t*) (submitted + 4));
			char text[2 * 320 + 1] = "";
			for (size_t i = 0; second != m_memory.end() && i < 320 && i < second->second.size; i++)
				snprintf(text + 2 * i, 3, "%02x", second->second.bytes[i]);
			fprintf(stderr, "iokitd: GPU submit: its second memory, %u (%zu bytes): %s\n", *(const uint32_t*) (submitted + 4),
				second != m_memory.end() ? second->second.size : (size_t) 0, text);
		}
		// (How many command buffers' entries the memory holds for this submission is in the record's second memory,
		// IOGPU's list of the first one's segments: an ID, 1, a word, the header's place and length; then the ID
		// again and the number of entries, at +0x20. Entries of earlier, longer submissions stay behind them in
		// the memory: run again on every submission, they drew old frames into textures whose numbers had since
		// been given to others, a stencil texture as a pass's color among them.)
		auto second = m_memory.find(kMemoryShared + *(const uint32_t*) (submitted + 4));
		uint32_t entries = second != m_memory.end() && second->second.size >= 0x24 ? *(const uint32_t*) (second->second.bytes + 0x20) : UINT32_MAX;
		execute(*(const uint32_t*) submitted, entries);
		uint64_t now = mach_absolute_time();
		uint64_t scheduled[5] = { *(const uint64_t*) (submitted + 0x10), now, now, 0, 0 };
		uint64_t completed[5] = { *(const uint64_t*) (submitted + 0x18), now, now, 0, 0 };
		uint32_t queue = m_queueNotifications[queueNumber];
		if (scheduled[0])
			notify(queue, scheduled, sizeof(scheduled));
		if (completed[0])
			notify(queue, completed, sizeof(completed));
	}

	SharedMemory* region(uint32_t type, size_t size)
	{
		auto found = m_memory.find(type);
		if (found != m_memory.end())
			return &found->second;
		SharedMemory memory;
		if (!memory.make(size))
			return nullptr;
		return &(m_memory[type] = memory);
	}

	// IDs the kernel gives what it makes (queues, resources): one counter for the machine; what kind of thing it
	// is goes in the byte above its 24 bits (6 a device or a queue, 8 a resource)
	static uint64_t globalID()
	{
		static uint64_t last = 0x06001d00;
		return ++last;
	}

	// What was submitted: the first word of trap 0's bytes numbers the shared command memory (selector 14) that holds
	// the kernel's commands for it, one after another as a type, a size and that many bytes in all. Type 0x10000
	// runs pieces of Metal's own commands: a count, then for each the number of the resource (a buffer) they are
	// in and their length. There: the length again (8 bytes), then commands as a number, a size (with these 8
	// bytes) and their arguments, as the plugin's encoders wrote them (macos/metal-probe/ops.py lists them).
	// Done so far, in software: the clear of a render pass's color attachments. Everything else is skipped.
	// The host's objects for this connection's: a resource's memory is a buffer of the host's over the same pages
	// (its descriptor goes along), a texture one over that buffer's bytes, drawn by the host and copied back to
	// them when a command buffer that wrote it is done.
	enum : uint64_t { kHostBuffer = 1ull << 32, kHostTexture = 2ull << 32, kHostCommandBuffer = 3ull << 32, kHostQueue = 4ull << 32 };

	MetalHost* host()
	{
		MetalHost* found = MetalHost::shared();
		if (found && !m_hostBase)
		{
			m_hostBase = found->newClient();
			vkmtl::Writer queue;
			queue.u64(m_hostBase | kHostQueue);
			found->send(vkmtl::kQueueNew, queue.bytes);
		}
		return found;
	}

	bool hostBuffer(uint32_t number)
	{
		MetalHost* to = host();
		auto memory = m_memory.find(kMemoryResources + number);
		if (!to || memory == m_memory.end())
			return false;
		if (m_hostBuffers.count(number))
			return true;
		vkmtl::Writer made;
		made.u64(m_hostBase | kHostBuffer | number).u64(memory->second.size).u64(0).u64(0).u32(1).u32(1);
		std::vector<uint8_t> answer;
		if (!to->call(vkmtl::kBufferNew, made.bytes, &answer, memory->second.fd) || answer.size() < 8 || *(const int32_t*) answer.data() != 0)
		{
			fprintf(stderr, "iokitd: the Metal host did not take resource %u's memory\n", number);
			return false;
		}
		m_hostBuffers[number] = *(const uint32_t*) (answer.data() + 4) != 0; // (whether the host keeps a copy of its own)
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU resource %u (%zu bytes) at the host: %s\n", number, memory->second.size,
				m_hostBuffers[number] ? "a copy" : "the same pages");
		return true;
	}

	// The plugin's packed description of a texture, as the host's
	static vkmtl::TextureDescription described(const uint8_t* packed)
	{
		vkmtl::TextureDescription d = {};
		d.textureType = packed[0] & 0xf;
		d.pixelFormat = *(const uint16_t*) (packed + 1);
		// (the uses Metal's public ones are; and every texture one that can be drawn into: the program draws into
		// textures it made for uses of the GPU family's own, which say so in bits the host does not know)
		d.usage = (*(const uint32_t*) (packed + 3) & 0x1f) | 4;
		d.width = *(const uint32_t*) (packed + 7);
		d.height = *(const uint32_t*) (packed + 0xb);
		d.depth = *(const uint32_t*) (packed + 0xf);
		d.mipmapLevelCount = *(const uint16_t*) (packed + 0x13);
		d.sampleCount = *(const uint16_t*) (packed + 0x15);
		d.arrayLength = *(const uint16_t*) (packed + 0x17);
		d.swizzle = *(const uint32_t*) (packed + 0x23);
		return d;
	}

	void hostTexture(uint32_t reference, uint32_t number, const uint8_t* packed, uint64_t bytes, uint64_t stride)
	{
		if (!hostBuffer(number))
		{
			m_whyNot[reference] = "its memory is not at the host";
			return;
		}
		hostForgetTexture(reference);
		vkmtl::TextureDescription d = described(packed);
		// (A texture with mipmap levels is one of the host's own, with all its levels: the program fills the others
		// by blits and by generateMipmaps, which are done there, and copies out of them (a picture's average color
		// is its smallest level). Its first level is given the memory's bytes, as below, until something is drawn
		// or copied into the texture at the host.)
		std::vector<uint8_t> answer;
		bool taken = false;
		if (d.textureType == 2 && d.mipmapLevelCount <= 1)
		{
			vkmtl::Writer made;
			made.u64(m_hostBase | kHostTexture | reference).u64(m_hostBase | kHostBuffer | number).put(&d, sizeof(d));
			made.u64(0).u64(stride ? stride : d.height ? bytes / d.height : 0).u32(0).u32(0);
			taken = host()->call(vkmtl::kTextureNewOverBuffer, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
		}
		if (!taken)
		{
			// (not a texture the host can keep over the program's memory, a 3D one for instance: one of its own,
			// which is given the memory's bytes before each command buffer that draws from it)
			vkmtl::Writer made;
			made.u64(m_hostBase | kHostTexture | reference).put(&d, sizeof(d));
			taken = host()->call(vkmtl::kTextureNew, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
			// (a depth or stencil texture is never given bytes: nothing copies into one, and the program has none)
			if (taken && !formatHasDepth(d.pixelFormat) && !formatHasStencil(d.pixelFormat))
				m_hostUploads[reference] = { number, d.width, d.height, d.depth, bytes, stride };
		}
		if (taken)
			m_hostTextures[reference] = true;
			m_formats[reference] = d.pixelFormat, m_samples[reference] = d.sampleCount ? d.sampleCount : 1;
		noteNot(reference, taken, "of the program's memory, refused", d.pixelFormat, d.width, d.height);
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU texture %u at the host: %s\n", reference, taken ? "made" : "refused");
	}

	// A texture's reference is given out again once the texture is gone, and what the host kept under it (a
	// surface's memory to copy a drawing back into, say) is then another texture's: the host forgets the old one
	// before a new one takes the reference. (Method 258, which names a texture, is not its end: the texture is
	// drawn into afterwards.)
	void hostForgetTexture(uint32_t reference)
	{
		MetalHost* to = host();
		if (!to || !m_hostTextures.count(reference))
			return;
		vkmtl::Writer gone;
		gone.u64(m_hostBase | kHostTexture | reference);
		to->send(vkmtl::kObjectDelete, gone.bytes);
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU client %p: texture %u is forgotten\n", this, reference);
		m_hostTextures.erase(reference);
		m_hostUploads.erase(reference);
		m_hostPlanar.erase(reference);
		m_viewOf.erase(reference);
		m_hostDrawn.erase(reference);
	}

	// The format the host keeps a texture of the GPU's own in. Apple's extended-range 10-bit formats (550, alpha
	// in a second plane, which SwiftUI's renderer draws its layers into; 552 to 555) are no formats of the host's:
	// such a texture is one of 16-bit floats there, which holds the same values and more. Nothing reads its
	// memory but the GPU, and a pipeline that draws into one is made for the same format (hostRenderPipeline).
	// (A host that is Metal itself, macos/metalhost, has them: asked once, with a small texture of 550. There the
	// format stays what the program asked for, and what it draws is rounded as on a Mac: an icon drawn through
	// 16-bit floats instead differed from the Mac's by a level or two around every shape.)
	uint32_t hostFormat(uint32_t format)
	{
		if (!(format == 550 || (format >= 552 && format <= 555)))
			return format;
		MetalHost* to = host();
		if (m_hostExtended < 0 && to)
		{
			vkmtl::TextureDescription d = {};
			d.textureType = 2, d.pixelFormat = 550, d.width = 16, d.height = 16, d.depth = 1, d.mipmapLevelCount = 1, d.sampleCount = 1, d.arrayLength = 1;
			d.resourceOptions = 0x20 /* private */, d.usage = 0x5 /* read, render target */;
			uint64_t probe = m_hostBase | kHostTexture | 0xfffffffful;
			vkmtl::Writer made;
			made.u64(probe).put(&d, sizeof(d));
			std::vector<uint8_t> answer;
			m_hostExtended = to->call(vkmtl::kTextureNew, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
			if (m_hostExtended)
			{
				vkmtl::Writer gone;
				gone.u64(probe);
				to->send(vkmtl::kObjectDelete, gone.bytes);
			}
			if (getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: the Metal host %s Apple's extended-range formats\n", m_hostExtended ? "has" : "has not");
		}
		return m_hostExtended > 0 ? format : 115 /* RGBA16Float */;
	}

	void hostPrivateTexture(uint32_t reference, const uint8_t* packed)
	{
		MetalHost* to = host();
		if (!to)
			return;
		hostForgetTexture(reference);
		vkmtl::TextureDescription d = described(packed);
		d.pixelFormat = hostFormat(d.pixelFormat);

		vkmtl::Writer made;
		made.u64(m_hostBase | kHostTexture | reference).put(&d, sizeof(d));
		std::vector<uint8_t> answer;
		bool taken = to->call(vkmtl::kTextureNew, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
		if (taken)
			m_hostTextures[reference] = true;
			m_formats[reference] = d.pixelFormat, m_samples[reference] = d.sampleCount ? d.sampleCount : 1;
		noteNot(reference, taken, "the host's own, refused", d.pixelFormat, d.width, d.height);
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU texture %u, the host's own (type %u, format %u, usage 0x%llx, %llu by %llu) at the host: %s\n", reference, d.textureType,
				d.pixelFormat, (unsigned long long) d.usage, (unsigned long long) d.width, (unsigned long long) d.height, taken ? "made" : "refused");
	}

	// (for the trace: why a texture that is drawn from or into is not at the host)
	const char* whyNot(uint32_t reference)
	{
		auto found = m_whyNot.find(reference);
		return found == m_whyNot.end() ? "never made known to the host" : found->second.c_str();
	}
	void noteNot(uint32_t reference, bool taken, const char* how, uint32_t format, uint64_t width, uint64_t height)
	{
		if (taken)
			m_whyNot.erase(reference);
		else
		{
			char text[160];
			snprintf(text, sizeof(text), "%s, format %u, %llu by %llu", how, format, (unsigned long long) width, (unsigned long long) height);
			m_whyNot[reference] = text;
		}
	}

	void hostDrawnInto(uint32_t reference)
	{
		for (int i = 0; i < 4; i++)
		{
			auto view = m_viewOf.find(reference);
			if (view == m_viewOf.end())
				break;
			reference = view->second;
		}
		if (m_hostUploads.count(reference))
			m_hostDrawn[reference] = true;
	}

	// (a texture the host holds a copy of: the program's bytes for it, as they are now)
	void hostUpload(uint32_t reference)
	{
		// (a view's bytes are its texture's)
		for (int i = 0; i < 4; i++)
		{
			auto view = m_viewOf.find(reference);
			if (view == m_viewOf.end())
				break;
			reference = view->second;
		}
		auto planar = m_hostPlanar.find(reference);
		if (planar != m_hostPlanar.end())
		{
			// (a two-plane surface's samples as one picture of four components: see hostSurfaceTexture)
			auto found = gAppleSurfaces.find(planar->second);
			if (found == gAppleSurfaces.end() || !found->second->pixels || found->second->planeCount != 2)
				return;
			const AppleSurface* surface = found->second;
			const AppleSurface::Plane& luma = surface->planes[0];
			const AppleSurface::Plane& chroma = surface->planes[1];
			uint32_t element = luma.bytesPerElement;
			if (luma.width == 0 || luma.height == 0 || chroma.width == 0 || chroma.height == 0 || (element != 1 && element != 2)
				|| luma.offset + luma.bytesPerRow * luma.height > surface->size || chroma.offset + chroma.bytesPerRow * chroma.height > surface->size)
				return;
			const uint8_t* base = (const uint8_t*) surface->pixels;
			uint64_t perRow = luma.width * 4 * element, length = perRow * luma.height;
			vkmtl::Writer replace;
			uint64_t region[6] = { 0, 0, 0, luma.width, luma.height, 1 };
			replace.u64(m_hostBase | kHostTexture | reference).put(region, sizeof(region)).u32(0).u32(0).u64(perRow).u64(length).u64(length);
			std::vector<uint8_t> row(perRow);
			for (uint64_t y = 0; y < luma.height; y++)
			{
				const uint8_t* lumaRow = base + luma.offset + y * luma.bytesPerRow;
				const uint8_t* chromaRow = base + chroma.offset + (y * chroma.height / luma.height) * chroma.bytesPerRow;
				for (uint64_t x = 0; x < luma.width; x++)
				{
					uint64_t c = x * chroma.width / luma.width;
					if (element == 1)
					{
						uint8_t* to = row.data() + 4 * x;
						to[0] = chromaRow[2 * c + 1], to[1] = lumaRow[x], to[2] = chromaRow[2 * c], to[3] = 0xff;
					}
					else
					{
						uint16_t* to = (uint16_t*) (row.data() + 8 * x);
						const uint16_t* pair = (const uint16_t*) (chromaRow + 4 * c);
						to[0] = pair[1], to[1] = *(const uint16_t*) (lumaRow + 2 * x), to[2] = pair[0], to[3] = 0xffff;
					}
				}
				replace.put(row.data(), perRow);
			}
			host()->send(vkmtl::kTextureReplace, replace.bytes);
			return;
		}
		// (what the host drew or copied into is the host's: the program's memory for it is older)
		if (m_hostDrawn.count(reference))
			return;
		auto upload = m_hostUploads.find(reference);
		if (upload == m_hostUploads.end())
			return;
		auto memory = m_memory.find(kMemoryResources + upload->second.resource);
		if (memory == m_memory.end())
			return;
		const Upload& u = upload->second;
		uint64_t length = u.bytes < memory->second.size ? u.bytes : memory->second.size;
		uint64_t region[6] = { 0, 0, 0, u.width, u.height, u.depth ? u.depth : 1 };
		uint64_t perImage = region[5] ? length / region[5] : length, perRow = u.stride ? u.stride : u.height ? perImage / u.height : perImage;
		if (u.stride && u.height)
		{
			// (as much as the rows take, of the pages the memory is)
			perImage = u.stride * u.height;
			if (perImage * region[5] < length)
				length = perImage * region[5];
		}
		vkmtl::Writer replace;
		replace.u64(m_hostBase | kHostTexture | reference).put(region, sizeof(region)).u32(0).u32(0).u64(perRow).u64(perImage).u64(length);
		replace.put(memory->second.bytes, length);
		host()->send(vkmtl::kTextureReplace, replace.bytes);
		// (Only the first level: the smaller ones are zeros in the program's memory when the GPU generates them, and
		// given to the host they made what is drawn small black, the whole home screen. Tried also with only the
		// levels that hold something: the home screen still lost most of what it draws. Left to generateMipmaps
		// and to the copies between textures, which are done at the host.)
	}

	enum : uint64_t { kHostLibrary = 5ull << 32, kHostFunction = 6ull << 32, kHostPipeline = 7ull << 32 };

	// (what the host says went wrong, at the end of an answer: a length and that many characters)
	static std::string hostError(const std::vector<uint8_t>& answer, size_t at)
	{
		uint32_t length = 0;
		if (at + 4 <= answer.size())
			memcpy(&length, answer.data() + at, 4);
		return at + 4 + length <= answer.size() ? std::string((const char*) answer.data() + at + 4, length) : std::string();
	}

	void hostFunction(uint32_t reference, uint32_t resource, uint64_t offset, uint64_t length)
	{
		MetalHost* to = host();
		auto memory = m_memory.find(kMemoryResources + resource);
		if (!to || memory == m_memory.end() || offset + length > memory->second.size)
			return;
		// the function's metallib is a library of the host's, of which it is the one function
		vkmtl::Writer library;
		library.u64(m_hostBase | kHostLibrary | reference).u64(length).put(memory->second.bytes + offset, length);
		std::vector<uint8_t> answer;
		std::string name;
		if (to->call(vkmtl::kLibraryNew, library.bytes, &answer) && answer.size() >= 16 && *(const int32_t*) answer.data() == 0
			&& *(const uint32_t*) (answer.data() + 4) >= 1)
		{
			uint32_t nameLength = *(const uint32_t*) (answer.data() + 12);
			if (16 + (size_t) nameLength <= answer.size())
				name.assign((const char*) answer.data() + 16, nameLength);
		}
		bool made = false;
		if (!name.empty())
		{
			vkmtl::Writer function;
			function.u64(m_hostBase | kHostFunction | reference).u64(m_hostBase | kHostLibrary | reference).u32((uint32_t) name.size()).u32(0);
			function.put(name.data(), name.size());
			made = to->call(vkmtl::kFunctionNew, function.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
		}
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU function %u (%llu bytes of resource %u) at the host: %s %s\n", reference, (unsigned long long) length, resource,
				name.empty() ? "no library" : name.c_str(), made ? "made" : hostError(answer, 8).c_str());
		if (made)
			m_hostFunctions[reference] = true;
	}

	// A compute pipeline (operation 0xb): packed as a render pipeline is; its function is property 0. The host says
	// what the pipeline can do, which the plugin asks for next (command 0x1c2).
	struct ComputeLimits { uint64_t staticThreadgroupMemory, maxThreads, executionWidth; };
	void hostComputePipeline(uint32_t reference, const uint8_t* packed, uint32_t length)
	{
		MetalHost* to = host();
		if (!to)
			return;
		PropertyList described;
		described.start = packed;
		described.size = length;
		uint32_t function = described.number(0, 0);
		vkmtl::Writer made;
		made.u64(m_hostBase | kHostPipeline | reference).u64(function ? m_hostBase | kHostFunction | function : 0).u32(0).u32(0);
		std::vector<uint8_t> answer;
		bool taken = function && m_hostFunctions.count(function) && to->call(vkmtl::kComputePipelineNew, made.bytes, &answer)
			&& answer.size() >= 16 && *(const int32_t*) answer.data() == 0;
		if (taken)
		{
			const uint32_t* said = (const uint32_t*) (answer.data() + 4);
			m_computeLimits[reference] = { said[2], said[1], said[0] };
		}
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU compute pipeline %u (function %u) at the host: %s\n", reference, function,
				taken ? "made" : function ? "refused" : "no function");
	}

	void hostRenderPipeline(uint32_t reference, const uint8_t* packed, uint32_t length)
	{
		MetalHost* to = host();
		if (!to)
			return;
		PropertyList described;
		described.start = packed;
		described.size = length;
		vkmtl::RenderPipeline pipeline = {};
		uint32_t vertex = described.number(1, 0), fragment = described.number(2, 0);
		pipeline.vertexFunction = vertex ? m_hostBase | kHostFunction | vertex : 0;
		pipeline.fragmentFunction = fragment ? m_hostBase | kHostFunction | fragment : 0;
		pipeline.rasterSampleCount = described.number(4, 1);
		pipeline.alphaToCoverage = described.number(5, 0);
		pipeline.alphaToOne = described.number(6, 0);
		pipeline.rasterizationEnabled = described.number(7, 1);
		pipeline.depthFormat = described.number(9, 0);
		pipeline.stencilFormat = described.number(10, 0);
		pipeline.inputPrimitiveTopology = described.number(11, 0);
		for (int i = 0; i < 8; i++)
			pipeline.color[i] = { 0, 0, 1, 0, 0, 1, 0, 0, 0xf, 0 }; // (Metal's defaults: no blending, one and zero, add, every channel)
		PropertyList colors = described.object(8);
		for (uint32_t i = 0; i < colors.count(); i++)
		{
			PropertyList color = colors.element(i);
			uint32_t index = color.number(0, i);
			if (!color.valid() || index >= 8)
				continue;
			vkmtl::ColorAttachment& c = pipeline.color[index];
			c.pixelFormat = hostFormat(color.number(1, 0));
			c.blendingEnabled = color.number(2, 0);
			c.sourceRGB = color.number(3, 1);
			c.destinationRGB = color.number(4, 0);
			c.rgbOperation = color.number(5, 0);
			c.sourceAlpha = color.number(6, 1);
			c.destinationAlpha = color.number(7, 0);
			c.alphaOperation = color.number(8, 0);
			c.writeMask = color.number(9, 0xf);
		}
		std::vector<vkmtl::VertexLayout> layouts;
		std::vector<vkmtl::VertexAttribute> attributes;
		PropertyList vertices = described.object(3);
		if (vertices.valid())
		{
			pipeline.hasVertexDescriptor = 1;
			PropertyList list = vertices.object(0);
			for (uint32_t i = 0; i < list.count(); i++)
			{
				PropertyList a = list.element(i);
				if (a.valid())
					attributes.push_back({ a.number(0, i), a.number(1, 0), a.number(2, 0), a.number(3, 0) });
			}
			list = vertices.object(1);
			for (uint32_t i = 0; i < list.count(); i++)
			{
				PropertyList l = list.element(i);
				if (l.valid())
					layouts.push_back({ l.number(0, i), l.number(3, 0), l.number(1, 1), l.number(2, 1) });
			}
		}
		pipeline.layouts = (uint32_t) layouts.size();
		pipeline.attributes = (uint32_t) attributes.size();
		vkmtl::Writer made;
		made.u64(m_hostBase | kHostPipeline | reference).put(&pipeline, sizeof(pipeline));
		if (!layouts.empty())
			made.put(layouts.data(), layouts.size() * sizeof(layouts[0]));
		if (!attributes.empty())
			made.put(attributes.data(), attributes.size() * sizeof(attributes[0]));
		std::vector<uint8_t> answer;
		bool taken = to->call(vkmtl::kRenderPipelineNew, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU render pipeline %u (functions %u and %u, color formats %u %u %u, depth %u, stencil %u, %u samples, %zu attributes) at the host: %s\n",
				reference, vertex, fragment, pipeline.color[0].pixelFormat, pipeline.color[1].pixelFormat, pipeline.color[2].pixelFormat,
				(uint32_t) pipeline.depthFormat, (uint32_t) pipeline.stencilFormat, (uint32_t) pipeline.rasterSampleCount, attributes.size(),
				taken ? "made" : hostError(answer, 8).c_str());
		if (taken)
			m_hostPipelines[reference] = true;
	}

	enum : uint64_t { kHostSampler = 8ull << 32, kHostDepthStencil = 9ull << 32, kHostSurface = 10ull << 32 };

	// A sampler, as the plugin packs one: filters in the low bits (minification, magnification: 2 bits each), the
	// address modes at bits 8, 12 and 16 (3 bits each), the anisotropy at bit 26 (5 bits), normalized coordinates
	// at bit 31; then the level-of-detail clamps
	void hostSampler(uint32_t reference, uint64_t packed, float lodMin, float lodMax)
	{
		MetalHost* to = host();
		if (!to)
			return;
		vkmtl::Sampler sampler = {};
		sampler.minFilter = packed & 3;
		sampler.magFilter = (packed >> 2) & 3;
		sampler.mipFilter = (packed >> 4) & 3;
		sampler.sAddress = (packed >> 8) & 7;
		sampler.tAddress = (packed >> 12) & 7;
		sampler.rAddress = (packed >> 16) & 7;
		sampler.maxAnisotropy = (packed >> 26) & 31;
		sampler.normalized = (packed >> 31) & 1;
		sampler.lodMinClamp = lodMin;
		sampler.lodMaxClamp = lodMax;
		vkmtl::Writer made;
		made.u64(m_hostBase | kHostSampler | reference).put(&sampler, sizeof(sampler));
		std::vector<uint8_t> answer;
		bool taken = to->call(vkmtl::kSamplerNew, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
		if (!taken && (sampler.minFilter > 1 || sampler.magFilter > 1))
		{
			// (A filter beyond Metal's public two, the GPU family's bicubic one (2): mtlvk has none and refuses the
			// sampler. Bound as no sampler, what is drawn with it samples nothing: an app icon's shadows and the
			// lighting of its shapes, which actool draws with it, were not there. With the linear filter in its
			// place they are, a little softer than a Mac draws them: an approximation, said in the trace.)
			if (sampler.minFilter > 1)
				sampler.minFilter = 1;
			if (sampler.magFilter > 1)
				sampler.magFilter = 1;
			vkmtl::Writer again;
			again.u64(m_hostBase | kHostSampler | reference).put(&sampler, sizeof(sampler));
			taken = to->call(vkmtl::kSamplerNew, again.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
			if (getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: GPU sampler %u: a bicubic filter, linear at the host\n", reference);
		}
		if (taken)
			m_hostSamplers[reference] = true;
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU sampler %u (0x%llx) at the host: %s\n", reference, (unsigned long long) packed, taken ? "made" : "refused");
	}

	// A depth and stencil state: the depth comparison in the low 3 bits and whether depth is written in the next,
	// then for the front and the back the stencil's packed operations and its two masks (7 words: 0x2c bytes asked)
	void hostDepthStencil(uint32_t reference, const uint32_t* packed)
	{
		MetalHost* to = host();
		if (!to)
			return;
		vkmtl::DepthStencil state = {};
		state.depthCompare = packed[0] & 7;
		state.depthWrite = (packed[0] >> 3) & 1;
		// The stencil's two faces, front then back, each on when its bit of the first word is (4, 5): the comparison
		// in the low 3 bits of its word, then 3 bits for each of what to do when the stencil test fails, when the
		// depth test fails and when both pass (Metal's numbers: 0 keep, 1 zero, 2 replace, ...), and after the word
		// the read mask and the write mask. Seen from SwiftUI's renderer, which fills a path by marking the stencil
		// and then covering it: 0x407 (always; replace), 0x402 with masks 1 and 2, 0x205 (not equal; zero), 0x207.
		// Left out, every cover drew its whole geometry, and a shape's edges were a few levels off a Mac's.
		for (int face = 0; face < 2; face++)
		{
			const uint32_t* f = packed + 1 + 3 * face;
			vkmtl::Stencil& to = face == 0 ? state.front : state.back;
			to.enabled = (packed[0] >> (4 + face)) & 1;
			to.compare = f[0] & 7;
			to.stencilFail = (f[0] >> 3) & 7;
			to.depthFail = (f[0] >> 6) & 7;
			to.depthStencilPass = (f[0] >> 9) & 7;
			to.readMask = f[1];
			to.writeMask = f[2];
		}
		vkmtl::Writer made;
		made.u64(m_hostBase | kHostDepthStencil | reference).put(&state, sizeof(state));
		std::vector<uint8_t> answer;
		bool taken = to->call(vkmtl::kDepthStencilNew, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU depth and stencil state %u (0x%x; front 0x%x, masks 0x%x 0x%x; back 0x%x, masks 0x%x 0x%x) at the host: %s\n", reference,
				packed[0], packed[1], packed[2], packed[3], packed[4], packed[5], packed[6], taken ? "made" : "refused");
	}

	// A texture that is an IOSurface: the surface's memory is a buffer of the host's, the texture one over it
	void hostSurfaceTexture(uint32_t reference, uint32_t surfaceID, const uint8_t* packed)
	{
		MetalHost* to = host();
		auto found = gAppleSurfaces.find(surfaceID);
		if (!to || found == gAppleSurfaces.end() || found->second->fd[0] < 0)
		{
			if (getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: GPU texture %u of surface %u: no such surface, or no host\n", reference, surfaceID);
			return;
		}
		AppleSurface* surface = found->second;
		if (!m_hostSurfaces.count(surfaceID))
		{
			// (as long as its rows are, not the pages they are rounded up to: the host takes a surface's buffer for
			// exactly its picture)
			uint64_t length = (uint64_t) surface->bytesPerRow * surface->height;
			if (length == 0 || length > surface->fdSize[0])
				length = surface->fdSize[0];
			vkmtl::Writer buffer;
			buffer.u64(m_hostBase | kHostSurface | surfaceID).u64(length).u64(0).u64(0).u32(1).u32(1);
			std::vector<uint8_t> answer;
			if (!to->call(vkmtl::kBufferNew, buffer.bytes, &answer, surface->fd[0]) || answer.size() < 8 || *(const int32_t*) answer.data() != 0)
			{
				fprintf(stderr, "iokitd: the Metal host did not take surface %u's memory\n", surfaceID);
				return;
			}
			m_hostSurfaces[surfaceID] = true;
		}
		hostForgetTexture(reference);
		vkmtl::TextureDescription d = described(packed);
		vkmtl::Writer made;
		made.u64(m_hostBase | kHostTexture | reference).u64(m_hostBase | kHostSurface | surfaceID).put(&d, sizeof(d));
		made.u64(0).u64(surface->bytesPerRow).u32(1).u32(0);
		std::vector<uint8_t> answer;
		bool taken = to->call(vkmtl::kTextureNewOverBuffer, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
		if (taken)
			m_hostTextures[reference] = true;
			m_formats[reference] = d.pixelFormat, m_samples[reference] = d.sampleCount ? d.sampleCount : 1;
		if (!taken && surface->planeCount == 2 && surface->pixels && (surface->planes[0].bytesPerElement == 1 || surface->planes[0].bytesPerElement == 2))
		{
			// A decoded picture or a video frame: luma in one plane, the two chromas side by side in a second,
			// smaller one, and a format of the GPU's own for the pair (540 for 8 bits; 505 and 543 for 10), which
			// is no format of the host's. There it is a texture of the host's own with four components, given
			// the surface's samples before each command buffer that draws from it (hostUpload): Cr, Y, Cb as
			// red, green, blue, the order a GPU hands such a texture's samples to a shader in. (A decoder's
			// output is drawn from, not into.) Without it every HEIF picture came out black.
			vkmtl::TextureDescription own = d;
			own.pixelFormat = surface->planes[0].bytesPerElement == 1 ? 70 /* RGBA8Unorm */ : 110 /* RGBA16Unorm */;
			own.width = surface->planes[0].width;
			own.height = surface->planes[0].height;
			vkmtl::Writer made;
			made.u64(m_hostBase | kHostTexture | reference).put(&own, sizeof(own));
			taken = to->call(vkmtl::kTextureNew, made.bytes, &answer) && answer.size() >= 4 && *(const int32_t*) answer.data() == 0;
			if (taken)
			{
				m_hostTextures[reference] = true;
				m_hostPlanar[reference] = surfaceID;
			}
		}
		noteNot(reference, taken, "over a surface, refused", d.pixelFormat, d.width, d.height);
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU texture %u is surface %u (%llu by %llu, format %u, usage 0x%llx) at the host: %s\n", reference, surfaceID,
				(unsigned long long) d.width, (unsigned long long) d.height, d.pixelFormat, (unsigned long long) d.usage, taken ? "made" : "refused");
	}

	// (a buffer of Metal's, by the plugin's reference, as the host's: made there when first used)
	uint64_t hostBufferFor(uint32_t reference)
	{
		auto found = m_buffers.find(reference);
		if (found == m_buffers.end() || !hostBuffer(found->second))
			return 0;
		return m_hostBase | kHostBuffer | found->second;
	}

	// A render pass for the host, of the plugin's packed descriptor
	// (Metal's pixel formats with depth: 250 Depth16Unorm, 252 Depth32Float, 255 Depth24Unorm_Stencil8, 260
	// Depth32Float_Stencil8; with stencil: 253 Stencil8, 255, 260, 261 X32_Stencil8, 262 X24_Stencil8)
	static bool formatHasDepth(uint32_t format) { return format == 250 || format == 252 || format == 255 || format == 260; }
	static bool formatHasStencil(uint32_t format) { return format == 253 || format == 255 || format == 260 || format == 261 || format == 262; }

	// (false: nothing of the pass is at the host, and neither the pass nor its draws are given to it. A pass with
	// no attachment is refused there, and with it every other pass of its command buffer.)
	bool hostPass(const uint8_t* descriptor, vkmtl::Writer& commands)
	{
		vkmtl::Pass pass = {};
		for (int i = 0; i < 8; i++)
		{
			const uint8_t* attachment = descriptor + 0x4c + i * 0x3c;
			uint32_t reference = *(const uint32_t*) attachment, actions = *(const uint32_t*) (attachment + 0x14);
			if (reference && !m_hostTextures.count(reference) && getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: GPU pass: color %d is texture %u, which is not at the host (%s)\n", i, reference, whyNot(reference));
			if (reference && getenv("IOKITD_TRACE"))
			{
				// (what else the record says of the attachment, when it says anything: its level and slice, a texture
				// to resolve into)
				bool more = false;
				for (int k = 4; k < 0x14; k++)
					more = more || attachment[k];
				if (more || (actions >> 16) >= 2)
				{
					char text[2 * 0x1c + 1];
					for (int k = 0; k < 0x1c; k++)
						snprintf(text + 2 * k, 3, "%02x", attachment[k]);
					fprintf(stderr, "iokitd: GPU pass: color %d's record: %s\n", i, text);
				}
			}
			if (reference == 0 || !m_hostTextures.count(reference))
				continue;
			if (formatHasDepth(m_formats[reference]) || formatHasStencil(m_formats[reference]))
			{
				// (no color: the host would refuse the pass for it. Why the plugin names such a texture here is
				// not known yet.)
				if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: GPU client %p: pass: color %d is texture %u of format %u, a depth or stencil texture: left out\n", this, i, reference, m_formats[reference]);
				continue;
			}
			pass.color[i].texture = m_hostBase | kHostTexture | reference;
			hostDrawnInto(reference);
			pass.color[i].loadAction = actions & 0xffff;
			pass.color[i].storeAction = actions >> 16;
			// (After the texture: the texture a multisampled one is resolved into, then the level and the slice drawn
			// into, 16 bits each. Icons are drawn with multisampling and resolved (IconRendering), blurs level by
			// level: without these the host refused the first and drew every level of the second into level 0.)
			uint32_t resolve = *(const uint32_t*) (attachment + 4);
			pass.color[i].level = *(const uint16_t*) (attachment + 8);
			pass.color[i].slice = *(const uint16_t*) (attachment + 10);
			if (resolve && m_hostTextures.count(resolve))
			{
				// (The host refuses a multisampled pass all the same, "a render pass with SampleCounts is not built":
				// that is mtlvk's to build. Tried in its place: every texture and pipeline made with one sample and the
				// pass drawn straight into the texture it resolves into. The home screen lost most of what it shows,
				// twice, and the change was taken out. Until then iOS's icons, which IconRendering draws multisampled,
				// stay the placeholder.)
				pass.color[i].resolveTexture = m_hostBase | kHostTexture | resolve;
				hostDrawnInto(resolve);
			}
			else if (pass.color[i].storeAction == 2 || pass.color[i].storeAction == 3)
			{
				// (nothing to resolve into at the host: stored as it is, or not at all)
				pass.color[i].storeAction = pass.color[i].storeAction == 3 ? 1 : 0;
				if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: GPU pass: color %d resolves into texture %u, which is not at the host (%s)\n", i, resolve, whyNot(resolve));
			}
			memcpy(pass.color[i].clear, attachment + 0x1c, sizeof(pass.color[i].clear));
			if (getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: GPU pass: color %d is texture %u, load %u, store %u, clear %.3f %.3f %.3f %.3f\n", i, reference, actions & 0xffff,
					actions >> 16, pass.color[i].clear[0], pass.color[i].clear[1], pass.color[i].clear[2], pass.color[i].clear[3]);
		}
		// The depth and the stencil attachment come before the colors: the depth's texture at the start, its actions
		// at +0x14 and the depth it is cleared to (a double) at +0x1c; the stencil's texture at +0x28, its actions
		// at +0x3c and the value it is cleared to at +0x44. (A pipeline made for a depth or stencil format draws
		// only in a pass that has the attachment: SwiftUI's renderer's.)
		uint32_t depth = *(const uint32_t*) descriptor, stencil = *(const uint32_t*) (descriptor + 0x28);
		// (One texture is named in both places when it holds both, and also when it holds one: CoreAnimation's
		// stencil of 8 bits is its "depth" too. An attachment is only what its texture's format has: the host
		// refuses a stencil texture as depth, and a color texture as either, and with it the whole pass.)
		if (depth && !formatHasDepth(m_formats[depth]))
			depth = 0;
		if (stencil && !formatHasStencil(m_formats[stencil]))
			stencil = 0;
		// (Every attachment of a pass has the same number of samples, at the host as in Metal. Where the depth or
		// stencil texture has another number than the colors, it is left out and said so: to find out which.)
		uint32_t colorSamples = 0;
		for (int i = 0; i < 8 && !colorSamples; i++)
			if (pass.color[i].texture)
				colorSamples = m_samples[(uint32_t) pass.color[i].texture];
		for (uint32_t* attachment : { &depth, &stencil })
			if (*attachment && colorSamples && m_hostTextures.count(*attachment) && m_samples[*attachment] && m_samples[*attachment] != colorSamples)
			{
				if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: GPU pass: %s texture %u has %u samples, the colors %u: left out\n", attachment == &depth ? "depth" : "stencil",
						*attachment, m_samples[*attachment], colorSamples);
				*attachment = 0;
			}
		if (depth && m_hostTextures.count(depth))
		{
			uint32_t actions = *(const uint32_t*) (descriptor + 0x14);
			pass.depth.texture = m_hostBase | kHostTexture | depth;
			pass.depth.loadAction = actions & 0xffff;
			pass.depth.storeAction = actions >> 16;
			pass.depth.level = *(const uint16_t*) (descriptor + 8);
			pass.depth.slice = *(const uint16_t*) (descriptor + 10);
			if (pass.depth.storeAction == 2 || pass.depth.storeAction == 3)
				pass.depth.storeAction = pass.depth.storeAction == 3 ? 1 : 0; // (no depth is resolved here)
			memcpy(&pass.depth.clear[0], descriptor + 0x1c, 8);
		}
		if (stencil && m_hostTextures.count(stencil))
		{
			uint32_t actions = *(const uint32_t*) (descriptor + 0x3c);
			pass.stencil.texture = m_hostBase | kHostTexture | stencil;
			pass.stencil.loadAction = actions & 0xffff;
			pass.stencil.storeAction = actions >> 16;
			pass.stencil.level = *(const uint16_t*) (descriptor + 0x28 + 8);
			pass.stencil.slice = *(const uint16_t*) (descriptor + 0x28 + 10);
			if (pass.stencil.storeAction == 2 || pass.stencil.storeAction == 3)
				pass.stencil.storeAction = pass.stencil.storeAction == 3 ? 1 : 0;
			pass.stencil.clear[0] = *(const uint32_t*) (descriptor + 0x44);
		}
		if (getenv("IOKITD_TRACE") && (depth || stencil))
			fprintf(stderr, "iokitd: GPU pass: depth is texture %u%s, stencil is texture %u%s\n", depth, pass.depth.texture ? "" : " (not at the host)",
				stencil, pass.stencil.texture ? "" : " (not at the host)");
		if (getenv("IOKITD_TRACE"))
		{
			// (the rest of the descriptor, to read the depth and stencil attachments out of: before the colors, and after)
			char text[2 * (0x4c + 28) + 8] = "";
			for (int i = 0; i < 0x4c; i++)
				snprintf(text + 2 * i, 3, "%02x", descriptor[i]);
			text[2 * 0x4c] = ' ';
			for (int i = 0; i < 28; i++)
				snprintf(text + 2 * 0x4c + 1 + 2 * i, 3, "%02x", descriptor[0x4c + 8 * 0x3c + i]);
			fprintf(stderr, "iokitd: GPU pass: besides the colors: %s\n", text);
		}
		bool any = pass.depth.texture || pass.stencil.texture;
		for (int i = 0; i < 8; i++)
			any = any || pass.color[i].texture;
		if (!any)
		{
			if (getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: GPU pass: nothing it draws into is at the host: left out with its draws\n");
			return false;
		}
		commands.command(vkmtl::kCommandRenderPass, &pass, sizeof(pass));
		return true;
	}

	// What a submission names: the shared memory its commands are in. The memory begins with a header entry (0xf),
	// then one entry (0x10000) for each command buffer.
	void execute(uint32_t commandMemory, uint32_t entries)
	{
		auto found = m_memory.find(kMemoryShared + commandMemory);
		if (found == m_memory.end())
			return;
		const uint8_t* commands = found->second.bytes;
		size_t size = found->second.size;
		for (size_t at = 0; at + 8 <= size; )
		{
			uint32_t type = *(const uint32_t*) (commands + at), length = *(const uint32_t*) (commands + at + 4);
			if (getenv("IOKITD_TRACE"))
			{
				char text[2 * 176 + 1] = "";
				for (size_t i = 0; i < (at ? 48 : 176) && at + i < size; i++)
					snprintf(text + 2 * i, 3, "%02x", commands[at + i]);
				fprintf(stderr, "iokitd: GPU command memory %u (%zu bytes) at %zu: %s\n", commandMemory, size, at, text);
			}
			if (type == 0 || length < 8 || at + length > size)
				break;
			if (type == 0x10000 && length >= 12)
			{
				if (entries-- == 0)
					break;
				// A command buffer's commands, in pieces: each a resource and how much of it is written. They are one
				// stream: a command that does not fit the end of a piece goes on in the next, after that piece's own
				// 8 bytes. Read piece by piece, every piece but the first began somewhere inside a command, and what
				// followed was taken for commands (the blurs' second kernels were never dispatched).
				uint32_t pieces = *(const uint32_t*) (commands + at + 8);
				std::vector<uint8_t> stream;
				for (uint32_t i = 0; i < pieces && 12 + 8 * (i + 1) <= length; i++)
				{
					const uint32_t* piece = (const uint32_t*) (commands + at + 12 + 8 * i);
					auto memory = m_memory.find(kMemoryResources + piece[0]);
					if (memory == m_memory.end() || piece[1] > memory->second.size || piece[1] < 8)
						continue;
					if (getenv("IOKITD_TRACE"))
					{
						char text[2 * 32 + 1] = "";
						for (uint32_t j = 0; j < 32 && j < piece[1]; j++)
							snprintf(text + 2 * j, 3, "%02x", memory->second.bytes[j]);
						fprintf(stderr, "iokitd: GPU commands, piece %u of %u: %u bytes of resource %u: %s\n", i + 1, pieces, piece[1], piece[0], text);
					}
					// (Entries of earlier, longer submissions stay in the memory behind this one's, and nothing found
					// so far says how many are this one's: not the header entry, all zeros, and not the trap's second
					// word. A resource's commands begin with their length: an entry whose length is not that one is
					// an old entry over a resource written anew since, and running it cut commands short or ran
					// another frame's. An old entry whose resource is as it was still runs again.)
					// (the length is the first 4 bytes; the next 4 are not always 0: 4 in the stream that asks a
					// compute pipeline's limits, and unanswered, CoreSimulator's render server divides by 0)
					uint32_t written = 0;
					memcpy(&written, memory->second.bytes, 4);
					if (written != piece[1])
						continue;
					size_t from = stream.empty() ? 0 : 8;
					stream.insert(stream.end(), memory->second.bytes + from, memory->second.bytes + piece[1]);
				}
				if (!stream.empty())
					run(stream.data(), (uint32_t) stream.size());
			}
			at += length;
		}
	}

	void run(const uint8_t* stream, uint32_t length)
	{
		MetalHost* to = host();
		vkmtl::Writer commands;
		uint32_t count = 0;
		bool inPass = false, inCompute = false, imageblocks = false;
		bool boundHere[2][32] = {};
		memset(m_lastBuffer, 0, sizeof(m_lastBuffer)); // (what is bound lasts as long as the stream of commands)
		for (size_t at = 8; at + 8 <= length; )
		{
			uint32_t command = *(const uint32_t*) (stream + at), size = *(const uint32_t*) (stream + at + 4);
			if (size < 8 || at + size > length)
			{
				if (getenv("IOKITD_TRACE") && (command || size))
				{
					char text[2 * 160 + 1] = "";
					for (size_t i = 0; i < 160 && at + i < length; i++)
						snprintf(text + 2 * i, 3, "%02x", stream[at + i]);
					fprintf(stderr, "iokitd: GPU commands end at %zu of %u with what is not a command: %s\n", at, length, text);
				}
				break;
			}
			if (getenv("IOKITD_TRACE"))
			{
				// (a render pass's descriptor in full: 584 bytes)
				char text[2 * 600 + 1] = "";
				for (uint32_t i = 0; i < size - 8 && i < (command == 0x1a ? 600u : 96u); i++)
					snprintf(text + 2 * i, 3, "%02x", stream[at + 8 + i]);
				fprintf(stderr, "iokitd: GPU command 0x%x, %u bytes: %s\n", command, size - 8, text);
			}
			if (command == 0x1c2 && size - 8 >= 16)
			{
				// What a compute pipeline can do, asked of the host once the pipeline is made: the pipeline's
				// reference, a buffer's and where in it the answer goes, 28 bytes that the plugin copies into the
				// pipeline when the commands are done: the most threads a threadgroup has, the thread execution
				// width, the static threadgroup memory's length (8 bytes each, in the order of the plugin's three
				// getters), and a flag. Left unanswered they were all 0, and CoreSimulator's render server divides
				// by the width (a trap, and the simulated device shut down). The host's numbers, or with no
				// pipeline at the host what Apple's GPUs say.
				uint32_t buffer = *(const uint32_t*) (stream + at + 12);
				uint64_t offset = *(const uint64_t*) (stream + at + 16);
				auto known = m_buffers.find(buffer);
				auto memory = m_memory.find(kMemoryResources + (known != m_buffers.end() ? known->second : buffer));
				bool answered = memory != m_memory.end() && offset + 28 <= memory->second.size;
				if (answered)
				{
					uint64_t info[3] = { 1024, 32, 0 };
					auto limits = m_computeLimits.find(*(const uint32_t*) (stream + at + 8));
					if (limits != m_computeLimits.end() && limits->second.executionWidth)
						info[0] = limits->second.maxThreads, info[1] = limits->second.executionWidth, info[2] = limits->second.staticThreadgroupMemory;
					memcpy(memory->second.bytes + offset, info, sizeof(info));
					memset(memory->second.bytes + offset + 24, 0, 4);
				}
				if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: GPU compute pipeline %u's limits, into buffer %u at %llu: %s\n", *(const uint32_t*) (stream + at + 8),
						buffer, (unsigned long long) offset, answered ? "answered" : "no such buffer");
			}
			// Command 0 that is not a draw's 20 bytes is a group: two words, then commands of the usual form, which
			// are read as they come.
			if (command == 0 && size - 8 != 20 && size - 8 >= 16)
			{
				uint32_t inner = *(const uint32_t*) (stream + at + 20);
				if (inner >= 8 && inner <= size - 16)
				{
					at += 16;
					continue;
				}
			}
			// A compute pass: 0xdb starts one (its dispatch type); it has no end of its own, another pass or the end of
			// the commands is its end. In it: 0xd0 the pipeline; 0xce textures, 0xcc samplers and 0xcb buffers (the
			// first index, how many, then for each a reference, a buffer's with its offset: setBytes is a buffer of the
			// plugin's too); 0xcf a buffer's offset alone; 0xd3 a threadgroup memory's length; 0xc8 and 0xca the
			// dispatch, by threadgroups or by threads (the grid's three sizes, then a threadgroup's); 0xd7 a barrier.
			if (to && command == 0xdb && size - 8 >= 4)
			{
				if (inPass)
					commands.command(vkmtl::kRenderEnd, nullptr, 0), count++;
				if (inCompute)
					commands.command(vkmtl::kComputeEnd, nullptr, 0), count++;
				inPass = false;
				inCompute = true;
				imageblocks = false;
				uint32_t type = *(const uint32_t*) (stream + at + 8);
				commands.command(vkmtl::kComputeBegin, &type, 4);
				count++;
			}
			else if (to && inCompute && command == 0xd0 && size - 8 >= 4)
			{
				uint64_t pipeline = m_hostBase | kHostPipeline | *(const uint32_t*) (stream + at + 8);
				commands.command(vkmtl::kComputePipeline, &pipeline, 8);
				count++;
				imageblocks = false;
			}
			else if (to && inCompute && command == 0xce && size - 8 >= 8)
			{
				const uint8_t* a = stream + at + 8;
				uint32_t first = *(const uint32_t*) a, many = *(const uint32_t*) (a + 4);
				for (uint32_t i = 0; i < many && 8 + 4 * (i + 1) <= size - 8; i++)
				{
					uint32_t reference = *(const uint32_t*) (a + 8 + 4 * i);
					hostUpload(reference);
					struct __attribute__((packed)) { uint64_t texture; uint32_t index; } bind =
						{ reference && m_hostTextures.count(reference) ? m_hostBase | kHostTexture | reference : 0, first + i };
					if (getenv("IOKITD_TRACE") && reference && !bind.texture)
						fprintf(stderr, "iokitd: GPU compute texture %u (not at the host: %s)\n", reference, whyNot(reference));
					commands.command(vkmtl::kComputeTexture, &bind, sizeof(bind));
					count++;
				}
			}
			else if (to && inCompute && command == 0xcc && size - 8 >= 8)
			{
				const uint8_t* a = stream + at + 8;
				uint32_t first = *(const uint32_t*) a, many = *(const uint32_t*) (a + 4);
				for (uint32_t i = 0; i < many && 8 + 4 * (i + 1) <= size - 8; i++)
				{
					uint32_t reference = *(const uint32_t*) (a + 8 + 4 * i);
					struct __attribute__((packed)) { uint64_t sampler; uint32_t index, hasLod; float lodMin, lodMax; } bind =
						{ reference ? m_hostBase | kHostSampler | reference : 0, first + i, 0, 0, 0 };
					commands.command(vkmtl::kComputeSampler, &bind, sizeof(bind));
					count++;
				}
			}
			else if (to && inCompute && command == 0xcb && size - 8 >= 8)
			{
				const uint8_t* a = stream + at + 8;
				uint32_t first = *(const uint32_t*) a, many = *(const uint32_t*) (a + 4);
				for (uint32_t i = 0; i < many && 8 + 12 * (i + 1) <= size - 8; i++)
				{
					struct __attribute__((packed)) { uint64_t buffer, offset; uint32_t index; } bind = { hostBufferFor(*(const uint32_t*) (a + 8 + 12 * i)), 0, first + i };
					memcpy(&bind.offset, a + 8 + 12 * i + 4, 8);
					commands.command(vkmtl::kComputeBuffer, &bind, sizeof(bind));
					count++;
				}
			}
			else if (to && inCompute && command == 0xcf && size - 8 >= 12)
			{
				const uint8_t* a = stream + at + 8;
				struct __attribute__((packed)) { uint64_t offset; uint32_t index; } moved = { 0, *(const uint32_t*) a };
				memcpy(&moved.offset, a + 4, 8);
				commands.command(vkmtl::kComputeBufferOffset, &moved, sizeof(moved));
				count++;
			}
			else if (to && inCompute && command == 0xd3 && size - 8 >= 12)
			{
				// (the length, then the index: as the host takes them; the plugin's order is the index first if its
				// first word is small and the second a multiple of 16)
				const uint32_t* a = (const uint32_t*) (stream + at + 8);
				uint32_t pair[2] = { a[0], a[1] };
				if (a[0] < 32 && a[1] >= 16)
					pair[0] = a[1], pair[1] = a[0];
				commands.command(vkmtl::kComputeThreadgroupMemory, pair, sizeof(pair));
				count++;
			}
			else if (to && inCompute && command == 0xd8 && size - 8 >= 8)
			{
				// (setImageblockWidth:height: the size of the kernel's imageblock, memory of Apple's tile-based GPUs that
				// the host keeps as its threadgroup's. CoreAnimation's blurs and CoreImage's kernels all set one. The host
				// has to be told: at its 1 by 1, a kernel wrote 32 by 32 cells past the host's memory and stopped it.
				// A host without the command, x86Sim's mtlvk as it comes, is not sent these kernels' dispatches:
				// IOKITD_NO_IMAGEBLOCK_KERNELS.)
				imageblocks = true;
				if (!getenv("IOKITD_NO_IMAGEBLOCK_KERNELS"))
				{
					commands.command(vkmtl::kComputeImageblockSize, stream + at + 8, 8);
					count++;
				}
			}
			else if (to && inCompute && (command == 0xc8 || command == 0xca) && size - 8 >= 48)
			{
				struct { uint32_t kind, unused; uint64_t sizes[6]; } dispatch = { command == 0xc8, 0, {} };
				memcpy(dispatch.sizes, stream + at + 8, 48);
				bool empty = false;
				for (int i = 0; i < 6; i++)
					empty = empty || dispatch.sizes[i] == 0;
				if (!empty && (!imageblocks || !getenv("IOKITD_NO_IMAGEBLOCK_KERNELS")))
				{
					commands.command(vkmtl::kComputeDispatch, &dispatch, sizeof(dispatch));
					count++;
				}
				else if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: GPU compute dispatch left out (%s)\n", empty ? "an empty size" : "imageblocks");
				if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: GPU compute dispatch by %s: %llu x %llu x %llu, a threadgroup %llu x %llu x %llu\n", command == 0xc8 ? "threadgroups" : "threads",
						(unsigned long long) dispatch.sizes[0], (unsigned long long) dispatch.sizes[1], (unsigned long long) dispatch.sizes[2],
						(unsigned long long) dispatch.sizes[3], (unsigned long long) dispatch.sizes[4], (unsigned long long) dispatch.sizes[5]);
			}
			else if (to && inCompute && command == 0xd7 && size - 8 >= 4)
			{
				uint64_t scope = *(const uint32_t*) (stream + at + 8);
				commands.command(vkmtl::kComputeBarrier, &scope, 8);
				count++;
			}
			else if (command == 0x1a && size - 8 >= 584)
			{
				// (a pass starts with nothing bound: a buffer bound before is bound again when only its offset is set)
				memset(boundHere, 0, sizeof(boundHere));
				if (!to)
					renderPass(stream + at + 8);
				else
				{
					if (inCompute)
						commands.command(vkmtl::kComputeEnd, nullptr, 0), count++;
					inCompute = false;
					if (inPass)
						commands.command(vkmtl::kRenderEnd, nullptr, 0), count++;
					inPass = hostPass(stream + at + 8, commands);
					if (inPass)
						count++;
				}
			}
			else if (to && inPass && command == 0x74 && size - 8 >= 4)
			{
				// setRenderPipelineState: the pipeline's reference
				uint64_t pipeline = m_hostBase | kHostPipeline | *(const uint32_t*) (stream + at + 8);
				commands.command(vkmtl::kRenderPipeline, &pipeline, 8);
				count++;
			}
			else if (to && inPass && (command == 0x7d || command == 0x6e) && size - 8 >= 8)
			{
				// setVertexBuffers (0x7d), setFragmentBuffers (0x6e): the first index and how many, then for each
				// the buffer's reference and its offset (12 bytes)
				const uint8_t* a = stream + at + 8;
				uint32_t first = *(const uint32_t*) a, many = *(const uint32_t*) (a + 4);
				for (uint32_t i = 0; i < many && 8 + 12 * (i + 1) <= size - 8; i++)
				{
					struct { uint64_t buffer, offset; uint32_t stage, index; } bind = { hostBufferFor(*(const uint32_t*) (a + 8 + 12 * i)), 0, command == 0x6e, first + i };
					memcpy(&bind.offset, a + 8 + 12 * i + 4, 8);
					if (first + i < 32)
					{
						m_lastBuffer[bind.stage][first + i] = bind.buffer;
						boundHere[bind.stage][first + i] = true;
					}
					commands.command(vkmtl::kRenderBuffer, &bind, sizeof(bind));
					count++;
				}
			}
			else if (to && inPass && (command == 0x7e || command == 0x6f) && size - 8 >= 12)
			{
				// setVertexBufferOffset (0x7e), setFragmentBufferOffset (0x6f): the index, then the offset
				const uint8_t* a = stream + at + 8;
				struct { uint64_t offset; uint32_t stage, index; } moved = { 0, command == 0x6f, *(const uint32_t*) a };
				memcpy(&moved.offset, a + 4, 8);
				if (moved.index < 32 && !boundHere[moved.stage][moved.index] && m_lastBuffer[moved.stage][moved.index])
				{
					// (the plugin sets only the offset of a buffer it bound in an earlier pass: Apple's host keeps
					// the bindings from pass to pass; Metal's encoders start with none)
					struct { uint64_t buffer, offset; uint32_t stage, index; } bind = { m_lastBuffer[moved.stage][moved.index], moved.offset, moved.stage, moved.index };
					commands.command(vkmtl::kRenderBuffer, &bind, sizeof(bind));
					boundHere[moved.stage][moved.index] = true;
				}
				else if (moved.index >= 32 || boundHere[moved.stage][moved.index])
					commands.command(vkmtl::kRenderBufferOffset, &moved, sizeof(moved));
				else
					count--; // (nothing known to be bound there: nothing to move)
				count++;
			}
			else if (to && inPass && (command == 0x72 || command == 0x81) && size - 8 >= 8)
			{
				// setFragmentTextures (0x72), setVertexTextures (0x81): the first index and how many, then references
				const uint8_t* a = stream + at + 8;
				uint32_t first = *(const uint32_t*) a, many = *(const uint32_t*) (a + 4);
				for (uint32_t i = 0; i < many && 8 + 4 * (i + 1) <= size - 8; i++)
				{
					uint32_t reference = *(const uint32_t*) (a + 8 + 4 * i);
					struct { uint64_t texture; uint32_t stage, index; } bind = { reference && m_hostTextures.count(reference) ? m_hostBase | kHostTexture | reference : 0,
						command == 0x72, first + i };
					hostUpload(reference);
					if (getenv("IOKITD_TRACE") && reference)
					{
						// (how much of the texture's memory is not zero: whether there is anything to draw from)
						auto named = m_textures.find(reference);
						auto memory = named == m_textures.end() ? m_memory.end() : m_memory.find(kMemoryResources + named->second);
						size_t set = 0, of = 0;
						auto over = m_bufferTextures.find(reference);
						if (memory == m_memory.end() && over != m_bufferTextures.end())
						{
							// (a texture over a buffer: its part of the buffer, every byte)
							auto buffer = m_memory.find(kMemoryResources + over->second.resource);
							if (buffer != m_memory.end() && over->second.offset + over->second.length <= buffer->second.size)
							{
								of = over->second.length * 64;
								for (size_t k = 0; k < over->second.length; k++)
									set += buffer->second.bytes[over->second.offset + k] != 0;
							}
						}
						else if (memory != m_memory.end())
						{
							of = memory->second.size;
							for (size_t k = 0; k < of; k += 64)
								set += memory->second.bytes[k] != 0 || memory->second.bytes[k + 1] != 0 || memory->second.bytes[k + 2] != 0 || memory->second.bytes[k + 3] != 0;
						}
						fprintf(stderr, "iokitd: GPU draw from texture %u%s%s: %zu of %zu sampled pixels set\n", reference, bind.texture ? "" : " (not at the host): ", bind.texture ? "" : whyNot(reference), set, of / 64);
					}
					commands.command(vkmtl::kRenderTexture, &bind, sizeof(bind));
					count++;
				}
			}
			else if (to && inPass && (command == 0x70 || command == 0x7f) && size - 8 >= 8)
			{
				// setFragmentSamplerStates (0x70), setVertexSamplerStates (0x7f): likewise
				const uint8_t* a = stream + at + 8;
				uint32_t first = *(const uint32_t*) a, many = *(const uint32_t*) (a + 4);
				for (uint32_t i = 0; i < many && 8 + 4 * (i + 1) <= size - 8; i++)
				{
					uint32_t reference = *(const uint32_t*) (a + 8 + 4 * i);
					// (a sampler that was never described, as the one the plugin has from the start: a plain one,
					// linear, clamped to the edge, with normalized coordinates)
					if (reference && !m_hostSamplers.count(reference))
						hostSampler(reference, 0x80000000ull | 1 | (1 << 2), 0, 1000);
					struct { uint64_t sampler; uint32_t stage, index, hasLod; float lodMin, lodMax; uint32_t pad; } bind =
						{ reference ? m_hostBase | kHostSampler | reference : 0, command == 0x70, first + i, 0, 0, 0, 0 };
					commands.command(vkmtl::kRenderSampler, &bind, sizeof(bind));
					count++;
				}
			}
			else if (to && inPass && command == 0x82 && size - 8 >= 48)
				commands.command(vkmtl::kRenderViewport, stream + at + 8, 48), count++; // six doubles: x, y, width, height, near, far
			else if (to && inPass && command == 0x75 && size - 8 >= 32)
				commands.command(vkmtl::kRenderScissor, stream + at + 8, 32), count++; // x, y, width, height
			else if (to && inPass && command == 0x6b && size - 8 == 8)
			{
				uint32_t cull[2] = { *(const uint32_t*) (stream + at + 8), 0 };
				commands.command(vkmtl::kRenderCull, cull, sizeof(cull)), count++;
			}
			else if (to && inPass && command == 0x73 && size - 8 == 8)
			{
				uint32_t winding[2] = { *(const uint32_t*) (stream + at + 8), 0 };
				commands.command(vkmtl::kRenderWinding, winding, sizeof(winding)), count++;
			}
			else if (to && inPass && command == 0x68 && size - 8 >= 4)
			{
				uint32_t reference = *(const uint32_t*) (stream + at + 8);
				uint64_t state = reference ? m_hostBase | kHostDepthStencil | reference : 0;
				commands.command(vkmtl::kRenderDepthStencil, &state, 8), count++;
			}
			else if (to && inPass && command == 0x77 && size - 8 >= 8)
			{
				// setStencilReferenceValue, front and back: what a stencil test compares with. Without it every
				// test is against 0, and what CoreAnimation clips to a mask (icons, widgets) is clipped away.
				commands.command(vkmtl::kRenderStencilReference, stream + at + 8, 8);
				count++;
			}
			else if (to && inPass && command == 0x65 && size - 8 >= 16)
			{
				commands.command(vkmtl::kRenderBlendColor, stream + at + 8, 16); // setBlendColorRed:green:blue:alpha:
				count++;
			}
			else if (to && command >= 0x12c && command <= 0x143)
			{
				// A blit encoder's commands (copies between textures and buffers, mipmaps, fills): another encoder,
				// so the pass before it is over (left in a render pass, the small records that go with them were
				// read as draws, of primitives no Metal has). Copies from a texture and mipmaps are done at the
				// host; copies from a buffer and fills are not yet.
				if (inPass)
					commands.command(vkmtl::kRenderEnd, nullptr, 0), count++;
				if (inCompute)
					commands.command(vkmtl::kComputeEnd, nullptr, 0), count++;
				inPass = inCompute = false;
				const uint8_t* a = stream + at + 8;
				auto texture = [&](uint32_t reference) -> uint64_t { return reference && m_hostTextures.count(reference) ? m_hostBase | kHostTexture | reference : 0; };
				if (command == 0x12f && size - 8 >= 88)
				{
					// copyFromTexture:...toTexture:...: the two textures, the source's origin and the size (three
					// 64-bit numbers each), the destination's origin, then slice and level of each (16 bits each)
					uint64_t source = texture(*(const uint32_t*) a), destination = texture(*(const uint32_t*) (a + 4));
					const uint16_t* places = (const uint16_t*) (a + 80);
					// (between two formats Metal refuses the copy, and the host with it the whole command buffer)
					if (source && destination && m_formats[*(const uint32_t*) a] != m_formats[*(const uint32_t*) (a + 4)])
					{
						if (getenv("IOKITD_TRACE"))
							fprintf(stderr, "iokitd: GPU copy from texture %u (format %u) to texture %u (format %u): left out\n", *(const uint32_t*) a,
								m_formats[*(const uint32_t*) a], *(const uint32_t*) (a + 4), m_formats[*(const uint32_t*) (a + 4)]);
					}
					else if (source && destination)
					{
						hostUpload(*(const uint32_t*) a);
						hostUpload(*(const uint32_t*) (a + 4));
						hostDrawnInto(*(const uint32_t*) (a + 4));
						vkmtl::Writer copy;
						copy.u64(source).u32(places[0]).u32(places[1]).put(a + 8, 48);
						copy.u64(destination).u32(places[2]).u32(places[3]).put(a + 56, 24);
						commands.command(vkmtl::kBlitTextureToTexture, copy.bytes.data(), (uint32_t) copy.bytes.size());
						count++;
					}
					else if (getenv("IOKITD_TRACE"))
						fprintf(stderr, "iokitd: GPU copy from texture %u to texture %u: not both at the host\n", *(const uint32_t*) a, *(const uint32_t*) (a + 4));
				}
				else if (command == 0x12e && size - 8 >= 88)
				{
					// copyFromTexture:...toBuffer:...: the texture, the buffer, the origin and the size, then where
					// in the buffer, the bytes a row and an image, the texture's slice and level
					uint64_t source = texture(*(const uint32_t*) a), destination = hostBufferFor(*(const uint32_t*) (a + 4));
					const uint16_t* places = (const uint16_t*) (a + 80);
					if (source && destination)
					{
						vkmtl::Writer copy;
						copy.u64(source).u32(places[0]).u32(places[1]).put(a + 8, 48);
						copy.u64(destination).put(a + 56, 24);
						commands.command(vkmtl::kBlitTextureToBuffer, copy.bytes.data(), (uint32_t) copy.bytes.size());
						count++;
					}
					else if (getenv("IOKITD_TRACE"))
						fprintf(stderr, "iokitd: GPU copy from texture %u to buffer %u: not both at the host\n", *(const uint32_t*) a, *(const uint32_t*) (a + 4));
				}
				else if (command == 0x133 && size - 8 >= 4)
				{
					uint64_t of = texture(*(const uint32_t*) a); // generateMipmapsForTexture:
					if (of)
					{
						hostUpload(*(const uint32_t*) a);
						hostDrawnInto(*(const uint32_t*) a);
						commands.command(vkmtl::kBlitMipmaps, &of, 8);
						count++;
					}
				}
			}
			else if (to && inPass && command == 0x7 && size - 8 >= 12)
			{
				// drawIndexedPrimitives, small: the primitive's type and the index type (16 bits each), the index
				// buffer's reference, how many indices and the offset in the buffer (16 bits each)
				const uint8_t* a = stream + at + 8;
				struct { uint32_t primitive, indexCount, indexType, instanceCount; uint64_t indexBuffer, indexOffset; int32_t baseVertex; uint32_t baseInstance; } draw =
					{ *(const uint16_t*) a, *(const uint16_t*) (a + 8), *(const uint16_t*) (a + 2), 1, hostBufferFor(*(const uint32_t*) (a + 4)), *(const uint16_t*) (a + 10), 0, 0 };
				if (draw.indexType <= 1 && draw.indexBuffer)
					commands.command(vkmtl::kRenderDrawIndexed, &draw, sizeof(draw));
				else
					count--; // (an index type Metal has not, or no index buffer at the host: not a draw the host can make)
				count++;
			}
			else if (to && inPass && command == 0x6 && size - 8 >= 24)
			{
				// ... large: the count and the offset as 64 bits
				const uint8_t* a = stream + at + 8;
				struct { uint32_t primitive, indexCount, indexType, instanceCount; uint64_t indexBuffer, indexOffset; int32_t baseVertex; uint32_t baseInstance; } draw =
					{ *(const uint16_t*) a, (uint32_t) *(const uint64_t*) (a + 8), *(const uint16_t*) (a + 2), 1, hostBufferFor(*(const uint32_t*) (a + 4)), *(const uint64_t*) (a + 16), 0, 0 };
				if (draw.indexType <= 1 && draw.indexBuffer)
					commands.command(vkmtl::kRenderDrawIndexed, &draw, sizeof(draw));
				else
					count--; // (an index type Metal has not, or no index buffer at the host: not a draw the host can make)
				count++;
			}
			else if (to && inPass && command == 0x9 && size - 8 >= 14)
			{
				// drawIndexedPrimitives with instances, small: as 0x7, then how many instances (16 bits) and 16 bits more,
				// 0 or 256, not understood (taken for the base vertex, an app icon's render came out the same)
				const uint8_t* a = stream + at + 8;
				struct { uint32_t primitive, indexCount, indexType, instanceCount; uint64_t indexBuffer, indexOffset; int32_t baseVertex; uint32_t baseInstance; } draw =
					{ *(const uint16_t*) a, *(const uint16_t*) (a + 8), *(const uint16_t*) (a + 2), *(const uint16_t*) (a + 12), hostBufferFor(*(const uint32_t*) (a + 4)), *(const uint16_t*) (a + 10), 0, 0 };
				if (draw.indexType <= 1 && draw.indexBuffer)
					commands.command(vkmtl::kRenderDrawIndexed, &draw, sizeof(draw));
				else
					count--; // (an index type Metal has not, or no index buffer at the host: not a draw the host can make)
				count++;
			}
			else if (to && inPass && command == 0x8 && size - 8 >= 32)
			{
				// ... large: the count, the offset and the instances as 64 bits
				const uint8_t* a = stream + at + 8;
				struct { uint32_t primitive, indexCount, indexType, instanceCount; uint64_t indexBuffer, indexOffset; int32_t baseVertex; uint32_t baseInstance; } draw =
					{ *(const uint16_t*) a, (uint32_t) *(const uint64_t*) (a + 8), *(const uint16_t*) (a + 2), (uint32_t) *(const uint64_t*) (a + 24), hostBufferFor(*(const uint32_t*) (a + 4)), *(const uint64_t*) (a + 16), 0, 0 };
				if (draw.indexType <= 1 && draw.indexBuffer)
					commands.command(vkmtl::kRenderDrawIndexed, &draw, sizeof(draw));
				else
					count--; // (an index type Metal has not, or no index buffer at the host: not a draw the host can make)
				count++;
			}
			else if (to && inPass && command == 0x3 && size - 8 >= 8)
			{
				// drawPrimitives with instances, small: the first vertex, how many, the instances, the type (16 bits each)
				const uint8_t* a = stream + at + 8;
				uint32_t draw[6] = { *(const uint16_t*) (a + 6), *(const uint16_t*) a, *(const uint16_t*) (a + 2), *(const uint16_t*) (a + 4), 0, 0 };
				if (draw[0] <= 4) // (a primitive type Metal has)
				{
					commands.command(vkmtl::kRenderDraw, draw, sizeof(draw));
					count++;
				}
			}
			else if (to && inPass && command == 0x1 && size - 8 == 8)
			{
				// drawPrimitives, small: the primitive's type, then the first vertex and how many (16 bits each)
				const uint8_t* a = stream + at + 8;
				uint32_t draw[6] = { *(const uint32_t*) a, *(const uint16_t*) (a + 4), *(const uint16_t*) (a + 6), 1, 0, 0 };
				// (The same number, with 8 bytes that are the next command's number and size, goes before a command
				// whose bindings the encoder writes out first: "0x6e, 0x1c" before setFragmentBuffers. That is no
				// draw of 110 kinds of primitive; taken for one, the host refused the whole command buffer.)
				if (draw[0] <= 4)
				{
					commands.command(vkmtl::kRenderDraw, draw, sizeof(draw));
					count++;
				}
			}
			at += size;
		}
		if (!to || count == 0)
			return;
		if (inPass)
			commands.command(vkmtl::kRenderEnd, nullptr, 0), count++;
		if (inCompute)
			commands.command(vkmtl::kComputeEnd, nullptr, 0), count++;
		uint64_t commandBuffer = m_hostBase | kHostCommandBuffer | ++m_hostCommandBuffers;
		vkmtl::Writer commit;
		commit.u64(m_hostBase | kHostQueue).u64(commandBuffer).u32(count).u32(0).put(commands.bytes.data(), commands.bytes.size());
		if (!to->send(vkmtl::kCommit, commit.bytes))
			return;
		uint32_t status = to->waitDone(commandBuffer);
		if (getenv("IOKITD_TRACE"))
			fprintf(stderr, "iokitd: GPU command buffer done at the host: status %u\n", status);
	}

	// A render pass begins (command 0x1a, 584 bytes: MTLRenderPassDescriptor as the plugin packs it). Its eight
	// color attachments are 0x3c bytes each from +0x4c: the texture's reference, ..., at +0x14 the load action
	// (low half; 2 is clear) and the store action (high half), at +0x1c the clear color, four doubles.
	void renderPass(const uint8_t* descriptor)
	{
		for (int i = 0; i < 8; i++)
		{
			const uint8_t* attachment = descriptor + 0x4c + i * 0x3c;
			uint32_t reference = *(const uint32_t*) attachment, actions = *(const uint32_t*) (attachment + 0x14);
			auto named = m_textures.find(reference);
			if (reference == 0 || (actions & 0xffff) != 2 || named == m_textures.end())
				continue;
			uint32_t texture = named->second;
			double color[4];
			memcpy(color, attachment + 0x1c, sizeof(color));
			auto memory = m_memory.find(kMemoryResources + texture);
			auto info = m_resourceInfo.find(texture);
			if (memory == m_memory.end() || info == m_resourceInfo.end())
				continue;
			size_t pixels = (size_t) info->second.width * info->second.height;
			if (pixels == 0 || pixels * 4 > memory->second.size)
				continue;
			// (as BGRA, 8 bits each: the only format looked at yet)
			auto byte = [](double v) -> uint32_t { return v <= 0 ? 0 : v >= 1 ? 255 : (uint32_t) (v * 255 + 0.5); };
			uint32_t pixel = byte(color[2]) | byte(color[1]) << 8 | byte(color[0]) << 16 | byte(color[3]) << 24;
			uint32_t* out = (uint32_t*) memory->second.bytes;
			for (size_t k = 0; k < pixels; k++)
				out[k] = pixel;
			if (getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: GPU clear of resource %u (%u by %u) to %g %g %g %g\n", texture, info->second.width, info->second.height,
					color[0], color[1], color[2], color[3]);
		}
	}

	// The ring of dirty resources (what the program changed in a resource's memory, for the host to take over; the
	// memory is the same here): everything in it is taken as read. Where it is read from is the first word of the
	// piece at 0xc000 of the second region, where the program writes the first word of the piece at 0x18000.
	void consumeDirtyRing()
	{
		auto found = m_memory.find(kMemorySecondRegion);
		if (found == m_memory.end())
			return;
		uint32_t written = __atomic_load_n((uint32_t*) (found->second.bytes + 0x18000), __ATOMIC_ACQUIRE);
		__atomic_store_n((uint32_t*) (found->second.bytes + 0xc000), written, __ATOMIC_RELEASE);
	}

	// An entry for a notification queue (an IODataQueue: its size, where it is read from, where it is written to,
	// then entries of a length and that many bytes), and a message to its port when it was empty
	void notify(uint32_t number, const void* data, uint32_t size)
	{
		auto found = m_memory.find(kMemoryNotificationQueues + number);
		if (found == m_memory.end())
		{
			if (getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: no notification queue %u: a notification of %u bytes is not sent\n", number, size);
			return;
		}
		uint32_t* header = (uint32_t*) found->second.bytes;
		uint8_t* entries = found->second.bytes + 12;
		uint32_t queueSize = header[0], head = __atomic_load_n(&header[1], __ATOMIC_ACQUIRE), tail = header[2];
		uint32_t entrySize = size + 4, newTail;
		if (tail >= head)
		{
			if (tail + entrySize <= queueSize)
			{
				memcpy(entries + tail, &size, 4);
				memcpy(entries + tail + 4, data, size);
				newTail = tail + entrySize;
			}
			else if (head > entrySize)
			{
				// (around the end: the length is left where the entry would have been, the entry goes to the start)
				if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: GPU client %p: notification queue %u (%u bytes) goes around: head %u, tail %u, an entry of %u\n", this, number, queueSize, head, tail, entrySize);
				if (queueSize - tail >= 4)
					memcpy(entries + tail, &size, 4);
				memcpy(entries, &size, 4);
				memcpy(entries + 4, data, size);
				newTail = entrySize;
			}
			else
			{
				if (getenv("IOKITD_TRACE"))
					fprintf(stderr, "iokitd: notification queue %u is full: a notification is not sent\n", number);
				return;
			}
		}
		else if (head - tail > entrySize)
		{
			memcpy(entries + tail, &size, 4);
			memcpy(entries + tail + 4, data, size);
			newTail = tail + entrySize;
		}
		else
		{
			if (getenv("IOKITD_TRACE"))
				fprintf(stderr, "iokitd: notification queue %u is full: a notification is not sent\n", number);
			return;
		}
		__atomic_store_n(&header[2], newTail, __ATOMIC_RELEASE);
		auto port = m_notificationPorts.find(number);
		// (A wake for every entry, not only for the first of an empty queue: the head read above is old by now, and a
		// reader that emptied the queue since and went to wait would never hear of this entry. Seen as an icon
		// agent waiting for good in -[_MTLCommandBuffer waitUntilCompleted], and every icon a placeholder. A port
		// that already holds a wake does not take another, which is as well.)
		if (port != m_notificationPorts.end())
		{
			mach_msg_header_t message = {};
			message.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
			message.msgh_size = sizeof(message);
			message.msgh_remote_port = port->second;
			kern_return_t sent = mach_msg(&message, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(message), 0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
			if (getenv("IOKITD_TRACE") && sent != KERN_SUCCESS && sent != MACH_SEND_TIMED_OUT)
				fprintf(stderr, "iokitd: notification queue %u: its port did not take the message: 0x%x\n", number, sent);
		}
	}

	// A resource's slot: the first 255 are in the second region (0xc0 bytes each; what follows there, from 0xc000,
	// is what trap 257 names), further ones in blocks of their own
	uint64_t resourceSlot(uint32_t number)
	{
		if (number < 256)
			return clientMemoryWord(kMemorySecondRegion, number * 0xc0);
		uint32_t block = number / 256;
		if (block >= 0x800 || !region(kMemorySlots + block, 0x10000))
			return 0;
		return clientMemoryWord(kMemorySlots + block, (number % 256) * 0xc0);
	}

	// The host's capabilities as a virtual Mac on Apple silicon reports them (selector 265): the limits and
	// features Metal's plugin shows as the device's (their names are in the plugin: MSAASamples, ..., HostChipID, a
	// byte for each that says it is defined, then the Metal shader version), as traced.
	static const uint8_t kHostCapabilities[292];

	std::map<uint32_t, SharedMemory> m_memory;
	std::map<uint64_t, mach_port_t> m_notificationPorts;
	std::map<uint32_t, uint32_t> m_queueNotifications;
	struct ResourceInfo { uint16_t width, height; uint64_t size; };
	std::map<uint32_t, ResourceInfo> m_resourceInfo;
	std::map<uint32_t, uint32_t> m_textures; // the plugin's reference for a texture -> its resource
	uint64_t m_hostBase = 0, m_hostCommandBuffers = 0;
	std::map<uint32_t, bool> m_hostBuffers, m_hostTextures, m_hostFunctions, m_hostPipelines, m_hostSurfaces;
	std::map<uint32_t, uint32_t> m_buffers; // the plugin's reference for a buffer -> its resource
	std::map<uint32_t, uint32_t> m_viewOf; // a texture that is a view -> the texture it is a view of
	std::map<uint32_t, uint32_t> m_formats; // a texture at the host -> its pixel format there
	std::map<uint32_t, uint32_t> m_samples; // ... and how many samples a pixel of it has
	std::map<uint32_t, std::string> m_whyNot; // (for the trace) a texture that is not at the host: what became of it
	std::map<uint32_t, ComputeLimits> m_computeLimits; // a compute pipeline at the host: what it can do
	struct Upload { uint32_t resource; uint64_t width, height, depth, bytes, stride; };
	std::map<uint32_t, Upload> m_hostUploads;
	std::map<uint32_t, uint32_t> m_hostPlanar; // a texture of a two-plane surface: the surface
	int m_hostExtended = -1; // whether the host has Apple's extended-range formats: not asked yet, no, yes (hostFormat)
	std::map<uint32_t, bool> m_hostDrawn; // a texture with uploads that the host has since drawn or copied into
	struct BufferTexture { uint32_t resource; uint64_t offset, length; };
	std::map<uint32_t, BufferTexture> m_bufferTextures; // (for the trace: where a texture over a buffer has its bytes)
	std::map<uint32_t, bool> m_hostSamplers;
	uint64_t m_lastBuffer[2][32] = {}; // (the buffer last bound to each vertex and fragment slot, as the host's)
	uint32_t m_commandQueues = 0, m_notificationQueues = 0, m_resources = 0, m_sharedMemories = 0;
	uint64_t m_resourceCursor = 0x114000;
};

const uint8_t ParavirtGPUClient::kHostCapabilities[292] = {
	0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00,
	0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0xff, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
	0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x07, 0x00, 0x02, 0x00,
	0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
	0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x1f, 0x00, 0x00, 0x00,
	0x00, 0x00, 0x01, 0x00, 0x10, 0x00, 0x00, 0x00, 0xff, 0x0f, 0x00, 0x00, 0x28, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff,
	0xf1, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
	0x03, 0x00, 0x00, 0x00, 0x7f, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
	0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
	0x01, 0x00, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x01,
	0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x40, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
	0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
	0x01, 0x01, 0x01, 0x00,
};

// IOConnectSetNotificationPort (Darling's iokitd has only a stub of it; install.sh renames that one)
extern "C" kern_return_t is_io_connect_set_notification_port_64(mach_port_t connection, uint32_t type, mach_port_t port,
	io_user_reference_t reference)
{
	IOObject* object = IOObject::lookup(connection);
	bool display = object && strcmp(object->className(), "AppleParavirtDisplayUserClient") == 0;
	bool gpu = object && strcmp(object->className(), "AppleParavirtGPUUserClient") == 0;
	if (getenv("IOKITD_TRACE"))
		fprintf(stderr, "iokitd: %s notification port 0x%x for type %u, reference 0x%llx%s\n", object ? object->className() : "?",
			port, type, (unsigned long long) reference, display || gpu ? "" : ": not supported");
	if (display)
		static_cast<ParavirtDisplayClient*>(object)->setNotificationPort(type, port, reference);
	else if (gpu)
		static_cast<ParavirtGPUClient*>(object)->setNotificationPort(type, port, reference);
	else
		return KERN_NOT_SUPPORTED;
	return KERN_SUCCESS;
}

// IOConnectGetService: the service a connection was opened on. Without it IOHIDCopyCFTypeParameter asks the HID event
// system instead, which WindowServer does of itself before it has opened its own, and waits for ever.
extern "C" kern_return_t is_io_connect_get_service(mach_port_t connection, mach_port_t* service)
{
	IOObject* object = IOObject::lookup(connection);
	auto found = object ? gClientServices.find(object) : gClientServices.end();
	if (getenv("IOKITD_TRACE"))
		fprintf(stderr, "iokitd: the service of %s: %s\n", object ? object->className() : "?",
			found != gClientServices.end() ? found->second->className() : "not known");
	if (found == gClientServices.end())
		return KERN_NOT_SUPPORTED;
	*service = found->second->port();
	return KERN_SUCCESS;
}

// IOServiceWaitQuiet: nothing here is still matching
extern "C" kern_return_t is_io_service_wait_quiet(mach_port_t service, mach_timespec_t wait_time)
{
	return KERN_SUCCESS;
}

// IOHIDSystem's shared memory, as IOHIDSystem::initShmem leaves it: the offsets, then the globals with an empty
// event queue (each element of the queue names the next)
static void initEventGlobals(void* memory, size_t size)
{
	EvOffsets* offsets = (EvOffsets*) memory;
	offsets->evGlobalsOffset = sizeof(EvOffsets);
	offsets->evShmemOffset = offsets->evGlobalsOffset + sizeof(EvGlobals);
	EvGlobals* globals = (EvGlobals*) ((char*) memory + offsets->evGlobalsOffset);
	globals->version = kIOHIDCurrentShmemVersion;
	globals->structSize = sizeof(EvGlobals);
	globals->eNum = 13; // INITEVENTNUM
	for (int i = 0; i < LLEQSIZE; i++)
		globals->lleq[i].next = (i + 1) % LLEQSIZE;
}

void registerAppleServices(ServiceRegistry* registry)
{
	static AppleService* hidSystem = new AppleService("IOHIDSystem", @{
		// (as a virtual Mac's registry has them; a parameter that is missing here is asked of the HID event system
		// instead, which WindowServer does of itself before its own is open, and waits for ever)
		@"HIDParameters": @{
			@"HIDClickTime": @500000000ll, @"HIDClickSpace": @[ @0, @0 ], @"HIDInitialKeyRepeat": @500000000ll,
			@"HIDKeyRepeat": @83333333ll, @"HIDPointerAcceleration": @45056, @"HIDScrollAcceleration": @20480,
			@"HIDPointerButtonMode": @2, @"HIDF12EjectDelay": @250, @"HIDSlowKeysDelay": @0, @"HIDStickyKeysOn": @0,
			@"HIDStickyKeysDisabled": @0, @"HIDStickyKeysShiftToggles": @0, @"HIDMouseKeysOptionToggles": @0,
			@"HIDFKeyMode": @0, @"HIDScrollZoomModifierMask": @0, @"HIDUseLinearScalingMouseAcceleration": @0,
			@"HIDKeyboardModifierMappingPairs": @[], @"HIDDefaultParameters": @YES, @"UserPreferences": @YES,
			@"EjectDelay": @0, @"Clicking": @0, @"Dragging": @0, @"DragLock": @0, @"version": @1,
		},
		@"HIDIdleTime": @9507369333ll,
		@"HIDPowerOnDelayNS": @500000000ll,
		@"HIDServiceSupport": @YES,
		@"HIDServiceGlobalModifiersUsage": @1,
		@"CursorState": @{},
		@"VendorID": @1452, @"PrimaryUsage": @23, @"PrimaryUsagePage": @65280,
		@"IOProviderClass": @"IOResources", @"IOResourceMatch": @"IOBSD", @"IOMatchCategory": @"IOHID",
		@"IOClass": @"IOHIDSystem",
	});
	hidSystem->memorySize = (sizeof(EvOffsets) + sizeof(EvGlobals) + 0x3fff) & ~(size_t) 0x3fff;
	hidSystem->initMemory = initEventGlobals;
	// (under IOResources, where a Mac has it: WindowServer names it by that path)
	static AppleService* resources = new AppleService("IOResources", @{ @"IOClass": @"IOResources", @"IOKit": @"IOService", @"IOBSD": @"IOService" });
	registry->registerService(resources);
	resources->registerInPlane(kIOServicePlane, "IOResources", IORegistryEntry::root());
	registry->registerService(hidSystem);
	hidSystem->registerInPlane(kIOServicePlane, "IOHIDSystem", resources);

	// The device tree of a virtual Mac, as far as WindowServer reads it when it starts (IODeviceTree:/product,
	// /arm-io and its children): the values a VirtualMac2,1 has. Device-tree values are bytes; a string carries
	// its NUL, a number is four bytes, little-endian.
	auto text = [](const char* value) { return [NSData dataWithBytes: value length: strlen(value) + 1]; };
	auto number = [](uint32_t value) { return [NSData dataWithBytes: &value length: 4]; };
	static AppleService* product = new AppleService("IOPlatformDevice", @{
		@"name": text("product"),
		@"product-name": text("Apple Virtual Machine 1"),
		@"product-description": text("virtual machine for ARM-v8.4 with Apple Silicon extensions"),
		@"product-soc-name": text("Apple M5 Max (Virtual)"),
		@"fdr-product-type": text("VirtualMac2,1"),
		@"sub-product-type": text("VirtualMac2,1"),
		@"unique-model": text("VMA2MACOSAP"),
		@"compatible-app-variant": text("MacFamily20,1"),
		@"compatible-device-fallback": text("iPad8,6"),
		@"app-macho-architecture": text("arm64"),
		@"partition-style": text("macOS"),
		@"graphics-featureset-class": text("APPLE7"),
		@"graphics-featureset-fallbacks": text("APPLE6:APPLE5:APPLE4:APPLE3:APPLE3v1:APPLE2:APPLE1:GLES2,0"),
		@"artwork-device-idiom": text("mac"),
		@"artwork-display-gamut": text("P3"),
		@"artwork-dynamic-displaymode": text("0"),
		@"artwork-scale-factor": number(2),
		@"artwork-device-subtype": number(0),
		@"framebuffer-identifier": text("0"),
		@"chrome-identifier": text("0"),
		@"has-virtualization": number(1),
		@"has-exclaves": number(0),
		@"exclaves-enabled": number(0),
		@"allow-32bit-apps": number(1),
		@"allow-hactivation": number(1),
		@"device-perf-memory-class": number(16),
		@"single-stage-boot": number(1),
		@"ui-weather-quality": number(100),
	});
	product->registerInPlane(kIODeviceTreePlane, "product", IORegistryEntry::root());
	static AppleService* armIO = new AppleService("IOPlatformDevice", @{
		@"name": text("arm-io"),
		@"compatible": text("arm-io,vmapple1"),
		@"device_type": text("vmapple2-io"),
		@"soc-generation": text("VMApple2"),
		@"chip-revision": number(0),
		@"fuse-revision": number(0),
		@"tunable-revision": number(0),
	});
	armIO->registerInPlane(kIODeviceTreePlane, "arm-io", IORegistryEntry::root());
	static AppleService* gfx = new AppleService("AppleARMIODevice", @{
		@"name": text("gfx"),
		@"compatible": text("paravirtualizedgraphics,gpu"),
		@"role": text("APV_GFX"),
	});
	gfx->registerInPlane(kIODeviceTreePlane, "gfx", armIO);

	// The disk the root is on, as a Mac has it: an APFS container (disk3) with the system volume (disk3s1), the
	// sealed snapshot of it that is mounted as / (disk3s1s1) and the data volume (disk3s5). applehost names
	// /dev/disk3s1s1 as what the root is mounted from; diskarbitrationd describes disks from these, and
	// runningboardd (which launchd restarts the system for) stops when its volume has no description.
	// As on a Mac: the physical disk (disk0) with its partition map, the APFS partition (disk0s2), the container
	// that APFS synthesizes from it (disk3) and its volumes. Each level hangs off the one before, with the scheme
	// objects between that a Mac has; Time Machine's look at a volume walks this chain up to the physical disk.
	struct { const char* name; const char* cls; bool whole; const char* content; const char* role; const char* uuid; const char* scheme; int up; } media[] = {
		{ "disk0", "IOMedia", true, "GUID_partition_scheme", nullptr, "0A7F9E2C-2E0B-4D52-9E0F-6B9C3B1D0000", "IOGUIDPartitionScheme", 0 },
		{ "disk0s2", "IOMedia", false, "7C3457EF-0000-11AA-AA11-00306543ECAC", nullptr, "0A7F9E2C-2E0B-4D52-9E0F-6B9C3B1D0002", "AppleAPFSContainerScheme", 0 },
		{ "disk3", "AppleAPFSMedia", true, "EF57347C-0000-11AA-AA11-00306543ECAC", nullptr, "0A7F9E2C-2E0B-4D52-9E0F-6B9C3B1D0003", "AppleAPFSContainer", 0 },
		{ "disk3s1", "AppleAPFSVolume", false, "41504653-0000-11AA-AA11-00306543ECAC", "System", "0A7F9E2C-2E0B-4D52-9E0F-6B9C3B1D0031", nullptr, 0 },
		{ "disk3s1s1", "AppleAPFSSnapshot", false, "41504653-0000-11AA-AA11-00306543ECAC", "System", "0A7F9E2C-2E0B-4D52-9E0F-6B9C3B1D0311", nullptr, 1 },
		{ "disk3s2", "AppleAPFSVolume", false, "41504653-0000-11AA-AA11-00306543ECAC", "Preboot", "0A7F9E2C-2E0B-4D52-9E0F-6B9C3B1D0032", nullptr, 0 },
		{ "disk3s5", "AppleAPFSVolume", false, "41504653-0000-11AA-AA11-00306543ECAC", "Data", "0A7F9E2C-2E0B-4D52-9E0F-6B9C3B1D0035", nullptr, 0 },
	};
	// (above the media, what diskarbitrationd walks up to: the storage device, with what it is and how it is attached,
	// and its driver)
	static AppleService* storageDevice = new AppleService("IONVMeBlockStorageDevice", @{
		@"IOClass": @"IONVMeBlockStorageDevice",
		@"Protocol Characteristics": @{ @"Physical Interconnect": @"Apple Fabric", @"Physical Interconnect Location": @"Internal" },
		@"Device Characteristics": @{ @"Product Name": @"APPLE SSD AP0512Z", @"Vendor Name": @"Apple", @"Product Revision Level": @"1", @"Medium Type": @"Solid State" },
		@"IOUnit": @0,
	});
	storageDevice->superclass = "IOBlockStorageDevice";
	registry->registerService(storageDevice);
	storageDevice->registerInPlane(kIOServicePlane, "IONVMeBlockStorageDevice", IORegistryEntry::root());
	static AppleService* storageDriver = new AppleService("IOBlockStorageDriver", @{ @"IOClass": @"IOBlockStorageDriver" });
	registry->registerService(storageDriver);
	storageDriver->registerInPlane(kIOServicePlane, "IOBlockStorageDriver", storageDevice);
	IORegistryEntry* parent = storageDriver; // where the next level's medium hangs
	IORegistryEntry* level = storageDriver;  // where the next medium hangs
	int minor = 0;
	for (auto& m : media)
	{
		NSString* content = [NSString stringWithUTF8String: m.content];
		NSMutableDictionary* properties = [NSMutableDictionary dictionaryWithDictionary: @{
			@"BSD Name": [NSString stringWithUTF8String: m.name],
			@"BSD Unit": m.name[4] == '0' ? @0 : @3,
			@"BSD Major": @1,
			@"BSD Minor": @(minor++),
			@"Whole": m.whole ? @YES : @NO,
			@"Leaf": m.scheme ? @NO : @YES,
			@"Content": content,
			@"Content Hint": m.whole ? @"" : content,
			@"UUID": [NSString stringWithUTF8String: m.uuid],
			@"Size": @(494384795648ll),
			@"Preferred Block Size": @4096,
			@"Physical Block Size": @4096,
			@"Removable": @NO,
			@"Ejectable": @NO,
			@"Writable": @YES,
			@"Open": @YES,
			@"IOClass": [NSString stringWithUTF8String: m.cls],
			// (a disk's icon, which its storage driver names on a Mac: diskarbitrationd makes no disk without one)
			@"IOMediaIcon": @{
				@"CFBundleIdentifier": @"com.apple.iokit.IOStorageFamily",
				@"IOBundleResourceFile": @"Internal.icns",
			},
		}];
		if (m.role)
			properties[@"Role"] = @[ [NSString stringWithUTF8String: m.role] ];
		AppleService* service = new AppleService(m.cls, properties);
		if (strcmp(m.cls, "IOMedia") != 0)
			service->superclass = "IOMedia";
		registry->registerService(service);
		service->registerInPlane(kIOServicePlane, m.name, level);
		if (m.scheme)
		{
			// what the medium holds (a partition map, a container): the next level hangs off it
			AppleService* scheme = new AppleService(m.scheme, @{ @"IOClass": [NSString stringWithUTF8String: m.scheme] });
			registry->registerService(scheme);
			scheme->registerInPlane(kIOServicePlane, m.scheme, service);
			parent = level = scheme;
		}
		else if (strcmp(m.name, "disk3s1") == 0)
			level = service; // its snapshot is below it
		else if (m.up)
			level = parent;  // back beside the volume
	}

	// The display of a virtual Mac, as its IORegistry has it (VirtualMac2,1: what hw.model and hw.target say this
	// machine is): AppleParavirtGPU, the accelerator, and below it AppleParavirtDisplay, which WindowServer drives
	// through IOMobileFramebuffer connections. For now both are only there, with the properties a real one shows and
	// connections that take any call: what WindowServer asks of them is in iokitd's trace.
	// (IOKITD_NO_ACCELERATOR: the display without an accelerator above it. Metal's plugin for the real one speaks the
	// host's paravirtual protocol, which nothing here answers: its device stops the program that makes it.)
	bool accelerator = !getenv("IOKITD_NO_ACCELERATOR");
	static AppleService* gpu = new AppleService("AppleParavirtGPU", accelerator ? @{
		@"IOClass": @"AppleParavirtGPU",
		@"IOMatchCategory": @"IOAccelerator",
		@"IONameMatch": @"paravirtualizedgraphics,gpu",
		@"IONameMatched": @"paravirtualizedgraphics,gpu",
		@"MetalPluginName": @"AppleParavirtGPUMetalIOGPUFamily",
		@"MetalPluginClassName": @"AppleParavirtDevice",
		@"DisplayPortCount": @1,
		@"SurfaceList": @[],
	} : @{
		@"IOClass": @"AppleParavirtGPU",
		@"IONameMatch": @"paravirtualizedgraphics,gpu",
		@"IONameMatched": @"paravirtualizedgraphics,gpu",
		@"DisplayPortCount": @1,
	});
	if (accelerator)
		gpu->superclass = "IOAccelerator";
	gpu->makeClient = [](uint32_t type) -> IOUserClient* { return new ParavirtGPUClient(type); };
	registry->registerService(gpu);
	gpu->registerInPlane(kIOServicePlane, "AppleParavirtGPU", IORegistryEntry::root());
	// (the display's modes, as a virtual Mac's display publishes them: one timing, 1920 by 1200 at 60 Hz, in three
	// color modes. CoreAnimation's display takes its mode from these; without them its mode is 0 by 0 and
	// WindowServer composes nothing. An element's data is the same facts packed, as the driver has them.)
	NSData* (^bytes)(const char*) = ^NSData*(const char* hex) {
		NSMutableData* data = [NSMutableData data];
		for (size_t i = 0; hex[i] && hex[i + 1]; i += 2)
		{
			char pair[3] = { hex[i], hex[i + 1], 0 };
			uint8_t byte = (uint8_t) strtoul(pair, nullptr, 16);
			[data appendBytes:&byte length:1];
		}
		return data;
	};
	NSDictionary* (^color)(int, int, int, const char*) = ^NSDictionary*(int identifier, int depth, int eotf, const char* data) {
		return @{ @"Colorimetry": @16, @"Depth": @(depth), @"DynamicRange": @0, @"EOTF": @(eotf), @"ElementData": bytes(data),
			@"ElementType": @1, @"ID": @(identifier), @"IsVirtual": @NO, @"PixelEncoding": @0, @"Score": @(identifier),
			@"StandardType": @2, @"SupportsDSC": @NO };
	};
	NSDictionary* (^axis)(int, int) = ^NSDictionary*(int active, int rate) {
		return @{ @"Active": @(active), @"BackPorch": @0, @"FrontPorch": @0, @"PixelRepetition": @0, @"PreciseSyncRate": @(rate),
			@"SyncPolarity": @0, @"SyncRate": @(rate), @"SyncWidth": @0, @"Total": @0 };
	};
	NSDictionary* (^point)(int, int) = ^NSDictionary*(int x, int y) { return @{ @"Gamma": @65536, @"X": @(x), @"Y": @(y) }; };
	NSDictionary* eightBits = color(100, 8, 0, "0800000000000000000000001000000000000000000000000000000000000000");
	static AppleService* display = new AppleService("AppleParavirtDisplay", @{
		@"ColorElements": @[
			eightBits,
			color(102, 10, 0, "0a00000000000000000000001000000000000000000000000000000000000000"),
			color(103, 10, 2, "0a00000000000000000000001000000002000000000000000000000000000000"),
		],
		@"TimingElements": @[ @{
			@"AspectRatio": @13, @"ColorModes": @[ eightBits ], @"DSCRequiredColorElementIDs": @[],
			@"ElementData": bytes("00000000000000008007000000000000000000000000000000004019000000000000000000000000"
				"b004000000000000000000000000000000003c000000000000000000000000000d00000000000000"),
			@"ElementType": @0, @"HorizontalAttributes": axis(1920, 423624704), @"ID": @1000, @"IsInterlaced": @NO,
			@"IsOverscanned": @NO, @"IsPreferred": @NO, @"IsPromoted": @NO, @"IsSplit": @NO, @"IsVirtual": @NO,
			@"PreciseAspectRatio": @104857, @"ScanInformation": @0, @"Score": @1000, @"StandardType": @2, @"TimingStandard": @4,
			@"TimingType": @3, @"UnsafeColorElementIDs": @[], @"ValidPixelEncodings": @8189,
			@"VerticalAttributes": axis(1200, 3932160),
		} ],
		@"DisplayAttributes": @{
			@"Chromaticity": @{ @"Blue": point(9830, 3932), @"Green": point(19661, 39322), @"Red": point(41943, 21627) },
			@"ContinuousFrequencySupport": @3, @"DefaultColorSpaceIsSRGB": @NO, @"DefaultWhitePoint": point(20495, 21563),
			@"MaxHorizontalImageSize": @62, @"MaxVerticalImageSize": @39, @"NativeFormatHorizontalPixels": @1920,
			@"NativeFormatVerticalPixels": @1200, @"PreciseAspectRatio": @104857,
			@"ProductAttributes": @{ @"ManufacturerID": @"APP", @"ProductID": @0, @"ProductName": @"Apple Virtual",
				@"SerialNumber": @305419896, @"WeekOfManufacture": @24, @"YearOfManufacture": @2021 },
			@"SupportsPQEOTF": @NO, @"SupportsStandby": @YES,
		},
		@"IOClass": @"AppleParavirtDisplay",
		@"IOMFBUUID": @"2A4B2516-7950-4A60-8EA3-FEC89F478A9C",
		@"DisplayWidth": @1920,
		@"DisplayHeight": @1200,
		@"external": @YES,
		@"CursorPlane": @1,
		@"DPTimingModeId": @1000,
		@"Transport": @{ @"Upstream": @"Other", @"Downstream": @"Other" },
		@"ParavirtDisplayPrefs": @{ @"scaleFactor": @1, @"configEpoch": @0 },
		@"IOMFBScalingLimits": @{ @"RGBLayer_MaxScale": @4, @"RGBLayer_MinScaleFraction": @4 },
		@"IOMFBMaxSrcPixels": @{ @"MaxSrcBufferWidth": @16384, @"MaxSrcRectWidth": @16384, @"MaxSrcRectTotal": @0,
			@"IOMFBMaxCompressedSizeInBytes": @0, @"MaxSrcBufferHeight": @16384 },
		@"IOMFB Debug Info": @{},
	});
	display->superclass = "IOMobileFramebuffer";
	display->makeClient = [](uint32_t type) -> IOUserClient* { return new ParavirtDisplayClient(type); };
	registry->registerService(display);
	display->registerInPlane(kIOServicePlane, "AppleParavirtDisplay", gpu);

	// IOSurfaceRoot for Apple's IOSurface framework (iokitd's own is left out of the registry: install.sh)
	static AppleService* surfaces = new AppleService("IOSurfaceRoot", @{ @"IOClass": @"IOSurfaceRoot", @"IOMatchCategory": @"IOSurfaceRoot" });
	surfaces->makeClient = [](uint32_t type) -> IOUserClient* { return new AppleSurfaceClient(type); };
	registry->registerService(surfaces);
	surfaces->registerInPlane(kIOServicePlane, "IOSurfaceRoot", resources);

	// Stand-ins by name (IOKITD_STAND_INS, separated by commas): services that only have to be there, each with a
	// connection that takes every call. The list is the LaunchDaemon's (macos/make-root.sh), with the reason for each.
	const char* names = getenv("IOKITD_STAND_INS");
	NSArray* list = names ? [[NSString stringWithUTF8String: names] componentsSeparatedByString: @","] : @[];
	for (NSString* name in list)
	{
		if ([name length] == 0)
			continue;
		AppleService* service = new AppleService([name UTF8String], @{ @"IOClass": name });
		registry->registerService(service);
		service->registerInPlane(kIOServicePlane, [name UTF8String], IORegistryEntry::root());
	}
}
