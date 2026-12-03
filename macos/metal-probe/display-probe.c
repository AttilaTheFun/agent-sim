// What a virtual Mac's display answers: the calls WindowServer makes on its IOMobileFramebuffer connection that
// only read (their selectors by name are in macos/iokitd/AppleServices.mm), made here on a real one and printed, so
// that iokitd's display can answer the same.
//   clang display-probe.c -framework IOKit -framework CoreFoundation -o display-probe && sudo ./display-probe
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <stdio.h>
#include <string.h>

static void call(io_connect_t connection, const char* name, uint32_t selector, const uint64_t* in, uint32_t inCount, uint32_t outScalars, size_t outBytes)
{
	uint64_t scalars[16] = { 0 };
	static uint8_t bytes[8192];
	uint32_t scalarCount = outScalars;
	size_t byteCount = outBytes;
	memset(bytes, 0, sizeof(bytes));
	kern_return_t r = IOConnectCallMethod(connection, selector, in, inCount, NULL, 0, scalars, &scalarCount, outBytes ? bytes : NULL, outBytes ? &byteCount : NULL);
	printf("%u %s = 0x%x;", selector, name, r);
	for (uint32_t i = 0; i < scalarCount && r == 0; i++)
		printf(" 0x%llx", scalars[i]);
	if (r == 0 && outBytes)
	{
		printf("; %zu bytes:", byteCount);
		// (runs of the same 4 bytes are counted, not repeated)
		for (size_t at = 0; at + 4 <= byteCount; )
		{
			size_t run = 1;
			while (at + 4 * (run + 1) <= byteCount && memcmp(bytes + at, bytes + at + 4 * run, 4) == 0)
				run++;
			uint32_t word;
			memcpy(&word, bytes + at, 4);
			if (run > 2)
				printf(" %x*%zu", word, run);
			else
				for (size_t k = 0; k < run; k++)
					printf(" %x", word);
			at += 4 * run;
		}
	}
	printf("\n");
}

int main(void)
{
	io_iterator_t found = 0;
	IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebuffer"), &found);
	for (io_service_t service; (service = IOIteratorNext(found)); )
	{
		io_name_t name = "";
		IORegistryEntryGetName(service, name);
		io_connect_t connection = 0;
		kern_return_t opened = IOServiceOpen(service, mach_task_self(), 0, &connection);
		printf("== %s: open = 0x%x\n", name, opened);
		if (opened != 0)
			continue;
		uint64_t zero = 0;
		call(connection, "GetID", 7, NULL, 0, 1, 0);
		call(connection, "GetDisplaySize", 8, NULL, 0, 2, 0);
		call(connection, "GetDigitalOutState", 25, NULL, 0, 1, 0);
		call(connection, "GetColorRemapMode", 57, NULL, 0, 1, 0);
		call(connection, "SupportedFrameInfo", 74, &zero, 1, 2, 64);
		uint64_t mode[2] = { 0, 0x10 };
		call(connection, "15 (0, 0x10), which WindowServer asks at start", 15, mode, 2, 1, 0);
		call(connection, "GetGammaTable", 27, NULL, 0, 0, 3084);
		call(connection, "GetDotPitch", 28, NULL, 0, 1, 0);
		call(connection, "GetLayerDefaultSurface", 3, &zero, 1, 1, 0);
		call(connection, "CopyLayerDisplayedSurface", 83, &zero, 1, 1, 0);
		call(connection, "SwapGetCurrent", 91, NULL, 0, 1, 0);
		IOServiceClose(connection);
	}
	return 0;
}
