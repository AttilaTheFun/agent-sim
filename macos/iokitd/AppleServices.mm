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
			fprintf(stderr, "iokitd: %s (type %u) method %u: %u scalars in (%s), %u bytes in; %u scalars out, %u bytes out\n",
				m_name.c_str(), m_type, selector, arguments->scalarInputCount, scalars.c_str(),
				arguments->structureInputSize, arguments->scalarOutputCount, arguments->structureOutputSize);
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
	surface->fd[1] = appleSurfaceFile(0x4000, nullptr);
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
}

static AppleSurface* gDisplaySurface;

static AppleSurface* displaySurface(void)
{
	if (!gDisplaySurface)
		gDisplaySurface = appleSurfaceCreate(1920, 1200, 4, 'BGRA', 0, 0);
	return gDisplaySurface;
}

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
		if (selector == 44)
			return kIOReturnNotFound;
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
		else if (selector == 1 || selector == 14 || selector == 15)
			return kIOReturnSuccess; // release, the use count up and down: nothing is freed yet
		if (!surface)
			return kIOReturnUnsupported;
		if (!arguments->structureOutput || arguments->structureOutputSize < 128)
			return kIOReturnBadArgument;
		appleSurfaceRecord(surface, arguments->structureOutput, arguments->structureOutputSize);
		return kIOReturnSuccess;
	}

	IOReturn clientMemory(uint32_t type, int* fd, uint64_t* size) override
	{
		auto found = gAppleSurfaces.find(type / 4);
		if (found == gAppleSurfaces.end() || type % 4 > 2 || found->second->fd[type % 4] < 0)
			return kIOReturnNotFound;
		*fd = found->second->fd[type % 4];
		*size = found->second->fdSize[type % 4];
		return kIOReturnSuccess;
	}
};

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

	IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments* arguments) override
	{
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
		else if (selector == 5 && arguments->structureInput && arguments->structureInputSize && swaps <= 16)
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

// IOConnectSetNotificationPort (Darling's iokitd has only a stub of it; install.sh renames that one)
extern "C" kern_return_t is_io_connect_set_notification_port_64(mach_port_t connection, uint32_t type, mach_port_t port,
	io_user_reference_t reference)
{
	IOObject* object = IOObject::lookup(connection);
	bool display = object && strcmp(object->className(), "AppleParavirtDisplayUserClient") == 0;
	if (getenv("IOKITD_TRACE"))
		fprintf(stderr, "iokitd: %s notification port 0x%x for type %u, reference 0x%llx%s\n", object ? object->className() : "?",
			port, type, (unsigned long long) reference, display ? "" : ": not supported");
	if (!display)
		return KERN_NOT_SUPPORTED;
	static_cast<ParavirtDisplayClient*>(object)->setNotificationPort(type, port, reference);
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
	registry->registerService(gpu);
	gpu->registerInPlane(kIOServicePlane, "AppleParavirtGPU", IORegistryEntry::root());
	static AppleService* display = new AppleService("AppleParavirtDisplay", @{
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
