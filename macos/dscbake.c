// dscbake: makes a macOS dyld shared cache mappable by a Linux process as it is.
//
//   dscbake <dir of dyld_shared_cache_arm64e and its subcaches> <output dir>
//
// On a Mac the kernel maps the cache and fixes its pages up as they are paged in: every pointer in its data is stored
// as a link of a chain (the cache's slide info), to be replaced by the address it names plus the cache's slide, signed
// where arm64e wants it signed. Here that is done once, ahead of time, for a cache that is never slid and whose
// pointers are never signed (the processes run with pointer authentication's keys off, so signing and
// authenticating leave a pointer as it is). The result is plain files: every process maps them at the cache's own
// address, shared and from the page cache.
//
// Code in the cache reads the thread's TSD base from TPIDRRO_EL0, which only a kernel can set and Linux leaves zero.
// Each such read becomes a read of TPIDR_EL0, which the loader points at the Darwin thread's TSD while Apple's code
// runs. Apple's own reads of TPIDR_EL0 (the CPU number, in its low bits) become "CPU 0".
//
// Written beside the files: map.txt, a line per mapping (file, file offset, address, size, initial and maximum
// protection, flags), and the cache's header facts the loader needs.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// dyld's cache format (dyld_cache_format.h), the fields used here
struct cache_header
{
	char magic[16];
	uint32_t mappingOffset, mappingCount;
	uint32_t imagesOffsetOld, imagesCountOld;
	uint64_t dyldBaseAddress;
	uint64_t codeSignatureOffset, codeSignatureSize;
	uint64_t slideInfoOffsetUnused, slideInfoSizeUnused;
	uint64_t localSymbolsOffset, localSymbolsSize;
	uint8_t uuid[16];
	uint64_t cacheType;
	uint32_t branchPoolsOffset, branchPoolsCount;
	uint64_t dyldInCacheMH, dyldInCacheEntry;
	uint64_t imagesTextOffset, imagesTextCount;
	uint64_t patchInfoAddr, patchInfoSize;
	uint64_t otherImageGroupAddrUnused, otherImageGroupSizeUnused;
	uint64_t progClosuresAddr, progClosuresSize;
	uint64_t progClosuresTrieAddr, progClosuresTrieSize;
	uint32_t platform, flags;
	uint64_t sharedRegionStart, sharedRegionSize, maxSlide;
	uint64_t dylibsImageArrayAddr, dylibsImageArraySize;
	uint64_t dylibsTrieAddr, dylibsTrieSize;
	uint64_t otherImageArrayAddr, otherImageArraySize;
	uint64_t otherTrieAddr, otherTrieSize;
	uint32_t mappingWithSlideOffset, mappingWithSlideCount;
	uint64_t dylibsPBLStateArrayAddrUnused, dylibsPBLSetAddr;
	uint64_t programsPBLSetPoolAddr, programsPBLSetPoolSize;
	uint64_t programTrieAddr;
	uint32_t programTrieSize, osVersion;
	uint32_t altPlatform, altOsVersion;
	uint64_t swiftOptsOffset, swiftOptsSize;
	uint32_t subCacheArrayOffset, subCacheArrayCount;
	uint8_t symbolFileUUID[16];
	uint64_t rosettaReadOnlyAddr, rosettaReadOnlySize, rosettaReadWriteAddr, rosettaReadWriteSize;
	uint32_t imagesOffset, imagesCount;
	uint32_t cacheSubType;
	uint64_t objcOptsOffset, objcOptsSize;
	uint64_t cacheAtlasOffset, cacheAtlasSize;
	uint64_t dynamicDataOffset, dynamicDataMaxSize;
};

struct mapping_and_slide
{
	uint64_t address, size, fileOffset, slideInfoFileOffset, slideInfoFileSize, flags;
	uint32_t maxProt, initProt;
};

struct subcache_entry
{
	uint8_t uuid[16];
	uint64_t cacheVMOffset;
	char fileSuffix[32];
};

struct slide_info3
{
	uint32_t version, page_size, page_starts_count;
	uint64_t auth_value_add;
	uint16_t page_starts[];
};

struct slide_info5
{
	uint32_t version, page_size, page_starts_count;
	uint64_t value_add;
	uint16_t page_starts[];
};

#define NO_REBASE 0xFFFF

static uint64_t n_pointers, n_auth, n_tsd, n_cpu, n_svc, n_sections;
static FILE* map_out;

static void die(const char* what, const char* arg)
{
	fprintf(stderr, "dscbake: %s %s: %s\n", what, arg, strerror(errno));
	exit(1);
}

