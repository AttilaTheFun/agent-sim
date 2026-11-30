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
#import <Foundation/Foundation.h>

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
			fprintf(stderr, "iokitd: %s (type %u) method %u: %u scalars in (0x%llx 0x%llx), %u bytes in; %u scalars out, %u bytes out\n",
				m_name.c_str(), m_type, selector, arguments->scalarInputCount,
				arguments->scalarInputCount > 0 ? (unsigned long long) arguments->scalarInput[0] : 0,
				arguments->scalarInputCount > 1 ? (unsigned long long) arguments->scalarInput[1] : 0,
				arguments->structureInputSize, arguments->scalarOutputCount, arguments->structureOutputSize);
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
		return @{ @"IOProviderClass": name, @"IOClass": name };
	}

	NSDictionary* getProperties() override { return m_properties; }

	// what a connection of each type lends as memory (none unless set)
	size_t memorySize = 0;
	void (*initMemory)(void*, size_t) = nullptr;

	IOReturn newUserClient(uint32_t type, IOUserClient** client) override
	{
		*client = new AppleUserClient(m_name.c_str(), type, memorySize, initMemory);
		return kIOReturnSuccess;
	}

private:
	std::string m_name;
	NSDictionary* m_properties;
};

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
		@"HIDParameters": @{},
		@"IOClass": @"IOHIDSystem",
	});
	hidSystem->memorySize = (sizeof(EvOffsets) + sizeof(EvGlobals) + 0x3fff) & ~(size_t) 0x3fff;
	hidSystem->initMemory = initEventGlobals;
	registry->registerService(hidSystem);
	hidSystem->registerInPlane(kIOServicePlane, "IOHIDSystem", IORegistryEntry::root());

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