// the pointers of one mapping, by its slide info: each page's chain, every link replaced by its target
static void fix_pointers(uint8_t* file, const struct mapping_and_slide* m, const char* name)
{
	uint32_t version = *(uint32_t*) (file + m->slideInfoFileOffset);
	uint8_t* data = file + m->fileOffset;
	if (version == 5)
	{
		const struct slide_info5* s = (const struct slide_info5*) (file + m->slideInfoFileOffset);
		for (uint32_t i = 0; i < s->page_starts_count; i++)
		{
			uint16_t start = s->page_starts[i];
			if (start == NO_REBASE)
				continue;
			uint8_t* loc = data + (uint64_t) i * s->page_size;
			uint64_t delta = start;
			do
			{
				loc += delta;
				uint64_t raw;
				memcpy(&raw, loc, 8);
				delta = ((raw >> 52) & 0x7ff) * 8;
				uint64_t value = s->value_add + (raw & 0x3ffffffffULL);
				if (raw >> 63)
					n_auth++; // signed on a Mac; with the keys off, the address alone
				else
					value |= ((raw >> 34) & 0xff) << 56;
				memcpy(loc, &value, 8);
				n_pointers++;
			} while (delta != 0);
		}
	}
	else if (version == 3)
	{
		const struct slide_info3* s = (const struct slide_info3*) (file + m->slideInfoFileOffset);
		for (uint32_t i = 0; i < s->page_starts_count; i++)
		{
			uint16_t start = s->page_starts[i];
			if (start == NO_REBASE)
				continue;
			uint8_t* loc = data + (uint64_t) i * s->page_size;
			uint64_t delta = start;
			do
			{
				loc += delta;
				uint64_t raw;
				memcpy(&raw, loc, 8);
				delta = ((raw >> 51) & 0x7ff) * 8;
				uint64_t value;
				if (raw >> 63)
				{
					value = s->auth_value_add + (raw & 0xffffffffULL);
					n_auth++;
				}
				else
				{
					uint64_t v51 = raw & 0x7ffffffffffffULL;
					value = ((v51 << 13) & 0xff00000000000000ULL) | (v51 & 0x7ffffffffffULL);
				}
				memcpy(loc, &value, 8);
				n_pointers++;
			} while (delta != 0);
		}
	}
	else
	{
		fprintf(stderr, "dscbake: %s: slide info version %u is not handled\n", name, version);
		exit(1);
	}
}

// Every mapping of every file, to find an address's bytes
struct mapped
{
	uint64_t address, size;
	uint8_t* bytes;
};
static struct mapped mapped[1024];
static int n_mapped;

static uint8_t* at(uint64_t address, uint64_t size)
{
	for (int i = 0; i < n_mapped; i++)
		if (address >= mapped[i].address && address + size <= mapped[i].address + mapped[i].size)
			return mapped[i].bytes + (address - mapped[i].address);
	return NULL;
}

// the system registers code reads, in one section of instructions
static void fix_code(uint32_t* words, uint64_t count)
{
	for (uint64_t i = 0; i < count; i++)
	{
		uint32_t w = words[i];
		if ((w & ~0x1fu) == 0xd53bd060) // mrs xN, tpidrro_el0 -> mrs xN, tpidr_el0
		{
			words[i] = 0xd53bd040 | (w & 0x1f);
			n_tsd++;
		}
		else if ((w & ~0x1fu) == 0xd53bd040) // mrs xN, tpidr_el0 -> mov xN, #0
		{
			words[i] = 0xd2800000 | (w & 0x1f);
			n_cpu++;
		}
		else if (w == 0xd4001001) // svc #0x80
			n_svc++;
	}
}

// an image's sections of instructions (only those: the same bits in a constant are not an instruction)
static void fix_image(uint64_t address)
{
	const uint32_t* mh = (const uint32_t*) at(address, 32);
	if (!mh || mh[0] != 0xfeedfacf)
	{
		fprintf(stderr, "dscbake: no image at 0x%llx\n", (unsigned long long) address);
		exit(1);
	}
	uint32_t ncmds = mh[4], sizeofcmds = mh[5];
	const uint8_t* cmd = at(address + 32, sizeofcmds);
	for (uint32_t i = 0; cmd && i < ncmds; i++)
	{
		uint32_t type, size;
		memcpy(&type, cmd, 4);
		memcpy(&size, cmd + 4, 4);
		if (type == 0x19) // LC_SEGMENT_64
		{
			uint32_t nsects;
			memcpy(&nsects, cmd + 64, 4);
			for (uint32_t j = 0; j < nsects; j++)
			{
				const uint8_t* sect = cmd + 72 + j * 80;
				uint64_t addr, sz;
				uint32_t flags;
				memcpy(&addr, sect + 32, 8);
				memcpy(&sz, sect + 40, 8);
				memcpy(&flags, sect + 64, 4);
				if (!(flags & 0x80000400)) // S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS
					continue;
				uint8_t* bytes = at(addr, sz);
				if (!bytes)
				{
					fprintf(stderr, "dscbake: image 0x%llx: section %.16s is not mapped\n", (unsigned long long) address, (const char*) sect);
					exit(1);
				}
				fix_code((uint32_t*) bytes, sz / 4);
				n_sections++;
			}
		}
		cmd += size;
	}
}

static uint8_t* bake_file(const char* in_dir, const char* out_dir, const char* name, size_t* size_out)
{
	char in[4096], out[4096];
	snprintf(in, sizeof(in), "%s/%s", in_dir, name);
	snprintf(out, sizeof(out), "%s/%s", out_dir, name);
	int ifd = open(in, O_RDONLY);
	if (ifd < 0)
		die("cannot open", in);
	struct stat st;
	fstat(ifd, &st);
	int ofd = open(out, O_RDWR | O_CREAT | O_TRUNC, 0644);
	if (ofd < 0)
		die("cannot create", out);
	off_t off = 0;
	while (off < st.st_size)
	{
		ssize_t n = copy_file_range(ifd, &off, ofd, NULL, st.st_size - off, 0);
		if (n <= 0)
			die("cannot copy", in);
	}
	close(ifd);
	uint8_t* file = mmap(NULL, st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, ofd, 0);
	if (file == MAP_FAILED)
		die("cannot map", out);
	close(ofd);
	const struct cache_header* h = (const struct cache_header*) file;
	if (memcmp(h->magic, "dyld_v1 ", 8) != 0)
	{
		fprintf(stderr, "dscbake: %s is not a dyld cache\n", in);
		exit(1);
	}
	const struct mapping_and_slide* maps = (const struct mapping_and_slide*) (file + h->mappingWithSlideOffset);
	for (uint32_t i = 0; i < h->mappingWithSlideCount; i++)
	{
		const struct mapping_and_slide* m = &maps[i];
		if (m->slideInfoFileSize != 0)
			fix_pointers(file, m, name);
		mapped[n_mapped++] = (struct mapped) { m->address, m->size, file + m->fileOffset };
		fprintf(map_out, "map %s 0x%llx 0x%llx 0x%llx %u %u 0x%llx\n", name, (unsigned long long) m->fileOffset,
				(unsigned long long) m->address, (unsigned long long) m->size, m->initProt, m->maxProt,
				(unsigned long long) m->flags);
	}
	*size_out = st.st_size;
	return file;
}

int main(int argc, char** argv)
{
	if (argc != 3)
	{
		fprintf(stderr, "usage: dscbake <cache dir> <output dir>\n");
		return 2;
	}
	const char* main_name = "dyld_shared_cache_arm64e";
	char path[4096];
	mkdir(argv[2], 0755);
	snprintf(path, sizeof(path), "%s/map.txt", argv[2]);
	map_out = fopen(path, "w");
	if (!map_out)
		die("cannot create", path);
	size_t size;
	uint8_t* file = bake_file(argv[1], argv[2], main_name, &size);
	const struct cache_header* h = (const struct cache_header*) file;
	fprintf(map_out, "base 0x%llx\nsize 0x%llx\ndyld_mh 0x%llx\ndyld_entry 0x%llx\ndynamic 0x%llx 0x%llx\n",
			(unsigned long long) h->sharedRegionStart, (unsigned long long) h->sharedRegionSize,
			(unsigned long long) h->dyldInCacheMH, (unsigned long long) h->dyldInCacheEntry,
			(unsigned long long) (h->sharedRegionStart + h->dynamicDataOffset), (unsigned long long) h->dynamicDataMaxSize);
	static uint8_t* subs_bytes[512];
	static size_t subs_size[512];
	const struct subcache_entry* subs = (const struct subcache_entry*) (file + h->subCacheArrayOffset);
	for (uint32_t i = 0; i < h->subCacheArrayCount; i++)
	{
		char name[128];
		snprintf(name, sizeof(name), "%s%.32s", main_name, subs[i].fileSuffix);
		subs_bytes[i] = bake_file(argv[1], argv[2], name, &subs_size[i]);
	}
	const uint64_t* images = (const uint64_t*) (file + h->imagesOffset); // dyld_cache_image_info: 32 bytes, the address first
	int dyld_listed = 0;
	for (uint32_t i = 0; i < h->imagesCount; i++)
	{
		fix_image(images[i * 4]);
		dyld_listed |= images[i * 4] == h->dyldInCacheMH;
	}
	if (h->dyldInCacheMH && !dyld_listed)
		fix_image(h->dyldInCacheMH);
	for (uint32_t i = 0; i < h->subCacheArrayCount; i++)
		if (msync(subs_bytes[i], subs_size[i], MS_SYNC) != 0)
			die("cannot write", "a subcache");
	if (msync(file, size, MS_SYNC) != 0)
		die("cannot write", main_name);
	fclose(map_out);
	printf("%u files, %u images (%llu sections of code): %llu pointers (%llu of them signed on a Mac), %llu TSD reads, %llu CPU number reads, %llu svc\n",
			h->subCacheArrayCount + 1, h->imagesCount, (unsigned long long) n_sections, (unsigned long long) n_pointers, (unsigned long long) n_auth,
			(unsigned long long) n_tsd, (unsigned long long) n_cpu, (unsigned long long) n_svc);
	return 0;
}
