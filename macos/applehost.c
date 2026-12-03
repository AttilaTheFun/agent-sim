// applehost: Apple's own macOS userland on Darling's kernel emulation.
//
// A program of Apple's macOS itself (arm64e, from a restore image) needs Apple's dyld and Apple's dyld shared cache,
// which hold Apple's libSystem and call the kernel themselves (`svc #0x80`). mldr starts this program in its place
// (in a root with a baked cache, dscbake): an ordinary Darling program, with Darling's dyld, libSystem and the whole
// of Darling's XNU emulation, which never runs the Apple program's code as its own but serves it as its kernel. It
//
//   - maps the Apple program, Apple's dyld (/usr/lib/dyld's arm64e slice) and the baked cache where a Mac's kernel
//     has them;
//   - has Linux deliver every system call made from outside the kernel side's own code (a seccomp filter on the
//     caller's address) as a SIGSYS, whose handler runs the call in Darling's emulation and answers as XNU does;
//   - jumps to Apple's dyld with the stack XNU leaves a new process.
//
// Two sides in one process. The kernel side is this program, Darling's libraries (which dyld places above 2^46 for
// a program loaded there, as this one is), Darling's dyld (at 64 GB) and Linux's own libraries. The Apple side is
// everything else, below 2^46. Each thread has two identities: Apple's libpthread's (its TSD base, which Apple's
// code reads from the thread register) and the kernel side's (Linux's thread pointer, which glibc and Darling's
// libraries need, and a TSD of its own for Darling's libSystem). The thread register is switched at every crossing:
// the SIGSYS handler, Darling's signal handlers, and the entry of a new thread.
//
// The thread register: Apple's code reads its thread's TSD base from TPIDRRO_EL0, which Linux leaves zero. dscbake
// (and patch_code here, for images outside the cache) turned those reads into reads of TPIDR_EL0.
#include <dirent.h>
#include <fcntl.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

extern void _simple_dprintf(int fd, const char* format, ...);
extern void _thread_set_tsd_base(void* base);
extern uint64_t mach_absolute_time(void);
extern uint64_t mach_continuous_time(void);

// What Darling's libsystem_kernel gives applehost (patch-kernel.py): its emulation of XNU's system calls and Mach
// traps by number, the thread entry points registered with it, and the hooks of its signal handlers
struct darling_applehost_interface
{
	void** bsd_table;
	unsigned long bsd_count;
	void** mach_table;
	unsigned long mach_count;
	void** thread_entry;
	void** wqthread_entry;
	void* (**signal_enter)(int, void*, void*);
	void (**signal_exit)(void*);
	void* (**app_handler_enter)(void);
	void (**app_handler_exit)(void*);
	bool* apple_userland;
	void (**thread_adopt)(void*, int);
};
extern const struct darling_applehost_interface* __darling_applehost_interface(void);
static const struct darling_applehost_interface* kernel;

// a Linux system call, made here (the emulation's own entry is private to it)
static long linux_syscall(long a1, long a2, long a3, long a4, long a5, long a6, int nr)
{
	register long x0 __asm__("x0") = a1;
	register long x1 __asm__("x1") = a2;
	register long x2 __asm__("x2") = a3;
	register long x3 __asm__("x3") = a4;
	register long x4 __asm__("x4") = a5;
	register long x5 __asm__("x5") = a6;
	register long x8 __asm__("x8") = nr;
	__asm__ volatile("svc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5), "r"(x8) : "memory");
	return x0;
}

#define BAKED "/System/Library/dyld/baked"
#define APPLE_DYLD_BASE 0x17e000000ULL
// The kernel side's code: from 2^46 up (this program, Darling's libraries, Linux's), and Darling's dyld at 64 GB
#define KERNEL_SIDE 0x400000000000ull
#define DARLING_DYLD_GB4 0x10

// Linux, arm64
#define LINUX_NR_rt_sigaction 134
#define LINUX_NR_prctl 167
#define LINUX_NR_gettid 178
#define LINUX_NR_fcntl 25
#define LOG_FD 200
#define LINUX_NR_dup3 24
#define LINUX_NR_close 57
#define LINUX_SIGSYS 31
#define LINUX_SA_SIGINFO 4
#define LINUX_SA_NODEFER 0x40000000
#define LINUX_NR_rt_sigprocmask 135
#define UC_SIGMASK 40
#define LINUX_PR_SET_NO_NEW_PRIVS 38
#define LINUX_PR_SET_SECCOMP 22
#define LINUX_SECCOMP_MODE_FILTER 2
#define SECCOMP_RET_TRAP 0x00030000u
#define SECCOMP_RET_ALLOW 0x7fff0000u

struct linux_sigaction
{
	void* handler;
	unsigned long flags;
	void* restorer;
	unsigned long mask;
};

struct sock_filter
{
	uint16_t code;
	uint8_t jt, jf;
	uint32_t k;
};

struct sock_fprog
{
	uint16_t len;
	struct sock_filter* filter;
};

// the signal frame's registers (Linux arm64: ucontext's uc_mcontext is at 176)
struct linux_mcontext
{
	uint64_t fault_address;
	uint64_t x[31];
	uint64_t sp, pc, pstate;
};
#define MCONTEXT(uc) ((struct linux_mcontext*) ((char*) (uc) + 176))
#define PSTATE_C (1ull << 29)

// Each thread's two thread pointers
struct thread_entry
{
	long tid; // 0: free
	uint64_t native_tp;
	uint64_t apple_tsd;
	uint64_t* kernel_tsd; // the kernel side's TSD of the thread (Darling's libraries')
	uint32_t port;        // its Mach port's name
	uint64_t wq_self, wq_stack; // a workqueue thread: its pthread_t and stack, as it was first started with
	const void* in_call; // the call it is in (its saved registers), for the dump of waiting threads
};

static void patch_image_text(const struct mach_header_64* mh, uint64_t slide);
static bool program_of(int pid, char* path, size_t room);
static uint8_t audit_mine[48];
static void audit_resolve(void);
static void audit_store(bool session_too);
static void audit_tell(void);
static uint32_t audit_port(int32_t session);
static int32_t audit_session_of(uint32_t port);
static void audit_enter(int32_t session);
static long audit_spawn(long nr, long* args);
static bool surface_open(uint32_t surface, int change);
static uint32_t surface_connection;

// The root's mount flags as XNU gives them (f_flags of statfs): MNT_ROOTFS and MNT_LOCAL. The emulation's are Linux's
// translated, with neither; fseventsd takes the volume with MNT_ROOTFS for the one its event log is on and, finding
// none, never finishes starting ("No global disk logger state?!"): every FSEvents stream then waits and fails.
#define ROOT_MOUNT_FLAGS (0x4000u /* MNT_ROOTFS */ | 0x1000u /* MNT_LOCAL */)
static bool audit_read(const char* name, uint8_t* info);
static long signature_blob(const char* path, uint32_t magic, uint8_t* out, size_t room);
static uint32_t big32(const uint8_t* p);
static void program_uuid(int pid, uint8_t* uuid);
static uint64_t program_offset(int pid);
extern unsigned char* CC_SHA1(const void* data, uint32_t length, unsigned char* digest);
extern unsigned char* CC_SHA256(const void* data, uint32_t length, unsigned char* digest);

// The emulation reads the calling thread's QoS from "its TSD" (when a workqueue thread parks), which is Apple's
// libpthread's to keep, in Apple's TSD: copied into the kernel side's at every crossing. (Not pthread_self: Darling's
// own libpthread, which the emulation locks its mutexes with, reads its thread structure through that slot. What the
// emulation's workqueue code hands back to start_wqthread from it is put right in the thread's entry.)
// Apple silicon's clock. mach_absolute_time on every Apple-silicon Mac counts a 24 MHz timer: a tick is 125/3 ns,
// which mach_timebase_info says, and which a good deal of Apple's code does not ask but knows (Swift's concurrency
// runtime turns a sleep's nanoseconds into ticks by multiplying with 3/125; so do others). The emulation's mach
// time is in nanoseconds, with a timebase of 1/1. Apple's programs are given the Mac's: where a mach time crosses
// to them it is turned into ticks, and where one comes from them, into nanoseconds (the two clock traps,
// mach_timebase_info, gettimeofday's mach time, mach_wait_until, the mk_timer calls, kevent's timers in mach
// time). tools/clocks.js, timers.js, dtime.js and dafter.js check the lot from inside. Before, every Swift
// Task.sleep ended at once: its deadline, 42 times too small, was long past (WallpaperAgent's watchdogs "timed
// out" in the millisecond they started, and it never got a wallpaper from its extensions).
static inline uint64_t apple_ticks(uint64_t nanoseconds)
{
	return (uint64_t) ((unsigned __int128) nanoseconds * 3 / 125);
}

static inline uint64_t apple_nanoseconds(uint64_t ticks)
{
	unsigned __int128 ns = (unsigned __int128) ticks * 125 / 3;
	return ns > UINT64_MAX ? UINT64_MAX : (uint64_t) ns; // ("never" stays never)
}

// (a list of kevents as a program hands it in: timers whose time is in mach time, NOTE_MACHTIME, with their leeway)
static void timers_to_nanoseconds(void* list, long count)
{
	uint64_t* event = (uint64_t*) list;
	for (long i = 0; event && i < count && i < 4096; i++, event += 9)
	{
		if ((int16_t) event[1] != -7 /* EVFILT_TIMER */ || !((uint32_t) event[3] & 0x100 /* NOTE_MACHTIME */))
			continue;
		event[4] = apple_nanoseconds(event[4]); // (data: the time, or the interval)
		event[6] = apple_nanoseconds(event[6]); // (ext[1]: the leeway)
	}
}

// What ends a process from here, or ends process 1, said where it outlives the container's boot: the lease's own
// /tmp/applehost-last-words.log (a boot that dies in its first seconds otherwise leaves nothing: launchd's standard
// error goes nowhere).
static void last_words(const char* format, ...)
{
	char line[512];
	va_list list;
	va_start(list, format);
	int n = vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	if (n <= 0)
		return;
	if (n > (int) sizeof(line) - 1)
		n = sizeof(line) - 1;
	long fd = linux_syscall(-100, (long) "/tmp/applehost-last-words.log", 02101 /* write, create, append */, 0644, 0, 0, 56 /* openat */);
	if (fd < 0)
		return;
	linux_syscall(fd, (long) line, n, 0, 0, 0, 64 /* write */);
	linux_syscall(fd, 0, 0, 0, 0, 0, 57 /* close */);
}

static inline void mirror_tsd(const struct thread_entry* t)
{
	const uint64_t* apple = (const uint64_t*) t->apple_tsd;
	if (t->kernel_tsd && apple[0])
		t->kernel_tsd[4] = apple[4];
}
#define THREADS 4096
static struct thread_entry threads[THREADS];
static uint64_t zero_tsd[512]; // a thread's TSD before its libpthread sets one: reads answer zero

static bool verbose;
static int log_fd = 2; // the process's stderr as it was at exec: Apple's code may point 2 elsewhere (dyld does, for process 1)
// a whole line in one write: threads' lines stay apart
static void log_line(const char* format, ...) __attribute__((format(printf, 1, 2)));
#define LOG(...) log_line(__VA_ARGS__)
static int trace_pid;
static bool trace_terse; // a trace asked for by the root: without the system calls, which are too many to read across processes
static uint64_t cache_base, cache_size;
static uint64_t cache_inode; // the baked cache's main file, as the cache's dynamic data names it
static char os_build[32]; // the root's ProductBuildVersion
static bool keep_stderr;
static bool log_shared;

static inline uint64_t get_tp(void)
{
	uint64_t tp;
	__asm__ volatile("mrs %0, tpidr_el0" : "=r"(tp));
	return tp;
}

static inline void set_tp(uint64_t tp)
{
	__asm__ volatile("msr tpidr_el0, %0" : : "r"(tp));
}

static void log_line(const char* format, ...)
{
	char line[1200];
	va_list list;
	va_start(list, format);
	int n = vsnprintf(line, sizeof(line), format, list);
	va_end(list);
	if (n > (int) sizeof(line) - 1)
		n = sizeof(line) - 1;
	if (log_shared && n > 11 && n < (int) sizeof(line) - 16 && memcmp(line, "applehost: ", 11) == 0)
	{
		// in the file that every process of the root writes: whose line it is
		char named[1200];
		int m = snprintf(named, sizeof(named), "applehost[%d]: ", trace_pid);
		memcpy(named + m, line + 11, n - 11);
		linux_syscall(log_fd, (long) named, m + n - 11, 0, 0, 0, 64 /* write */);
		return;
	}
	if (n > 0)
		linux_syscall(log_fd, (long) line, n, 0, 0, 0, 64 /* write */);
}

static struct thread_entry* thread_entry(long tid, bool make)
{
	unsigned i = (unsigned) (((unsigned long) tid * 0x9E3779B97F4A7C15ul) >> 52);
	for (unsigned n = 0; n < THREADS; n++, i = (i + 1) % THREADS)
	{
		if (threads[i].tid == tid)
			return &threads[i];
		if (threads[i].tid == 0)
		{
			if (!make)
				return NULL;
			long expected = 0;
			if (__atomic_compare_exchange_n(&threads[i].tid, &expected, tid, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST))
				return &threads[i];
		}
	}
	return NULL;
}

// ---------------------------------------------------------------------------------------------------------------------
// System calls from Apple's code

// XNU's numbers
#define HOST_PAGE 0x1000ull
#define SYS_fork 2
#define SYS_pipe 42
#define SYS_msync 65
#define SYS_vfork 66
#define SYS_getpid 20
#define SYS_munmap 73
#define SYS_setsid 147
#define SYS___sysctl 202
#define SYS_audit_session_self 428
#define SYS_coalition 458
#define SYS_coalition_info 459
#define SYS_coalition_ledger 532
#define SYS_dup2 90
#define SYS_mprotect 74
#define SYS_madvise 75
#define SYS_crossarch_trap 38
#define SYS_shared_region_check_np 294
#define SYS_proc_info 336
#define SYS___mac_syscall 381
#define SYS_ulock_wait 515
#define SYS_ulock_wake 516
#define SYS_objc_bp_assist_cfg_np 535
#define SYS_ulock_wait2 544
#define ULF_NO_ERRNO 0x01000000
#define SYS_map_with_linking_np 550
#define PROC_INFO_CALL_SET_DYLD_IMAGES 15
#define AMFI_CHECK_DYLD_POLICY_SELF 0x5a
#define PLATFORM_SYSCALL 0x80000000u
#define MACH_ARM_TRAP_ABSTIME (-3)
#define MACH_ARM_TRAP_CONTTIME (-4)

typedef long (*call9)(long, long, long, long, long, long, long, long, long);

static long bsd(long nr, long* a)
{
	if (nr <= 0 || nr >= (long) kernel->bsd_count || !kernel->bsd_table[nr])
	{
		LOG("applehost: BSD system call %ld is not emulated\n", nr);
		return -78; // ENOSYS
	}
	return ((call9) kernel->bsd_table[nr])(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8]);
}

static long mach(long nr, long* a)
{
	if (nr <= 0 || nr >= (long) kernel->mach_count || !kernel->mach_table[nr])
	{
		LOG("applehost: Mach trap %ld is not emulated\n", nr);
		return 0x10000003; // MACH_SEND_INVALID_DEST, what an unknown trap answers
	}
	return ((call9) kernel->mach_table[nr])(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8]);
}

// Where XNU puts a process's memory: low, from the bottom of its address space up. Apple's malloc (xzone) counts on
// it: its table of segments covers the first few hundred GB only. Linux places a mapping without an address near
// 2^46 (bottom-up layout) or 2^48, so the allocations malloc makes (the vm_allocate and vm_map traps, and
// mach_vm_map's MIG routine for anonymous memory) are placed here instead: next fit, from 128 GB to 448 GB.
#define LINUX_NR_mmap 222
#define LINUX_MAP_PRIVATE_ANON_NOREPLACE (0x02 | 0x20 | 0x100000)
#define LOW_START 0x2000000000ull
#define LOW_END 0x7000000000ull
#define VM_FLAGS_ANYWHERE 1
#define KERN_SUCCESS 0
#define KERN_NO_SPACE 3
#define MACH_TRAP_vm_allocate 10
#define MACH_TRAP_vm_map 15
#define MACH_TRAP_task_self 28
static uint64_t low_cursor = LOW_START;
// A probe (diagnostic): <root>/private/var/db/applehost-probe names an address of the program (hex) whose instruction, a
// register move, is replaced by a system call instruction; the trap handler says what the registers point to there,
// does the move, and goes on.
static uint64_t probe_addresses[4];
static uint32_t probe_instructions[4];
static struct { int reg; long off1, off2; } probe_fields[8]; // lines "reg off [off]": the string at *(x[reg] + off) (or *(*(x[reg] + off) + off))
static int probe_field_count;
static char watch_pattern[128];
static uint64_t watch_at[16]; // where the watched string was last found
static int watch_found;
static bool watch_direct;     // the addresses are a probe's: read directly
static long watch_last[4];   // the call before: its number and first arguments
static long watch_every = 50, watch_closely_from;
static struct low_range
{
	uint64_t address, size;
} low_ranges[1024]; // (for find_in_heap)
static unsigned low_count;

static uint64_t hex(const char** p);

// A diagnostic: where a string is in the program's memory (the memory low_map gave it), with what surrounds it. Read
// through /proc/self/mem, which answers an error for memory that is gone.
static int find_in_heap(const char* pattern, bool quiet)
{
	long fd = linux_syscall(-100, (long) "/proc/self/mem", 0, 0, 0, 0, 56 /* openat */);
	if (fd < 0)
		return -1;
	static char chunk[0x10000 + 64];
	size_t length = strlen(pattern);
	bool at_end = length > 1 && pattern[length - 1] == '$'; // "...$": only where the string ends there
	if (at_end)
		length--;
	// every mapping of the Apple side that is not the dyld cache, from /proc/self/maps
	static char maps[512 * 1024];
	long mfd = linux_syscall(-100, (long) "/proc/self/maps", 0, 0, 0, 0, 56 /* openat */);
	long total = 0, got;
	while (mfd >= 0 && total < (long) sizeof(maps) - 1 && (got = linux_syscall(mfd, (long) maps + total, sizeof(maps) - 1 - total, 0, 0, 0, 63 /* read */)) > 0)
		total += got;
	if (mfd >= 0)
		linux_syscall(mfd, 0, 0, 0, 0, 0, 57);
	maps[total > 0 ? total : 0] = 0;
	int found = 0;
	for (const char* line = maps; *line && found < 40;)
	{
		const char* p = line;
		uint64_t start = hex(&p);
		p++;
		uint64_t end = hex(&p);
		const char* next = strchr(line, '\n');
		line = next ? next + 1 : line + strlen(line);
		if (start >= KERNEL_SIDE || end - start > (1ull << 30) || (start >= cache_base && start < cache_base + cache_size) || p[1] != 'r')
			continue;
		for (uint64_t at = start; at < end && found < 40; at += 0x10000)
		{
			long n = linux_syscall(fd, (long) chunk, sizeof(chunk), (long) at, 0, 0, 67 /* pread64 */);
			for (long j = 0; j + (long) length + 24 <= n && j < 0x10000; j++)
				if (chunk[j] == pattern[0] && memcmp(chunk + j, pattern, length) == 0 && (!at_end || chunk[j + length] == 0))
				{
					char text[49];
					for (int k = 0; k < 48; k++)
					{
						char c = chunk[j + k];
						text[k] = c >= 32 && c < 127 ? c : c == 0 ? '.' : '?';
					}
					text[48] = 0;
					if (!quiet)
						LOG("applehost:   memory 0x%llx: %s\n", at + j, text);
					if (found < 16)
						watch_at[found] = at + j;
					found++;
				}
		}
	}
	linux_syscall(fd, 0, 0, 0, 0, 0, 57 /* close */);
	return found;
}

static long low_map(uint64_t* address, uint64_t size, uint64_t mask, int prot)
{
	size = (size + HOST_PAGE - 1) & ~(HOST_PAGE - 1);
	mask |= HOST_PAGE - 1;
	if (size == 0 || size > LOW_END - LOW_START)
		return KERN_NO_SPACE;
	for (int tries = 0; tries < 100000; tries++)
	{
		uint64_t cursor = __atomic_load_n(&low_cursor, __ATOMIC_RELAXED);
		uint64_t candidate = (cursor + mask) & ~mask;
		if (candidate + size > LOW_END)
			candidate = (LOW_START + mask) & ~mask;
		if (!__atomic_compare_exchange_n(&low_cursor, &cursor, candidate + size, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED))
			continue;
		long r = linux_syscall((long) candidate, (long) size, prot & 7, LINUX_MAP_PRIVATE_ANON_NOREPLACE, -1, 0, LINUX_NR_mmap);
		if (r == (long) candidate)
		{
			*address = candidate;
			unsigned n = __atomic_fetch_add(&low_count, 1, __ATOMIC_RELAXED);
			if (n < sizeof(low_ranges) / sizeof(low_ranges[0]))
				low_ranges[n] = (struct low_range) { candidate, size };
			return KERN_SUCCESS;
		}
		if (r > 0 || r < -4095)
			linux_syscall(r, (long) size, 0, 0, 0, 0, 215); // munmap: a kernel that took the address as a hint
		// taken: on from there
	}
	return KERN_NO_SPACE;
}

// mach_vm_map's MIG routine (4811) for anonymous memory in this task, answered here; false: not that, send it on
static uint32_t task_self_name;

static bool mach_vm_map_request(uint32_t* message, uint32_t id, uint32_t remote, uint32_t local, uint32_t send_size)
{
	if (id != 4811 || send_size != 100 || !task_self_name || remote != task_self_name || message[7] != 0)
		return false;
	uint64_t size, mask;
	memcpy(&size, &message[14], 8);
	memcpy(&mask, &message[16], 8);
	uint32_t flags = message[18], cur_protection = message[22];
	if (!(flags & VM_FLAGS_ANYWHERE))
		return false;
	uint64_t address = 0;
	long kr = low_map(&address, size, mask, (int) cur_protection);
	// the reply, as it would arrive: on the reply port, NDR record, return code, address
	message[0] = 0x1200; // local port: a send-once right
	message[1] = 44;
	message[2] = 0;
	message[3] = local;
	message[4] = 0;
	message[5] = 4911;
	message[6] = 0;
	message[7] = 1;
	message[8] = (uint32_t) kr;
	memcpy(&message[9], &address, 8);
	return true;
}

// mach_msg2_trap (macOS 13's mach_msg): the message's header travels in registers and the options are 64 bits wide.
// Darling's emulation has the trap it replaced, mach_msg_overwrite_trap, which reads the header from the message.
#define MACH_TRAP_vm_deallocate 12
#define MACH_TRAP_vm_protect 14
#define MACH_TRAP_mach_msg_overwrite 32
#define MACH_TRAP_mach_msg2 47
#define MACH64_SEND_MSG 1ull
#define MACH64_MSG_VECTOR 0x0000000100000000ull

struct mach_msg_vector
{
	uint64_t data, rcv_addr;
	uint32_t send_size, rcv_size;
};

// A piece of a connection's memory, from iokitd, mapped here: iokitd lends it as a file (io_connect_client_memory,
// Darling's own routine 3100, answers a fileport and the size). The IOKit result; the address and size on success.
static long client_memory(uint32_t connection, uint32_t reply_port, uint32_t memory_type, uint64_t* address, uint64_t* size)
{
	uint32_t ask[20] = { 0x1513, 36, connection, reply_port, 0, 3100, 0, 1, memory_type };
	long ask_args[9] = { (long) ask, 3, 36, sizeof(ask), reply_port, 0, 0, 0, 0 };
	long r = mach(MACH_TRAP_mach_msg_overwrite, ask_args);
	long result = 0xe00002c7; // kIOReturnUnsupported
	if (r != 0)
		return 0xe00002bc; // kIOReturnError
	if ((ask[0] & 0x80000000u) && ask[6] == 1)
	{
		// the memory, as a fileport, and its size
		uint32_t port = ask[7];
		memcpy(size, &ask[12], 8);
		long fd_args[9] = { port };
		long fd = bsd(431 /* fileport_makefd */, fd_args);
		if (fd >= 0)
		{
			long map_args[9] = { 0, (long) *size, 3, 1 /* MAP_SHARED */, fd, 0 };
			long mapped = bsd(197 /* mmap */, map_args);
			long close_args[9] = { fd };
			bsd(6 /* close */, close_args);
			if (mapped > 0 || mapped < -4095)
			{
				*address = (uint64_t) mapped;
				result = 0;
			}
			else
				result = 0xe00002bd; // kIOReturnNoMemory
		}
		long release[9] = { task_self_name, port };
		mach(18 /* mach_port_deallocate */, release);
	}
	else if (ask[1] >= 36)
		result = (int) ask[8];
	return result;
}

// A surface's Mach port (IOSurfaceCreateMachPort; macos/iokitd/AppleServices.mm, selector 35): iokitd answers a
// word that names the surface ('APOR', the ID below), and the port is made here: a fileport of the small file of
// iokitd's that names the surface, which goes to another program in a message as any port does.
static uint32_t surface_port(uint32_t connection, uint32_t reply_port, uint32_t surface)
{
	uint32_t ask[20] = { 0x1513, 36, connection, reply_port, 0, 3100, 0, 1, surface * 4 + 3 };
	long ask_args[9] = { (long) ask, 3, 36, sizeof(ask), reply_port, 0, 0, 0, 0 };
	if (mach(MACH_TRAP_mach_msg_overwrite, ask_args) != 0 || !(ask[0] & 0x80000000u) || ask[6] != 1)
		return 0;
	return ask[7];
}

// ... and the surface such a port stands for, where a program looks one up (selector 34): the file's second word,
// as the number iokitd takes for a surface's port (0x53000000 | ID). 0: not such a port.
static uint32_t surface_of_port(uint32_t port)
{
	long fd_args[9] = { port };
	long fd = bsd(431 /* fileport_makefd */, fd_args);
	if (fd < 0)
		return 0;
	uint64_t words[2] = { 0, 0 };
	long read_args[9] = { fd, (long) words, sizeof(words), 0 };
	long got = bsd(153 /* pread */, read_args);
	long close_args[9] = { fd };
	bsd(6 /* close */, close_args);
	if (got != sizeof(words) || words[0] != 0x41535246504f5254ull)
		return 0;
	return 0x53000000u | (uint32_t) words[1];
}

// A word of an answer from iokitd that names memory of the connection where a kernel's answer has an address (the
// GPU's shared regions and queues; macos/iokitd/AppleServices.mm, clientMemoryWord): 0x415056 in its top 24 bits,
// then 16 bits of which memory and 24 of an offset into it. The memory is mapped here once for a connection and the
// word becomes the address.
static struct { uint32_t connection, type; uint64_t address; } client_maps[512];

static uint64_t client_memory_address(uint32_t connection, uint32_t reply_port, uint32_t type)
{
	for (unsigned i = 0; i < sizeof(client_maps) / sizeof(client_maps[0]); i++)
		if (client_maps[i].address && client_maps[i].connection == connection && client_maps[i].type == type)
			return client_maps[i].address;
	uint64_t address = 0, size = 0;
	long result = client_memory(connection, reply_port, type, &address, &size);
	if (verbose)
		LOG("applehost[%d]: connection 0x%x, memory %u = 0x%lx: 0x%llx + 0x%llx\n", trace_pid, connection, type, result, address, size);
	if (result != 0)
		return 0;
	for (unsigned i = 0; i < sizeof(client_maps) / sizeof(client_maps[0]); i++)
		if (!client_maps[i].address)
		{
			client_maps[i].connection = connection;
			client_maps[i].type = type;
			client_maps[i].address = address;
			break;
		}
	return address;
}

static void client_memory_words(uint32_t connection, uint32_t reply_port, char* bytes, uint32_t length)
{
	for (uint32_t at = 0; at + 8 <= length; at += 8)
	{
		uint64_t word;
		memcpy(&word, bytes + at, 8);
		if ((word >> 40) != 0x415056)
			continue;
		uint64_t address = client_memory_address(connection, reply_port, (uint32_t) (word >> 24) & 0xffff);
		word = address ? address + (word & 0xffffff) : 0;
		memcpy(bytes + at, &word, 8);
	}
}

// NECP, the kernel's side of Network.framework's paths (necp_open, necp_client_action: BSD 501 and 502). A program
// opens it, adds a client with what it wants to reach (parameters, as TLVs) and copies back how it would be reached
// (a result, as TLVs: whether a path is satisfied, over which interface). Without it nothing that Network.framework
// carries works, and that is every name lookup: mDNSResponder asks its DNS servers over it, opened it again and
// again, and getaddrinfo never answered. Here there is one answer: a path over the interface Linux's default route
// names (loopback for a loopback address), satisfied for IPv4, with no policies, agents or flows of the kernel's.
// A TLV is a byte of type and four of length, then the value.
static struct { int used; int fd; uint8_t id[16]; uint16_t length; uint8_t parameters[1024]; } necp_clients[64];
static uint32_t necp_made;

static long necp_open_here(void)
{
	// (a descriptor of its own, which a kqueue can watch and which never becomes readable: nothing here changes)
	long fd = linux_syscall(0, 02000000 /* close on exec */, 0, 0, 0, 0, 19 /* eventfd2 */);
	return fd < 0 ? -24 /* EMFILE */ : fd;
}

static int necp_interface(uint32_t* index, char name[16], uint32_t* address, uint32_t* netmask, uint32_t* broadcast, uint32_t* mtu, bool loopback)
{
	// the default route's interface, from /proc/net/route (its first line whose destination is 00000000)
	char found[16] = "lo";
	if (!loopback && !*index)
	{
		char text[2048];
		long fd = linux_syscall(-100, (long) "/proc/net/route", 0, 0, 0, 0, 56 /* openat */);
		long n = fd >= 0 ? linux_syscall(fd, (long) text, sizeof(text) - 1, 0, 0, 0, 63 /* read */) : -1;
		if (fd >= 0)
			linux_syscall(fd, 0, 0, 0, 0, 0, 57 /* close */);
		text[n > 0 ? n : 0] = 0;
		for (char* line = strchr(text, '\n'); line && line[1]; line = strchr(line + 1, '\n'))
		{
			char* tab = strchr(line + 1, '\t');
			if (tab && strncmp(tab + 1, "00000000\t", 9) == 0 && tab - (line + 1) < 16)
			{
				memcpy(found, line + 1, tab - (line + 1));
				found[tab - (line + 1)] = 0;
				break;
			}
		}
	}
	long s = linux_syscall(2 /* AF_INET */, 2 /* SOCK_DGRAM */, 0, 0, 0, 0, 198 /* socket */);
	if (s < 0)
		return -1;
	struct { char name[16]; union { struct { uint16_t family, port; uint32_t address; } in; int number; char pad[24]; }; } r;
	memset(&r, 0, sizeof(r));
	if (*index)
	{
		r.number = (int) *index;
		if (linux_syscall(s, 0x8910 /* SIOCGIFNAME */, (long) &r, 0, 0, 0, 29 /* ioctl */) < 0)
		{
			linux_syscall(s, 0, 0, 0, 0, 0, 57);
			return -1;
		}
	}
	else
		memcpy(r.name, found, 16);
	memcpy(name, r.name, 16);
	if (linux_syscall(s, 0x8933 /* SIOCGIFINDEX */, (long) &r, 0, 0, 0, 29) == 0)
		*index = (uint32_t) r.number;
	*address = linux_syscall(s, 0x8915 /* SIOCGIFADDR */, (long) &r, 0, 0, 0, 29) == 0 ? r.in.address : 0;
	*netmask = linux_syscall(s, 0x891b /* SIOCGIFNETMASK */, (long) &r, 0, 0, 0, 29) == 0 ? r.in.address : 0;
	*broadcast = linux_syscall(s, 0x8919 /* SIOCGIFBRDADDR */, (long) &r, 0, 0, 0, 29) == 0 ? r.in.address : 0;
	*mtu = linux_syscall(s, 0x8921 /* SIOCGIFMTU */, (long) &r, 0, 0, 0, 29) == 0 ? (uint32_t) r.number : 1500;
	linux_syscall(s, 0, 0, 0, 0, 0, 57 /* close */);
	return *index ? 0 : -1;
}

static size_t necp_tlv(uint8_t* to, size_t at, size_t room, uint8_t type, const void* value, uint32_t length)
{
	if (at + 5 + length > room)
		return at;
	to[at] = type;
	memcpy(to + at + 1, &length, 4);
	memcpy(to + at + 5, value, length);
	return at + 5 + length;
}

static long necp_client_action_here(int fd, uint32_t action, uint8_t* id, size_t id_length, uint8_t* buffer, size_t size)
{
	if (verbose)
		LOG("applehost[%d]: necp_client_action %u on %d (id of %zu bytes, buffer of %zu)\n", trace_pid, action, fd, id_length, size);
	int slot = -1;
	if (id && id_length == 16 && action != 1)
		for (int i = 0; i < 64; i++)
			if (necp_clients[i].used && memcmp(necp_clients[i].id, id, 16) == 0)
				slot = i;
	switch (action)
	{
	case 1: // add: the parameters in, the client's ID out
	{
		if (!id || id_length != 16 || size > sizeof(necp_clients[0].parameters))
			return -22; // EINVAL
		for (int i = 0; i < 64 && slot < 0; i++)
			if (!__sync_lock_test_and_set(&necp_clients[i].used, 1))
				slot = i;
		if (slot < 0)
			return -12; // ENOMEM
		uint32_t n = __sync_add_and_fetch(&necp_made, 1);
		memset(necp_clients[slot].id, 0, 16);
		memcpy(necp_clients[slot].id, "AGSM", 4);
		necp_clients[slot].id[6] = 0x40, necp_clients[slot].id[8] = 0x80; // (a UUID of version 4, as far as its bits say)
		uint32_t pid = (uint32_t) linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */);
		memcpy(necp_clients[slot].id + 9, &pid, 3);
		memcpy(necp_clients[slot].id + 12, &n, 4);
		necp_clients[slot].fd = fd;
		necp_clients[slot].length = (uint16_t) size;
		if (buffer && size)
			memcpy(necp_clients[slot].parameters, buffer, size);
		memcpy(id, necp_clients[slot].id, 16);
		return 0;
	}
	case 2: // remove
		if (slot < 0)
			return -2; // ENOENT
		necp_clients[slot].used = 0;
		return 0;
	case 3: // copy the parameters
		if (slot < 0)
			return -2;
		if (size < necp_clients[slot].length)
			return -22;
		memcpy(buffer, necp_clients[slot].parameters, necp_clients[slot].length);
		return necp_clients[slot].length;
	case 4: // copy the result
	{
		if (slot < 0 || !buffer)
			return -2;
		// where to: the remote address among the parameters, if there is one (type 13, a prefix's byte then a sockaddr)
		bool loopback = false, six = false;
		const uint8_t* p = necp_clients[slot].parameters;
		for (size_t at = 0; at + 5 <= necp_clients[slot].length;)
		{
			uint32_t length;
			memcpy(&length, p + at + 1, 4);
			if (at + 5 + length > necp_clients[slot].length)
				break;
			if (p[at] == 13 && length >= 1 + 8)
			{
				const uint8_t* sa = p + at + 5 + 1;
				if (sa[1] == 2 /* AF_INET */ && sa[4] == 127)
					loopback = true;
				if (sa[1] == 30 /* AF_INET6 */ && length >= 1 + 24)
				{
					static const uint8_t one[16] = { [15] = 1 };
					six = true;
					loopback = memcmp(sa + 8, one, 16) == 0;
				}
			}
			at += 5 + length;
		}
		uint32_t index = 0, address, netmask, broadcast, mtu;
		char name[16];
		bool there = necp_interface(&index, name, &address, &netmask, &broadcast, &mtu, loopback) == 0;
		bool satisfied = there && (loopback || !six); // (no IPv6 route out of a container here)
		size_t at = 0;
		at = necp_tlv(buffer, at, size, 1 /* the client's ID */, necp_clients[slot].id, 16);
		uint32_t policy = 1; // pass
		at = necp_tlv(buffer, at, size, 2 /* the policy's result */, &policy, 4);
		uint32_t flags = (satisfied ? 0x20 : 0) | 0x04 /* has IPv4 */ | (loopback ? 0x01 | 0x08 : 0);
		at = necp_tlv(buffer, at, size, 7 /* flags */, &flags, 4);
		if (satisfied)
		{
			at = necp_tlv(buffer, at, size, 5 /* the interface's index */, &index, 4);
			at = necp_tlv(buffer, at, size, 10 /* the effective MTU */, &mtu, 4);
		}
		return (long) at;
	}
	case 9: // copy an interface, by its index
	{
		uint32_t index = 0, address, netmask, broadcast, mtu;
		char name[16];
		if (!id || id_length != 4 || !buffer || size < 100)
			return -22;
		memcpy(&index, id, 4);
		if (!index || necp_interface(&index, name, &address, &netmask, &broadcast, &mtu, false) != 0)
			return -6; // ENXIO
		memset(buffer, 0, size);
		// struct necp_interface_details: the name (24 bytes), then index, generation, functional type, delegate,
		// flags and MTU, two signatures (21 bytes each), and at 92 the IPv4 netmask and broadcast address
		bool loop = strcmp(name, "lo") == 0;
		memcpy(buffer, name, 16);
		uint32_t words[6] = { index, 1, loop ? 1 /* loopback */ : 2 /* wired */, 0,
			0x0080 /* has a netmask */ | (loop ? 0 : 0x0100 | 0x0200 | 0x0400 /* broadcast, multicast, DNS */) | 0x1000 /* IPv4 routable */, mtu };
		memcpy(buffer + 24, words, sizeof(words));
		memcpy(buffer + 92, &netmask, 4);
		memcpy(buffer + 96, &broadcast, 4);
		return 0;
	}
	case 16: // copy a client's result that has changed: none has
	case 15:
		return -2; // ENOENT
	case 13: // map the sysctls the kernel shares: none
	case 10: // statistics, the route cache: taken, kept nowhere
	case 14:
		return action == 13 ? -45 /* ENOTSUP */ : 0;
	default:
		return -2;
	}
}

// Buffers of the GPU's that are the program's own memory (Metal's newBufferWithBytesNoCopy; the plugin asks for a
// resource of kind 1 with the memory's address at +0x38 and its length at +0x48). A kernel pins the pages; iokitd
// has memory of its own for every resource, which the host draws from. So what the program's pages hold is copied
// into iokitd's: when the buffer is made, and before every submission of commands on the connection (trap 0).
// WindowServer makes such buffers over the pictures and the text other programs share with it; drawn from
// iokitd's empty memory, they were nothing. (Read through the kernel: the program may have unmapped the pages.)
// Only what the program has changed since the last time is copied: iokitd's memory is also where the GPU's host
// leaves what it draws into a texture over such a buffer (SwiftUI's renderer keeps the distance field and the masks
// of an icon in one, and never writes them itself), and on a Mac those are the same pages. Copied whole before every
// submission, the program's untouched zeros went over what the GPU had drawn a command buffer earlier, and an app
// icon lost its highlights and its shadow. `seen` is what the program's pages held when last looked at.
static struct { uint32_t connection; uint64_t from, to, length, seen; } own_buffers[512];

static void own_buffers_sync(uint32_t connection, int only)
{
	enum { kPiece = 0x40000, kPage = 0x4000 };
	long mem = -1;
	uint8_t* piece = 0;
	for (int i = only >= 0 ? only : 0; i < (int) (sizeof(own_buffers) / sizeof(own_buffers[0])); i++)
	{
		if (own_buffers[i].length && own_buffers[i].connection == connection)
		{
			if (mem < 0)
				mem = linux_syscall(-100, (long) "/proc/self/mem", 0, 0, 0, 0, 56 /* openat */);
			if (!piece)
			{
				long mapped = linux_syscall(0, kPiece, 3 /* read, write */, 0x22 /* private, anonymous */, -1, 0, 222 /* mmap */);
				piece = mapped > 0 || mapped < -4095 ? (uint8_t*) mapped : 0;
			}
			if (!own_buffers[i].seen)
			{
				long mapped = linux_syscall(0, (long) own_buffers[i].length, 3, 0x22, -1, 0, 222 /* mmap */);
				own_buffers[i].seen = mapped > 0 || mapped < -4095 ? (uint64_t) mapped : 0;
			}
			uint8_t* seen = (uint8_t*) own_buffers[i].seen;
			uint8_t* to = (uint8_t*) own_buffers[i].to;
			int gone = mem < 0 || !piece || !seen;
			for (uint64_t at = 0; !gone && at < own_buffers[i].length; at += kPiece)
			{
				uint64_t n = own_buffers[i].length - at < kPiece ? own_buffers[i].length - at : kPiece;
				if (linux_syscall(mem, (long) piece, (long) n, (long) (own_buffers[i].from + at), 0, 0, 67 /* pread64 */) != (long) n)
				{
					gone = 1;
					break;
				}
				for (uint64_t page = 0; page < n; page += kPage)
				{
					uint64_t m = n - page < kPage ? n - page : kPage;
					if (memcmp(piece + page, seen + at + page, m) != 0)
					{
						memcpy(seen + at + page, piece + page, m);
						memcpy(to + at + page, piece + page, m);
					}
				}
			}
			if (gone)
			{
				// (gone: the memory, or what it was copied to)
				if (own_buffers[i].seen)
					linux_syscall((long) own_buffers[i].seen, (long) own_buffers[i].length, 0, 0, 0, 0, 215 /* munmap */);
				own_buffers[i].seen = 0;
				own_buffers[i].length = 0;
			}
		}
		if (only >= 0)
			break;
	}
	if (piece)
		linux_syscall((long) piece, kPiece, 0, 0, 0, 0, 215 /* munmap */);
	if (mem >= 0)
		linux_syscall(mem, 0, 0, 0, 0, 0, 57 /* close */);
}

static void own_buffer_made(uint32_t connection, uint64_t from, uint64_t to, uint64_t length)
{
	int slot = -1;
	for (int i = 0; i < (int) (sizeof(own_buffers) / sizeof(own_buffers[0])); i++)
	{
		// (the same pages again: the buffer that was over them is gone)
		if (own_buffers[i].length && own_buffers[i].connection == connection && own_buffers[i].from == from)
		{
			if (own_buffers[i].seen)
				linux_syscall((long) own_buffers[i].seen, (long) own_buffers[i].length, 0, 0, 0, 0, 215 /* munmap */);
			own_buffers[i].seen = 0;
			own_buffers[i].length = 0;
		}
		if (slot < 0 && !own_buffers[i].length)
			slot = i;
	}
	if (slot < 0)
		return;
	own_buffers[slot].connection = connection;
	own_buffers[slot].from = from;
	own_buffers[slot].to = to;
	own_buffers[slot].length = length;
	own_buffers[slot].seen = 0;
	own_buffers_sync(connection, slot);
	if (verbose)
		LOG("applehost[%d]: a GPU buffer over the program's memory at 0x%llx, 0x%llx bytes, is kept in step at 0x%llx\n", trace_pid,
			(unsigned long long) from, (unsigned long long) length, (unsigned long long) to);
}

// iokit_user_client_trap (IOConnectTrap0 to 6): a call into the kernel's driver with six words, some of them
// addresses the driver reads and writes. iokitd gets it as a method of the connection, 0x10000 + the trap's index,
// with the six words and this process's Linux ID (it reads what they point to itself); its answer's first scalar is
// what the trap returns, and its bytes are records of what to write where an argument points: the argument's
// index, a length, the bytes (padded to 8), client memory words in them made addresses.
#define MACH_TRAP_iokit_user_client 100
static long user_client_trap(long* a)
{
	uint32_t connection = (uint32_t) a[0], index = (uint32_t) a[1];
	if (index == 0)
		own_buffers_sync(connection, -1);
	long none[9] = { 0 };
	uint32_t reply_port = (uint32_t) mach(26 /* mach_reply_port */, none);
	uint32_t message[1200];
	memset(message, 0, 160);
	message[0] = 0x1513;
	message[2] = connection;
	message[3] = reply_port;
	message[5] = 2865; // io_connect_method
	message[7] = 1;    // (the data representation: little-endian)
	message[8] = 0x10000 + index;
	message[9] = 7;
	uint64_t scalars[7] = { (uint64_t) a[2], (uint64_t) a[3], (uint64_t) a[4], (uint64_t) a[5], (uint64_t) a[6], (uint64_t) a[7],
		(uint64_t) linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */) };
	memcpy(&message[10], scalars, sizeof(scalars));
	// (the bytes in: for trap 0 of the GPU's connection, command buffers submitted, what its third argument points
	// to, as long as the second says; none otherwise. Nothing out of line; room for 4096 bytes and 16 scalars out.)
	uint32_t bytes = index == 0 && a[4] && (uint64_t) a[3] > 0 && (uint64_t) a[3] <= 2048 ? (uint32_t) a[3] : 0;
	uint32_t padded = (bytes + 3) & ~3u;
	message[24] = bytes;
	if (bytes)
	{
		// (read through the kernel: another connection's trap 0 takes two numbers, IOSurface's a surface and a
		// category, and what the next register holds then is nothing to read from)
		long mem = linux_syscall(-100, (long) "/proc/self/mem", 0, 0, 0, 0, 56 /* openat */);
		long got = mem >= 0 ? linux_syscall(mem, (long) &message[25], bytes, (long) a[4], 0, 0, 67 /* pread64 */) : -1;
		if (mem >= 0)
			linux_syscall(mem, 0, 0, 0, 0, 0, 57 /* close */);
		if (got != (long) bytes)
		{
			bytes = padded = 0;
			message[24] = 0;
		}
	}
	uint32_t* rest = &message[25 + padded / 4];
	memset(rest, 0, 40);
	rest[4] = 4096;
	rest[5] = 16;
	message[1] = 140 + padded;
	long send[9] = { (long) message, 3, 140 + padded, sizeof(message), reply_port, 0, 0, 0, 0 };
	long r = mach(MACH_TRAP_mach_msg_overwrite, send);
	long result = 0xe00002bc; // kIOReturnError
	if (r == 0 && message[5] == 2965)
	{
		result = (int) message[8];
		if (result == 0 && message[1] >= 44)
		{
			uint32_t length = message[9];
			char* bytes = (char*) &message[10];
			const uint32_t* after = (const uint32_t*) (bytes + ((length + 3) & ~3u));
			uint64_t returned = 0;
			if (after[0] >= 1)
				memcpy(&returned, after + 1, 8);
			result = (long) returned;
			for (uint32_t at = 0; at + 8 <= length; )
			{
				uint32_t argument, size;
				memcpy(&argument, bytes + at, 4);
				memcpy(&size, bytes + at + 4, 4);
				if (argument >= 6 || at + 8 + size > length)
					break;
				client_memory_words(connection, reply_port, bytes + at + 8, size);
				if (a[2 + argument])
					memcpy((void*) a[2 + argument], bytes + at + 8, size);
				at += 8 + ((size + 7) & ~7u);
			}
		}
	}
	long drop[9] = { task_self_name, reply_port, 1 /* the receive right */, -1 };
	mach(19 /* mach_port_mod_refs */, drop);
	if (index == 4 && connection == surface_connection && a[2])
		surface_open((uint32_t) a[2], -1); // (IOSurfaceClientRelease: the client is gone)
	if (verbose)
		LOG("applehost[%d]: user client trap %u on 0x%x (%lx, %lx, %lx, %lx) = 0x%lx\n", trace_pid, index, connection, a[2], a[3], a[4], a[5], result);
	return result;
}

// The surfaces this process has open (an IOSurfaceClient of the framework's for each), by ID. A kernel answers a
// lookup of one the task already has with -1 where the record's first address would be, and IOSurface.framework then
// takes its own record of the surface from its cache (IOSurfaceClientLookupFromMachPort). Given a whole record
// again it made a second client for the surface and put that in the cache in place of the first, which others still
// held: the simulator's render server, handed a surface by port that it had already, later used a client that had
// been freed. A surface is open from its create or first lookup to the release of its client (trap 4).
static uint32_t open_surfaces[4096];
static char open_surfaces_lock;

static bool surface_open(uint32_t surface, int change)
{
	while (__atomic_test_and_set(&open_surfaces_lock, __ATOMIC_ACQUIRE))
		;
	bool found = false;
	int free_slot = -1;
	for (unsigned i = 0; i < sizeof(open_surfaces) / sizeof(open_surfaces[0]); i++)
	{
		if (open_surfaces[i] == surface)
		{
			found = true;
			if (change < 0)
				open_surfaces[i] = 0;
			break;
		}
		if (!open_surfaces[i] && free_slot < 0)
			free_slot = (int) i;
	}
	if (!found && change > 0 && free_slot >= 0)
		open_surfaces[free_slot] = surface;
	__atomic_clear(&open_surfaces_lock, __ATOMIC_RELEASE);
	return found;
}

static long mach_msg2(long* a)
{
	uint64_t data = a[0], options = a[1];
	uint32_t bits = (uint32_t) a[2], send_size = (uint32_t) ((uint64_t) a[2] >> 32);
	uint32_t remote = (uint32_t) a[3], local = (uint32_t) ((uint64_t) a[3] >> 32);
	uint32_t voucher = (uint32_t) a[4], id = (uint32_t) ((uint64_t) a[4] >> 32);
	uint32_t rcv_name = (uint32_t) ((uint64_t) a[5] >> 32);
	uint32_t rcv_size = (uint32_t) a[6], priority = (uint32_t) ((uint64_t) a[6] >> 32);
	uint64_t timeout = a[7], rcv_addr = 0;
	if (options & MACH64_MSG_VECTOR)
	{
		// the message and where to receive, apart (its second element, auxiliary data, has no place in the old trap)
		const struct mach_msg_vector* v = (const struct mach_msg_vector*) data;
		data = v[0].data;
		rcv_addr = v[0].rcv_addr;
		if (v[0].rcv_size)
			rcv_size = v[0].rcv_size;
		// (with a vector the register holds how many elements it has, not the message's size)
		send_size = v[0].send_size;
	}
	if ((options & MACH64_SEND_MSG) && data)
	{
		uint32_t* header = (uint32_t*) data;
		header[0] = bits;
		header[1] = send_size;
		header[2] = remote;
		header[3] = local;
		header[4] = voucher;
		header[5] = id;
	}
	if ((options & 3) == 3 && !(options & MACH64_MSG_VECTOR) && data && mach_vm_map_request((uint32_t*) data, id, remote, local, send_size))
		return 0;
	// io_connect_map_memory_into_task (IOConnectMapMemory): iokitd is a process, not a kernel, and cannot map into
	// this one. It lends the memory as a file instead, which is mapped here (client_memory); the answer is put
	// together as the kernel's would be.
	if ((options & 3) == 3 && !(options & MACH64_MSG_VECTOR) && data && id == 2863 && send_size == 72)
	{
		uint32_t* message = (uint32_t*) data;
		uint32_t memory_type = message[12];
		uint64_t address = 0, size = 0;
		long result = client_memory(remote, local, memory_type, &address, &size);
		if (verbose)
			LOG("applehost[%d]: IOConnectMapMemory type %u = 0x%lx: 0x%llx + 0x%llx\n", trace_pid, memory_type, result, address, size);
		message[0] = 0x1200;
		message[1] = result == 0 ? 52 : 36;
		message[2] = 0;
		message[3] = local;
		message[4] = 0;
		message[5] = 2963;
		message[6] = 0;
		message[7] = 1;
		message[8] = (uint32_t) result;
		memcpy(&message[9], &address, 8);
		memcpy(&message[11], &size, 8);
		return 0;
	}
	// Requests whose form changed since the XNU that darlingserver holds: sent in the form it knows
	if ((options & 3) == 3 && !(options & MACH64_MSG_VECTOR) && data && id == 3403 && send_size == 64 && ((const uint32_t*) data)[6] == 3)
	{
		// mach_ports_register: three port descriptors now; an out-of-line array of ports and its count then
		uint32_t* message = (uint32_t*) data;
		uint32_t ports[3] = { message[7], message[10], message[13] };
		uint32_t old[40] = { bits, 56, remote, local, voucher, id, 1 };
		uint64_t array = (uint64_t) ports;
		memcpy(&old[7], &array, 8);
		old[9] = (2u << 24) | ((message[9] >> 16 & 0xff) << 16); // an array of ports, of the rights the descriptors named
		old[10] = 3;
		old[11] = 0;
		old[12] = 1; // the NDR record
		old[13] = 3;
		long old_args[9] = { (long) old, (long) (uint32_t) options, 56, sizeof(old), rcv_name, (long) timeout, priority, 0, 0 };
		long r = mach(MACH_TRAP_mach_msg_overwrite, old_args);
		if (r == 0)
			memcpy(message, old, old[1] < rcv_size ? old[1] : rcv_size);
		if (verbose)
			LOG("applehost: mach_msg2: mach_ports_register (0x%x, 0x%x, 0x%x) = %ld, %d\n", ports[0], ports[1], ports[2], r, (int) old[8]);
		return r;
	}
	if ((options & 3) == 3 && !(options & MACH64_MSG_VECTOR) && data && id == 3404)
	{
		// mach_ports_lookup: the answer is three port descriptors now; an out-of-line array of ports then
		uint32_t* message = (uint32_t*) data;
		uint32_t old[64];
		memcpy(old, message, send_size < sizeof(old) ? send_size : sizeof(old));
		long old_args[9] = { (long) old, (long) (uint32_t) options, send_size, sizeof(old), rcv_name, (long) timeout, priority, 0, 0 };
		long r = mach(MACH_TRAP_mach_msg_overwrite, old_args);
		if (r != 0)
			return r;
		if (!(old[0] & 0x80000000u) || old[6] != 1)
		{
			// an error: as it is
			memcpy(message, old, old[1] < rcv_size ? old[1] : rcv_size);
			return 0;
		}
		uint64_t array;
		memcpy(&array, &old[7], 8);
		uint32_t count = old[10], ports[3] = { 0, 0, 0 };
		for (uint32_t i = 0; i < count && i < 3 && array; i++)
			ports[i] = ((const uint32_t*) array)[i];
		if (array && count)
		{
			long deallocate[9] = { task_self_name, (long) (array & ~(HOST_PAGE - 1)), (long) HOST_PAGE };
			mach(MACH_TRAP_vm_deallocate, deallocate);
		}
		message[0] = old[0];
		message[1] = 64;
		message[2] = old[2];
		message[3] = old[3];
		message[4] = old[4];
		message[5] = old[5];
		message[6] = 3;
		for (int i = 0; i < 3; i++)
		{
			message[7 + i * 3] = ports[i];
			message[8 + i * 3] = 0;
			message[9 + i * 3] = 17u << 16; // a send right, in a port descriptor
		}
		if (verbose && !trace_terse)
			LOG("applehost: mach_msg2: mach_ports_lookup = 0x%x, 0x%x, 0x%x\n", ports[0], ports[1], ports[2]);
		return 0;
	}
	// A receive that waits in step with a sender (MACH_RCV_SYNC_WAIT, a reply to a synchronous XPC message): the port
	// it is in step with travels where a sent message's destination does; the old trap takes it as its "notify" port.
	if ((options & 0x4000) && !(options & MACH64_SEND_MSG))
		priority = remote;
	long args[9] = { (long) data, (long) (uint32_t) options, send_size, rcv_size, rcv_name, (long) timeout, priority, (long) rcv_addr, 0 };
	if (verbose && !trace_terse)
		LOG("applehost: mach_msg2: options 0x%llx, id %u to 0x%x (reply to 0x%x), %u bytes, receive %u bytes on 0x%x\n", options, id,
			remote, local, send_size, rcv_size, rcv_name);
	if (verbose && !trace_terse && (options & MACH64_SEND_MSG) && send_size >= 44)
	{
		const uint32_t* q = (const uint32_t*) data;
		LOG("applehost: mach_msg2: sent %x %x %x %x %x %x %x %x %x %x %x %x %x %x\n", q[6], q[7], q[8], q[9], q[10], q[11], q[12], q[13],
			q[14], q[15], q[16], q[17], q[18], q[19]);
	}
	if (verbose && !trace_terse && (options & MACH64_SEND_MSG) && send_size > 28 && id >= 0x10000000)
	{
		// an XPC message: its text (the keys and names in it)
		char text[400];
		uint32_t n = send_size - 24 < sizeof(text) - 1 ? send_size - 24 : sizeof(text) - 1;
		for (uint32_t i = 0; i < n; i++)
		{
			char c = ((const char*) data)[24 + i];
			text[i] = c >= 32 && c < 127 ? c : '.';
		}
		text[n] = 0;
		LOG("applehost: mach_msg2: xpc: %s\n", text);
	}
	bool request = (options & 3) == 3 && data && send_size >= 24 && id < 0x10000000;
	uint32_t request_flavor = request && send_size >= 40 ? ((const uint32_t*) data)[9] : 0;
	if (request && id == 2865 && send_size >= 48 && ((const uint32_t*) data)[8] == 34 && ((const uint32_t*) data)[9] >= 1)
	{
		// (IOSurfaceLookupFromMachPort: the port, a scalar, becomes the surface it stands for)
		uint64_t* scalar = (uint64_t*) ((char*) data + 40);
		uint32_t surface = surface_of_port((uint32_t) *scalar);
		if (verbose)
			LOG("applehost[%d]: a surface is looked up by its port 0x%llx: %s 0x%x\n", trace_pid, (unsigned long long) *scalar, surface ? "surface" : "not one of ours", surface);
		if (surface)
			*scalar = surface;
	}
	uint32_t method_selector = request && id == 2865 && send_size >= 40 ? ((const uint32_t*) data)[8] : ~0u;
	uint64_t own_from = 0, own_length = 0;
	if (request && id == 2865 && send_size >= 44 + 0x70 && ((const uint32_t*) data)[8] == 9 && ((const uint32_t*) data)[9] == 0
		&& ((const uint32_t*) data)[10] >= 0x70)
	{
		// (a resource of the GPU's is asked for: a buffer over the program's own memory? See own_buffers.)
		const char* asked = (const char*) data + 44;
		uint32_t kind;
		memcpy(&kind, asked + 0x58, 4);
		if (kind == 1)
		{
			memcpy(&own_from, asked + 0x38, 8);
			memcpy(&own_length, asked + 0x48, 8);
		}
	}
	uint64_t mapped_size = 0;
	if (request && id == 4811 && send_size >= 100 && verbose)
		memcpy(&mapped_size, (const uint32_t*) data + 14, 8);
	long ret = mach(MACH_TRAP_mach_msg_overwrite, args);
	if (request && ret == 0 && id == 4811 && mapped_size && verbose)
	{
		// (tracing: memory of an object mapped here, another program's shared with this one as a rule: where,
		// how much, and how much of it is not zero, by a byte in every 64, of at most the first megabyte)
		const uint32_t* r = (const uint32_t*) (rcv_addr ? rcv_addr : data);
		if (r[5] == 4911 && r[8] == 0)
		{
			uint64_t address;
			memcpy(&address, &r[9], 8);
			uint64_t look = mapped_size < 0x100000 ? mapped_size : 0x100000, set = 0;
			static char page[4096];
			for (uint64_t at = 0; at < look; at += 4096)
			{
				// (read through the kernel, which answers an error where the pages cannot be read)
				long got = linux_syscall(-100, (long) "/proc/self/mem", 0, 0, 0, 0, 56 /* openat */);
				if (got < 0)
					break;
				long n = linux_syscall(got, (long) page, sizeof(page), (long) (address + at), 0, 0, 67 /* pread64 */);
				linux_syscall(got, 0, 0, 0, 0, 0, 57 /* close */);
				if (n != (long) sizeof(page))
					break;
				for (unsigned k = 0; k < sizeof(page); k += 64)
					set += page[k] != 0 || page[k + 1] != 0 || page[k + 2] != 0 || page[k + 3] != 0;
			}
			LOG("applehost[%d]: an object's memory is mapped at 0x%llx, 0x%llx bytes: %llu of %llu sampled words set\n", trace_pid,
				(unsigned long long) address, (unsigned long long) mapped_size, (unsigned long long) set, (unsigned long long) (look / 64));
		}
	}
	if (request && ret == 0)
	{
		// A routine that darlingserver's XNU does not have (MIG_BAD_ID)
		uint32_t* r = (uint32_t*) (rcv_addr ? rcv_addr : data);
		if (r[1] == 36 && r[8] == (uint32_t) -303)
		{
			// mach_port_assert_attributes (a port's guard is as libxpc expects, or the caller dies): it is
			bool asserted = id == 3242 && request_flavor == 8;
			// mach_port_is_connection_for_service (libxpc, of a connection that arrives at a listener: is its port
			// one made for this service? If not, the connection is dropped): it is, under no filter policy
			static int no_3240 = -1;
			if (no_3240 < 0)
				no_3240 = access("/private/var/db/applehost-no-3240", F_OK) == 0;
			bool connection = id == 3240 && rcv_size >= 44 && !no_3240;
			if (verbose && !(trace_terse && (asserted || connection)))
				LOG("applehost[%d]: MIG routine %u is not there%s\n", trace_pid, id, asserted || connection ? ": answered as held" : "");
			if (asserted)
				r[8] = 0;
			if (connection)
			{
				r[1] = 44;
				r[8] = 0;
				r[9] = r[10] = 0;
			}
		}
	}
	if (request && ret == 0 && id == 2865)
	{
		// An IOSurface record from iokitd (a create or a lookup's answer to IOConnectCallMethod): it names the surface
		// where the kernel's has addresses (macos/iokitd/AppleServices.mm). The surface's memory and its two shared
		// regions are mapped here and their addresses written in.
		uint32_t* r = (uint32_t*) (rcv_addr ? rcv_addr : data);
		if (r[5] == 2965 && r[8] == 0 && r[1] >= 44 + r[9])
		{
			// (any client memory words in what a connection answers, among its bytes and its scalars)
			client_memory_words(remote, local, (char*) r + 40, r[9]);
			if (own_from && own_length && r[9] >= 16)
			{
				// (the resource's memory, iokitd's, is the answer's second word, an address by now)
				uint64_t to;
				memcpy(&to, (char*) r + 48, 8);
				if (to && (to >> 40) != 0x415056)
					own_buffer_made(remote, own_from, to, own_length);
			}
			uint32_t* scalars = (uint32_t*) ((char*) r + 40 + ((r[9] + 3) & ~3u));
			if (scalars[0] <= 16 && (char*) (scalars + 1) + 8 * scalars[0] <= (char*) r + r[1])
			{
				client_memory_words(remote, local, (char*) (scalars + 1), 8 * scalars[0]);
				for (uint32_t i = 0; i < scalars[0]; i++)
				{
					uint64_t word;
					memcpy(&word, (char*) (scalars + 1) + 8 * i, 8);
					if ((word >> 32) == 0x41504f52)
					{
						// (a surface's port: surface_port)
						uint64_t port = surface_port(remote, local, (uint32_t) word);
						if (verbose)
							LOG("applehost[%d]: surface %u's port: 0x%llx\n", trace_pid, (uint32_t) word, (unsigned long long) port);
						memcpy((char*) (scalars + 1) + 8 * i, &port, 8);
					}
				}
			}
		}
		if (r[5] == 2965 && r[8] == 0 && r[9] >= 128 && r[1] >= 40 + r[9])
		{
			uint64_t record[3];
			memcpy(record, (const char*) r + 40, sizeof(record));
			if ((record[0] & 0xffffffff00000000ull) == 0x4153524600000000ull)
			{
				uint32_t surface = (uint32_t) record[0];
				surface_connection = remote;
				if ((method_selector == 4 || method_selector == 34) && surface_open(surface, 0))
				{
					// (a lookup of a surface this process has: see open_surfaces)
					record[0] = ~0ull;
					memcpy((char*) r + 40, record, 8);
					if (verbose)
						LOG("applehost[%d]: surface %u is looked up again: already open here\n", trace_pid, surface);
				}
				else
				{
				surface_open(surface, 1);
				for (int k = 0; k < 3; k++)
				{
					uint64_t address = 0, size = 0;
					long result = client_memory(remote, local, surface * 4 + k, &address, &size);
					record[k] = result == 0 ? address : 0;
					if (verbose)
						LOG("applehost[%d]: surface %u, memory %d = 0x%lx: 0x%llx + 0x%llx\n", trace_pid, surface, k, result, address, size);
				}
				memcpy((char*) r + 40, record, sizeof(record));
				}
			}
		}
	}
	if ((options & MACH64_MSG_VECTOR) && (options & 2) && ret == 0)
	{
		// the auxiliary data of a received message: none comes through the old trap. Said so in the buffer for it
		// (its header's size, zero), which otherwise holds what the caller left there.
		const struct mach_msg_vector* v = (const struct mach_msg_vector*) a[0];
		if (v[1].rcv_addr && v[1].rcv_size >= 8)
			memset((void*) v[1].rcv_addr, 0, 8);
		else if (v[1].data && v[1].rcv_size >= 8)
			memset((void*) v[1].data, 0, 8);
	}
	if (verbose && !trace_terse && (options & 2) && ret == 0)
	{
		const uint32_t* r = (const uint32_t*) (rcv_addr ? rcv_addr : data);
		LOG("applehost: mach_msg2: received id %u, %u bytes: %x %x %x %x %x %x %x %x\n", r[5], r[1], r[6], r[7], r[8], r[9], r[10], r[11],
			r[12], r[13]);
		if (r[5] >= 0x10000000 && r[1] > 28 && r[1] <= rcv_size)
		{
			// an XPC message: its text
			char text[400];
			uint32_t n = r[1] - 24 < sizeof(text) - 1 ? r[1] - 24 : sizeof(text) - 1;
			for (uint32_t i = 0; i < n; i++)
			{
				char c = ((const char*) r)[24 + i];
				text[i] = c >= 32 && c < 127 ? c : '.';
			}
			text[n] = 0;
			LOG("applehost: mach_msg2: received xpc: %s\n", text);
		}
	}
	return ret;
}

// ---------------------------------------------------------------------------------------------------------------------
// Threads. Apple's libpthread registers where a new thread and a workqueue thread start (bsdthread_register); the
// emulation starts them there, on its own side of the fence: Linux's thread pointer in the thread register, and a
// TSD base (for Darling's libraries) that it computed for Darling's libpthread, not Apple's. So it is given entry
// points here instead, which give the thread its two identities and go on to Apple's.

#define SYS_bsdthread_register 366
#define LINUX_NR_munmap 215
#define KERNEL_TSD_SIZE 0x8000
#define WQ_FLAG_THREAD_REUSE 0x00020000
#define MACH_TRAP_thread_self_ 27

struct registration_data // libpthread's _pthread_registration_data, its first fields
{
	uint64_t version, dispatch_queue_offset, main_qos;
	uint32_t tsd_offset;
};

static uint64_t apple_thread_start, apple_wqthread_start, apple_tsd_offset;
static uint64_t darling_thread_start, darling_wqthread_start, darling_tsd_offset;
extern void applehost_thread_entry(void);
extern void applehost_wqthread_entry(void);

struct jump
{
	uint64_t entry, tp;
};

// the kernel side's TSD of a thread Apple's libpthread made: a block of its own, laid out as Darling's libpthread
// lays out a thread (its TSD at darling_tsd_offset), with the slots Darling's libraries read before they write
static uint64_t* kernel_identity(uint64_t self)
{
	long block = linux_syscall(0, KERNEL_TSD_SIZE, 3, 0x22 /* MAP_PRIVATE | MAP_ANONYMOUS */, -1, 0, LINUX_NR_mmap);
	if (block < 0 && block > -4096)
		return NULL;
	uint64_t* tsd = (uint64_t*) (block + darling_tsd_offset);
	tsd[0] = block;                         // pthread_self, for Darling's libpthread: this block
	tsd[1] = block + KERNEL_TSD_SIZE - 64;  // where the kernel side's errno is
	_thread_set_tsd_base(tsd);
	long none[9] = { 0 };
	tsd[3] = (uint32_t) mach(MACH_TRAP_thread_self_, none);
	return tsd;
}

// From the emulation, as a new thread's first act on the kernel side (before the emulation keeps anything in "the
// thread's TSD"): the kernel side's identity of a thread of Apple's libpthread, or of a workqueue thread.
// (twice per thread: from mldr's new thread, where "the kernel" sets its TSD base, with that base (bit 2 of the
// second argument); and from the emulation's thread wrapper, with the thread itself: nothing left to do by then.)
static void thread_adopt_hook(void* thread, int how)
{
	bool workqueue = how & 1, base = how & 2;
	uint64_t self = base ? (uint64_t) thread - apple_tsd_offset : (uint64_t) thread;
	if (!apple_thread_start || (!workqueue && self >= KERNEL_SIDE))
		return; // a thread of Darling's own libpthread
	long tid = linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid);
	struct thread_entry* t = thread_entry(tid, true);
	if (!t)
		return;
	uint64_t tp = get_tp();
	if (!base && t->native_tp == tp && t->kernel_tsd)
		return;
	t->native_tp = tp;
	t->apple_tsd = (uint64_t) zero_tsd;
	t->wq_self = t->wq_stack = 0;
	t->kernel_tsd = kernel_identity(self);
}

static struct thread_entry* adopt(uint64_t self, uint64_t apple_tsd)
{
	long tid = linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid);
	struct thread_entry* t = thread_entry(tid, true);
	if (!t)
	{
		LOG("applehost: too many threads\n");
		last_words("process %ld: too many threads: the process is ended\n", linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */));
		linux_syscall(71, 0, 0, 0, 0, 0, 94);
	}
	uint64_t tp = get_tp();
	if (t->native_tp != tp)
	{
		// a new thread (or a Linux thread ID used again)
		t->native_tp = tp;
		t->kernel_tsd = kernel_identity(self);
	}
	if (t->kernel_tsd)
		t->port = (uint32_t) t->kernel_tsd[3];
	t->apple_tsd = apple_tsd;
	// the emulation starts its threads with signals blocked; Apple's code needs its system calls delivered
	unsigned long sigsys_bit = 1ul << (LINUX_SIGSYS - 1);
	linux_syscall(1 /* SIG_UNBLOCK */, (long) &sigsys_bit, 0, 8, 0, 0, LINUX_NR_rt_sigprocmask);
	return t;
}

// from applehost_thread_entry: x0 is the thread (its pthread_t), the stack is the thread's own
struct jump applehost_adopt_thread(uint64_t self, uint64_t* arguments)
{
	// a thread of Darling's own libpthread (the kernel side's helpers): its structures are the kernel side's
	if (self >= KERNEL_SIDE || !apple_thread_start)
		return (struct jump) { darling_thread_start, 0 };
	struct thread_entry* t = adopt(self, self + apple_tsd_offset);
	// the thread's port, its second argument: this thread's own, whatever the emulation read from a TSD
	if (t->port)
		arguments[1] = t->port;
	return (struct jump) { apple_thread_start, t->apple_tsd };
}

struct kevent_qos
{
	uint64_t ident;
	int16_t filter;
	uint16_t flags;
	int32_t qos;
	uint64_t udata;
	uint32_t fflags, xflags;
	int64_t data;
	uint64_t ext[4];
};

// Mach port sources that were just deleted. XNU delivers no event of a source after the call that deletes it;
// the emulation can still start a workqueue thread with one it had queued, and libdispatch then reads the source
// it has freed (WindowServer died of it soon after a login). An event of a port source whose deletion was asked
// for and that has not been added again is taken out of what a thread is started with. (By the source's own
// word, udata, with the port: a port's name is given out again.)
static struct { uint64_t ident, udata; } deleted_sources[256];
static unsigned deleted_next;

static void note_source_changes(const struct kevent_qos* changes, long count)
{
	for (long i = 0; changes && i < count; i++)
	{
		if (changes[i].filter != -8 /* EVFILT_MACHPORT */)
			continue;
		if (changes[i].flags & 2 /* EV_DELETE */)
		{
			unsigned slot = __atomic_fetch_add(&deleted_next, 1, __ATOMIC_RELAXED) % (sizeof(deleted_sources) / sizeof(deleted_sources[0]));
			deleted_sources[slot].udata = changes[i].udata;
			deleted_sources[slot].ident = changes[i].ident;
		}
		else if (changes[i].flags & 1 /* EV_ADD */)
			for (unsigned k = 0; k < sizeof(deleted_sources) / sizeof(deleted_sources[0]); k++)
				if (deleted_sources[k].ident == changes[i].ident && deleted_sources[k].udata == changes[i].udata)
					deleted_sources[k].ident = 0;
	}
}

static bool source_deleted(const struct kevent_qos* event)
{
	if (event->filter != -8 || !event->ident)
		return false;
	for (unsigned k = 0; k < sizeof(deleted_sources) / sizeof(deleted_sources[0]); k++)
		if (deleted_sources[k].ident == event->ident && deleted_sources[k].udata == event->udata)
			return true;
	return false;
}

// workqueue threads are Apple's libdispatch's only (the kernel side asks for none)
struct jump applehost_adopt_wqthread(uint64_t self, uint64_t* arguments)
{
	if (!apple_wqthread_start)
		return (struct jump) { darling_wqthread_start, 0 };
	// A thread started again (WQ_FLAG_THREAD_REUSE) is handed what the emulation read back from "the thread's TSD and
	// structure", which are the kernel side's here: the thread and its stack are the ones it was first started with.
	long tid = linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid);
	struct thread_entry* known = thread_entry(tid, false);
	if (known && known->wq_self && (arguments[4] & WQ_FLAG_THREAD_REUSE))
	{
		self = arguments[0] = known->wq_self;
		arguments[2] = known->wq_stack;
	}
	else if (known)
	{
		known->wq_self = self;
		known->wq_stack = arguments[2];
	}
	struct thread_entry* t = adopt(self, self + apple_tsd_offset);
	if ((arguments[4] & 0x000c0000) && arguments[3])
	{
		// (events of sources deleted since: see note_source_changes. After a workloop's ID, where there is one.)
		struct kevent_qos* events = (struct kevent_qos*) arguments[3];
		int count = (int) arguments[5], kept = 0;
		for (int i = 0; i < count; i++)
		{
			if (source_deleted(&events[i]))
			{
				if (verbose)
					LOG("applehost[%d]: an event of port 0x%llx, a source deleted since, is dropped\n", trace_pid, events[i].ident);
				continue;
			}
			if (kept != i)
				events[kept] = events[i];
			kept++;
		}
		arguments[5] = (uint64_t) kept;
	}
	if (verbose && !trace_terse)
		LOG("applehost: workqueue thread: self 0x%llx, port 0x%llx -> 0x%x, flags 0x%llx\n", self, arguments[1], t->port, arguments[4]);
	if (verbose && !trace_terse && (arguments[4] & 0x000c0000) && arguments[3])
	{
		// the events it is started with (WQ_FLAG_THREAD_KEVENT, WQ_FLAG_THREAD_WORKLOOP: after the workloop's ID)
		const struct kevent_qos* events = (const struct kevent_qos*) arguments[3];
		int count = (int) arguments[5];
		for (int i = 0; i < count && i < 8; i++)
		{
			LOG("applehost:   event: ident 0x%llx filter %d flags 0x%x fflags 0x%x data %lld ext 0x%llx %lld\n", events[i].ident, events[i].filter,
				events[i].flags, events[i].fflags, events[i].data, events[i].ext[0], events[i].ext[1]);
			if (events[i].filter == -8 && events[i].ext[0] && events[i].ext[1] >= 24 && events[i].fflags == 0)
			{
				// (a message that came with the event: its ID and size, and its trailer: type, size, sequence, the
				// sender's security token, then its audit token, whose sixth word is the sender's process)
				const uint32_t* m = (const uint32_t*) events[i].ext[0];
				const uint32_t* trailer = (const uint32_t*) ((const char*) m + ((m[1] + 3) & ~3u));
				LOG("applehost:   message %u, %u bytes; trailer %x %x %x; %x %x; %x %x %x %x %x %x %x %x\n", m[5], m[1], trailer[0], trailer[1], trailer[2],
					trailer[3], trailer[4], trailer[5], trailer[6], trailer[7], trailer[8], trailer[9], trailer[10], trailer[11], trailer[12]);
			}
		}
	}
	if (t->port)
		arguments[1] = t->port;
	return (struct jump) { apple_wqthread_start, t->apple_tsd };
}

// The entries themselves: every argument register is Apple's (thread_start and start_wqthread take six), kept
// across the call above; then the thread register, and on to the entry.
__asm__(".text\n.align 2\n"
		".globl _applehost_thread_entry\n"
		"_applehost_thread_entry:\n"
		"	stp x0, x1, [sp, #-80]!\n"
		"	stp x2, x3, [sp, #16]\n"
		"	stp x4, x5, [sp, #32]\n"
		"	stp x6, x7, [sp, #48]\n"
		"	stp x29, x30, [sp, #64]\n"
		"	mov x1, sp\n"
		"	bl _applehost_adopt_thread\n"
		"	b Lapplehost_enter_thread\n"
		".globl _applehost_wqthread_entry\n"
		"_applehost_wqthread_entry:\n"
		"	stp x0, x1, [sp, #-80]!\n"
		"	stp x2, x3, [sp, #16]\n"
		"	stp x4, x5, [sp, #32]\n"
		"	stp x6, x7, [sp, #48]\n"
		"	stp x29, x30, [sp, #64]\n"
		"	mov x1, sp\n"
		"	bl _applehost_adopt_wqthread\n"
		"Lapplehost_enter_thread:\n"
		"	mov x16, x0\n"
		"	mov x17, x1\n"
		"	ldp x29, x30, [sp, #64]\n"
		"	ldp x6, x7, [sp, #48]\n"
		"	ldp x4, x5, [sp, #32]\n"
		"	ldp x2, x3, [sp, #16]\n"
		"	ldp x0, x1, [sp], #80\n"
		"	cbz x17, 1f\n"
		"	msr tpidr_el0, x17\n"
		"1:	br x16\n");

static long bsdthread_register(long* args)
{
	const struct registration_data* data = (const struct registration_data*) args[3];
	if (!darling_thread_start)
	{
		// what Darling's own libpthread registered when this program started
		darling_thread_start = (uint64_t) *kernel->thread_entry;
		darling_wqthread_start = (uint64_t) *kernel->wqthread_entry;
	}
	apple_thread_start = args[0];
	apple_wqthread_start = args[1];
	apple_tsd_offset = data && args[4] >= sizeof(*data) ? data->tsd_offset : 0;
	args[0] = (long) applehost_thread_entry;
	args[1] = (long) applehost_wqthread_entry;
	long features = bsd(SYS_bsdthread_register, args);
	if (verbose)
		LOG("applehost: bsdthread_register: Apple's thread_start 0x%llx, start_wqthread 0x%llx, TSD at +0x%llx; features 0x%lx\n",
			apple_thread_start, apple_wqthread_start, apple_tsd_offset, features);
	return features;
}

// sysctl names of today's XNU that the emulation does not have, which launchd reads (and stops without) or sets at
// boot. Numbers of our own stand for them: { SYSCTL_OWN, index }.
#define SYSCTL_OWN 0x7a7a
static struct own_sysctl
{
	const char* name;
	char value[64];
	size_t length;
} own_sysctls[] = {
	{ "hw.cpusubtype", { 2 }, 4 }, // arm64e, as Apple silicon says (the emulation says 0, any arm64, and `log` then reads
	                               // a program's format strings out of the other slice of its file: garbled messages)
	{ "hw.ephemeral_storage", { 0 }, 4 },
	// (the sandbox's sentinel, a string of the kernel's that Security.framework reads while it makes a keychain's
	// file; without it `security create-keychain` removes the file it has just made and says the keychain "could
	// not be found")
	{ "security.mac.sandbox.sentinel", "sb-0000000000000000", 20 },
	{ "hw.mempath", { 0 }, 4 },
	{ "hw.model", "VirtualMac2,1", 14 }, // (with hw.target below: a virtual Mac. trustd's analytics throw without a model)
	{ "hw.osenvironment", "", 1 },
	{ "hw.target", "VMA2MACOSAP", 12 },
	// (hw.tbfrequency is the emulation's: the host counter's 24 MHz, which is the Mac's and agrees with apple_ticks)
	{ "kern.bootobjectspath", "", 1 },
	{ "kern.bootuuid", "", 1 },
	{ "kern.dyld_flags", { 0 }, 4 },
	{ "kern.hv_vmm_present", { 1 }, 4 }, // not on Apple's hardware (watchdogd then goes without its kernel driver)
	{ "kern.initproc_spawned", { 0 }, 4 },
	{ "kern.iossupportversion", "27.0", 5 },
	{ "kern.minimalboot", { 0 }, 4 },
	// (the emulation says 49152 and counts Linux's open files in kern.num_files, the whole machine's: CoreSimulator
	// then refuses to boot a device, "insufficient system resources". Linux has no such limit to run into.)
	{ "kern.maxfiles", { 0, 0, 0x40 }, 4 },
	// the root's own version (set from its SystemVersion.plist when a program starts; the emulation names the
	// macOS Darling was made for). What `if #available` asks: with an old answer SwiftUI's controlActiveState
	// setter calls itself until the stack ends (SecurityAgent, as it made the login window).
	{ "kern.osproductversion", "27.0", 5 },
	{ "kern.osproductversioncompat", "10.16", 6 },
	{ "kern.osreleasetype", "User", 5 },
	// (512 and 64, XNU's own: opendirectoryd lets half the first in at once, and with no answer lets none in)
	{ "kern.wq_max_threads", { 0, 2 }, 4 },
	{ "kern.wq_max_constrained_threads", { 64 }, 4 },
	{ "kern.osvariant_status", { 0 }, 8 },
	{ "kern.serverperfmode", { 0 }, 4 },
	{ "security.mac.amfi.allow_only_platform_code", { 0 }, 4 },
	{ "security.mac.img4.ignition_blob", { 0 }, 4 },
	{ "security.mac.lockdown_mode_state", { 0 }, 4 },
	{ "security.mac.lockdown_mode_state_public", { 0 }, 4 },
	{ "net.necp.drop_dest_level", { 0 }, 4 },
};

static int own_sysctl_index(const char* name, size_t length)
{
	for (unsigned i = 0; i < sizeof(own_sysctls) / sizeof(own_sysctls[0]); i++)
		if (strncmp(own_sysctls[i].name, name, length) == 0 && own_sysctls[i].name[strnlen(name, length)] == 0)
			return (int) i;
	return -1;
}

static long own_sysctl(int index, void* old, size_t* old_length, const void* new, size_t new_length)
{
	if (index < 0 || index >= (int) (sizeof(own_sysctls) / sizeof(own_sysctls[0])))
		return -2; // ENOENT
	struct own_sysctl* v = &own_sysctls[index];
	if (old_length)
	{
		if (old && *old_length < v->length)
			return -12; // ENOMEM
		if (old)
			memcpy(old, v->value, v->length);
		*old_length = v->length;
	}
	if (new && new_length && new_length <= sizeof(v->value))
	{
		memset(v->value, 0, sizeof(v->value));
		memcpy(v->value, new, new_length);
		v->length = new_length;
	}
	return 0;
}


static void answer(struct linux_mcontext* mc, long ret)
{
	if (ret < 0 && ret >= -4095)
	{
		mc->x[0] = -ret;
		mc->pstate |= PSTATE_C;
	}
	else
	{
		mc->x[0] = ret;
		mc->pstate &= ~PSTATE_C;
	}
}

// Orphans. A process whose parent ends becomes process 1's child, on Linux as in XNU; XNU itself then takes such a
// child away when it ends (it never asks launchd, which waits only for the processes it started). Linux leaves
// it a zombie until its new parent waits, and launchd never does: the zombies stayed for good, in the process group
// they were started in. Bazel's process-wrapper waits until a command's group holds only its leader: one grandchild
// that had outlived its parent, and no action ever finished. So in process 1: the processes launchd itself starts
// are noted (posix_spawn), and a zombie child that is none of them is waited for here, on launchd's way into a
// system call (a child's end sends it SIGCHLD, so it comes this way), at most every 100 ms.
static uint8_t launchd_started[1 << 19]; // one bit for each process ID (Linux's largest is 2^22)
static int launchd_starting;
static void note_started(long pid)
{
	if (pid > 0 && pid < (long) sizeof(launchd_started) * 8)
		__atomic_or_fetch(&launchd_started[pid >> 3], (uint8_t) (1 << (pid & 7)), __ATOMIC_RELAXED);
}
static void reap_orphans(void)
{
	static uint64_t last;
	static int busy;
	struct { long seconds, nanoseconds; } now;
	if (linux_syscall(1 /* CLOCK_MONOTONIC */, (long) &now, 0, 0, 0, 0, 113 /* clock_gettime */) != 0)
		return;
	uint64_t t = (uint64_t) now.seconds * 1000 + now.nanoseconds / 1000000, before = __atomic_load_n(&last, __ATOMIC_RELAXED);
	if (t - before < 100 || __atomic_load_n(&launchd_starting, __ATOMIC_ACQUIRE) || __atomic_exchange_n(&busy, 1, __ATOMIC_ACQUIRE))
		return;
	__atomic_store_n(&last, t, __ATOMIC_RELAXED);
	// (Every process's state and parent, from /proc: this kernel has no list of a process's children there.)
	// (opened as the program would, through the emulation: the container's own /proc, where process IDs are the
	// container's. Linux's "/proc" from here is the one outside, with other numbers and launchd not process 1.)
	long open_directory[9] = { (long) "/proc", 0x100000 /* O_DIRECTORY, Darwin's */ };
	long directory = bsd(5, open_directory);
	char entries[8192];
	for (long length; directory >= 0 && (length = linux_syscall(directory, (long) entries, sizeof(entries), 0, 0, 0, 61 /* getdents64 */)) > 0; )
		for (long at = 0; at < length; )
		{
			// (a record: the inode and an offset, 8 bytes each, its length in 2, the type, then the name)
			const char* name = entries + at + 19;
			at += *(const uint16_t*) (entries + at + 16);
			long pid = 0;
			for (const char* c = name; *c >= '0' && *c <= '9'; c++)
				pid = pid * 10 + (*c - '0');
			if (name[0] < '1' || name[0] > '9' || pid <= 1 || pid >= (long) sizeof(launchd_started) * 8
				|| (launchd_started[pid >> 3] & (1 << (pid & 7))))
				continue;
			char path[40] = "/proc/", stat[512];
			int k = 6;
			for (const char* c = name; *c >= '0' && *c <= '9' && k < 30; c++)
				path[k++] = *c;
			memcpy(path + k, "/stat", 6);
			long open_stat[9] = { (long) path, 0 /* O_RDONLY */ };
			long fd = bsd(5, open_stat);
			long got = fd >= 0 ? linux_syscall(fd, (long) stat, sizeof(stat) - 1, 0, 0, 0, 63 /* read */) : 0;
			if (fd >= 0)
			{
				long close_stat[9] = { fd };
				bsd(6, close_stat);
			}
			// ("ID (name) state parent ...": the name may hold parentheses of its own, so from its last one)
			long end = got;
			while (end > 0 && stat[end - 1] != ')')
				end--;
			if (end > 0 && end + 4 < got && stat[end] == ' ' && stat[end + 1] == 'Z' && stat[end + 2] == ' ' && stat[end + 3] == '1' && stat[end + 4] == ' ')
				linux_syscall(pid, 0, 1 /* WNOHANG */, 0, 0, 0, 260 /* wait4 */);
		}
	if (directory >= 0)
	{
		long close_directory[9] = { directory };
		bsd(6, close_directory);
	}
	__atomic_store_n(&busy, 0, __ATOMIC_RELEASE);
}

static int event_sockets[8], event_socket_count;

static void unix_syscall(struct linux_mcontext* mc, struct thread_entry* t)
{
	long nr = (int) mc->x[16];
	long args[9];
	memcpy(args, &mc->x[0], 9 * sizeof(long));
	// (asked every time: a process launchd forks is no process 1)
	bool process_one = linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */) == 1;
	if (process_one && nr != 2 && nr != 66 && nr != 244)
		reap_orphans();
	if (process_one && (nr == 2 || nr == 66))
		__atomic_add_fetch(&launchd_starting, 1, __ATOMIC_ACQUIRE);
	if (process_one && nr == 1)
	{
		// process 1 leaves: with it the whole system. Who asked, by the return addresses up its stack.
		char from[256] = "";
		int at = 0;
		uint64_t fp = mc->x[29];
		for (int i = 0; i < 10 && fp > 0x1000 && !(fp & 7) && at < (int) sizeof(from) - 24; i++)
		{
			const uint64_t* frame = (const uint64_t*) fp;
			at += snprintf(from + at, sizeof(from) - at, " 0x%llx", (unsigned long long) (frame[1] & 0x0000ffffffffffffull));
			if (frame[0] <= fp)
				break;
			fp = frame[0];
		}
		last_words("process 1 exits with status %ld, from 0x%llx (lr 0x%llx), called from%s\n", args[0], (unsigned long long) (mc->pc - 4),
			(unsigned long long) (mc->x[30] & 0x0000ffffffffffffull), from);
	}
	if (nr == 0) // syscall(2): the number is the first argument
	{
		nr = args[0];
		memmove(&args[0], &args[1], 8 * sizeof(long));
	}
	if (verbose && !trace_terse)
	{
		// the calls whose first (or, for the -at ones, second) argument is a path, and what is written
		static const short path_first[] = { 5, 10, 12, 15, 16, 33, 34, 56, 57, 58, 59, 132, 136, 137, 188, 190, 220, 221, 338, 340, 345, 398, 0 };
		static const short path_second[] = { 463, 464, 466, 469, 470, 472, 473, 475, 476, 0 };
		const char* path = NULL;
		for (int i = 0; path_first[i]; i++)
			if (path_first[i] == nr)
				path = (const char*) args[0];
		for (int i = 0; path_second[i]; i++)
			if (path_second[i] == nr)
				path = (const char*) args[1];
		if (path)
			LOG("applehost: bsd %ld \"%s\" (%lx, %lx, %lx, %lx)\n", nr, path, args[0], args[1], args[2], args[3]);
		else if (nr == SYS___sysctl && args[1] == 2 && args[0] && ((const int*) args[0])[0] == 0 && ((const int*) args[0])[1] == 3 && args[4])
			LOG("applehost: bsd 202 sysctlbyname \"%s\"\n", (const char*) args[4]); // the lookup of a name's numbers
		else if ((nr == 4 || nr == 397) && args[1] && args[2] > 0)
		{
			char text[161];
			long n = args[2] < 160 ? args[2] : 160;
			for (long i = 0; i < n; i++)
			{
				char c = ((const char*) args[1])[i];
				text[i] = c >= 32 && c < 127 ? c : '.';
			}
			text[n] = 0;
			LOG("applehost: bsd %ld write(%ld, \"%s\", %ld)\n", nr, args[0], text, args[2]);
		}
		else
			LOG("applehost: bsd %ld (%lx, %lx, %lx, %lx) from %llx\n", nr, args[0], args[1], args[2], args[3], mc->pc - 4);
			if (nr == 368 && (args[0] == 0x40 || args[0] == 0x100) && args[1])
			{
				// (a workqueue thread hands back its changes: the timers libdispatch arms go this way. A timer's
				// time, beside the clock as the emulation reads it)
				const uint64_t* list = (const uint64_t*) args[1];
				for (long i = 0; i < args[2] && i < 8; i++, list += 9)
					LOG("applehost:   returned: ident 0x%llx filter %d flags 0x%x fflags 0x%x data %lld ext %llu %llu; now %llu\n", (unsigned long long) list[0],
						(int) (int16_t) list[1], (unsigned) (uint16_t) (list[1] >> 16), (unsigned) (uint32_t) list[3], (long long) list[4],
						(unsigned long long) list[5], (unsigned long long) list[6], (unsigned long long) apple_ticks(mach_absolute_time()));
			}
			if (nr == 305) // (psynch_cvwait: the mutex's generation, the flags, then the time to wait: seconds, nanoseconds)
				LOG("applehost:   cvwait: %lx, %lx; %ld s %ld ns\n", args[4], args[5], args[6], args[7]);
	}
	{
		// A path that is no address at all (softwareupdated unlinks NULL): XNU answers EFAULT; the emulation reads it
		static const short takes_path[] = { 5, 10, 12, 15, 16, 33, 34, 56, 57, 58, 59, 132, 136, 137, 188, 190, 220, 221, 338, 340, 345, 398, 0 };
		static const short takes_path_second[] = { 463, 464, 466, 469, 470, 472, 473, 475, 476, 0 };
		bool null_path = false;
		for (int i = 0; takes_path[i]; i++)
			if (takes_path[i] == nr && (uint64_t) args[0] < 0x1000)
				null_path = true;
		for (int i = 0; takes_path_second[i]; i++)
			if (takes_path_second[i] == nr && (uint64_t) args[1] < 0x1000)
				null_path = true;
		if (null_path)
		{
			if (verbose)
				LOG("applehost[%d]: bsd %ld with no path: EFAULT\n", trace_pid, nr);
			answer(mc, -14);
			return;
		}
	}
	if (verbose && (nr == 55 || (nr == 520 && (int) args[0] <= 1) || (nr == 336 && args[0] == 7 && (int) args[1] <= 1)))
		LOG("applehost[%d]: bsd %ld (%ld, 0x%lx, 0x%lx): a reboot, or process 1 is ended, from 0x%llx\n", trace_pid, nr, args[0], args[1], args[2], mc->pc - 4);
	if (verbose && nr == 37 && ((int) args[0] <= 1 || (int) args[1] == 15) && (int) args[1] != 0)
		LOG("applehost[%d]: kill(%d, %d) from 0x%llx\n", trace_pid, (int) args[0], (int) args[1], mc->pc - 4);
	if (verbose && (nr == SYS_munmap || nr == 361) && (uint64_t) args[0] >= KERNEL_SIDE)
		LOG("applehost[%d]: bsd %ld frees 0x%lx + 0x%lx (kernel-side addresses)%s\n", trace_pid, nr, args[0], args[1], nr == 361 ? ": a thread ends" : "");
	if (watch_pattern[0])
	{
		// a diagnostic: how often the watched string is in memory, said whenever that changes (checked every few calls)
		static long calls;
		static int last = -2;
		long call = __atomic_add_fetch(&calls, 1, __ATOMIC_RELAXED);
		// was one of the places it was at cut short where it lies (the same start, then an end before its own)?
		size_t whole = strlen(watch_pattern) - (watch_pattern[strlen(watch_pattern) - 1] == '$');
		for (int i = 0; i < watch_found && i < 16; i++)
		{
			// (read where it lies: quick, so that the timing stays what it was; a probe gave an address of live memory)
			const unsigned char* now = (const unsigned char*) watch_at[i];
			if (now && watch_direct && memcmp(now, watch_pattern, whole) != 0)
			{
				LOG("applehost[%d]: watch: 0x%llx changed (call %ld, bsd %ld next; the call before: bsd %ld (%lx, %lx, %lx)): %02x %02x %02x %02x %02x %02x %02x %02x | %02x %02x %02x %02x %02x %02x %02x %02x | %02x %02x %02x %02x %02x %02x %02x %02x\n",
					trace_pid, watch_at[i], call, nr, watch_last[0], watch_last[1], watch_last[2], watch_last[3],
					now[0], now[1], now[2], now[3], now[4], now[5], now[6], now[7], now[8], now[9], now[10], now[11], now[12], now[13], now[14], now[15],
					now[16], now[17], now[18], now[19], now[20], now[21], now[22], now[23]);
				watch_at[i] = 0;
			}
		}
		watch_last[0] = nr;
		watch_last[1] = args[0];
		watch_last[2] = args[1];
		watch_last[3] = args[2];
		if (call % watch_every == 0 || (watch_closely_from && call >= watch_closely_from && call < watch_closely_from + 400))
		{
			int now = find_in_heap(watch_pattern, true);
			watch_found = now;
			if (now != last)
			{
				LOG("applehost[%d]: watch: \"%s\" is %d times in memory at call %ld (bsd %ld next)\n", trace_pid, watch_pattern, now, call, nr);
				find_in_heap(watch_pattern, false);
				last = now;
			}
		}
	}
	if (verbose && (nr == 520 || nr == 521) && args[4])
		LOG("applehost[%d]: %s: %s\n", trace_pid, nr == 521 ? "abort_with_payload" : "terminate_with_payload", (const char*) args[4]);
	if (verbose && !trace_terse && nr == 521)
	{
		// what the aborting code was holding: the memory its callee-saved registers point to (written by Linux
		// itself, which refuses an address that is not memory, where reading it here would fault)
		for (int r = 19; r <= 28; r++)
		{
			LOG("\napplehost:   x%d = 0x%llx:\n", r, mc->x[r]);
			if (mc->x[r] > 0x10000 && mc->x[r] < KERNEL_SIDE * 2)
				linux_syscall(log_fd, (long) mc->x[r], 512, 0, 0, 0, 64 /* write */);
		}
		LOG("\n");
		static char pattern[128];
		int fd = open("/private/var/db/applehost-find", O_RDONLY);
		if (fd >= 0)
		{
			ssize_t n = read(fd, pattern, sizeof(pattern) - 1);
			close(fd);
			while (n > 0 && (pattern[n - 1] == '\n' || pattern[n - 1] == 0))
				n--;
			if (n > 0)
			{
				pattern[n] = 0;
				find_in_heap(pattern, false);
			}
		}
	}
	long ret;
	if (nr == 374 || nr == 375) // kevent_qos, kevent_id: the changes asked for
		note_source_changes((const struct kevent_qos*) args[1], args[2]);
	// (kevent_qos, kevent_id: a copy of the changes is converted, where they fit, not the program's own list: a call
	// that is interrupted is made again with the same list, and a list converted twice is 42 times late)
	uint64_t timer_changes[16 * 9];
	if ((nr == 374 || nr == 375) && args[1] && args[2] > 0)
	{
		if (args[2] <= 16)
		{
			memcpy(timer_changes, (const void*) args[1], (size_t) args[2] * 72);
			args[1] = (long) timer_changes;
		}
		timers_to_nanoseconds((void*) args[1], args[2]);
	}
	// (workq_kernreturn: the changes a workqueue thread hands back as it returns, WQOPS_THREAD_KEVENT_RETURN and
	// WQOPS_THREAD_WORKLOOP_RETURN: libdispatch arms its timers this way)
	if (nr == 368 && (args[0] == 0x40 || args[0] == 0x100))
		timers_to_nanoseconds((void*) args[1], args[2]);
	switch (nr)
	{
	case SYS_madvise:
		if (args[2] >= 5 && access("/private/var/db/applehost-no-madvise", F_OK) == 0)
		{
			ret = 0; // (an experiment: MADV_FREE and the reusable advices left undone)
			break;
		}
		if (args[2] == 7 || args[2] == 8 || args[2] == 11)
		{
			// MADV_FREE_REUSABLE, MADV_FREE_REUSE, MADV_ZERO (Apple's malloc, of memory it has freed and takes again):
			// what comes back reads as zero, which is what malloc counts on for memory it then hands out as cleared.
			// Linux's MADV_DONTNEED does that for private anonymous memory; reuse has nothing left to do.
			uint64_t start = (args[0] + HOST_PAGE - 1) & ~(uint64_t) (HOST_PAGE - 1), end = (args[0] + args[1]) & ~(uint64_t) (HOST_PAGE - 1);
			ret = 0;
			if (args[2] != 8 && end > start && access("/private/var/db/applehost-madvise-as-is", F_OK) != 0)
				linux_syscall((long) start, (long) (end - start), 4 /* MADV_DONTNEED */, 0, 0, 0, 233 /* madvise */);
			else if (args[2] != 8 && end > start)
				ret = bsd(nr, args);
			break;
		}
		// fall through
	case SYS_msync:
	case SYS_munmap:
	case SYS_mprotect:
	{
		// XNU: the pages the range touches, whatever its start (Linux wants an aligned start)
		uint64_t offset = args[0] & (HOST_PAGE - 1);
		args[0] -= offset;
		args[1] += offset;
		ret = bsd(nr, args);
		break;
	}
	case SYS_shared_region_check_np:
		// the cache is mapped, at its own address. (-1 is not an address: dyld says it is done with
		// map_with_linking_np; NULL neither: it gives its shared region up.)
		if (args[0] && args[0] != -1)
			*(uint64_t*) args[0] = cache_base;
		ret = 0;
		break;
	case SYS_objc_bp_assist_cfg_np:
		ret = -78; // ENOSYS: no branch predictor to configure for objc_msgSend
		break;
	case SYS_map_with_linking_np:
		ret = -78; // ENOSYS: dyld then applies an image's fixups itself
		break;
	case SYS_bsdthread_register:
		ret = bsdthread_register(args);
		break;
	case SYS_audit_session_self:
		// A send right to the process's audit session (launchd will not start without one). A session's port is a
		// port of this process's own that stands for it here (see audit sessions below).
		audit_resolve();
		{
			int32_t session;
			memcpy(&session, audit_mine + 36, 4);
			ret = audit_port(session);
		}
		break;
	case 432: // audit_session_port(session, &port): a session's port, by its ID
	{
		uint32_t port = args[1] ? audit_port((int32_t) args[0]) : 0;
		if (port)
		{
			*(uint32_t*) args[1] = port;
			ret = 0;
		}
		else
			ret = -22; // EINVAL
		break;
	}
	case 429: // audit_session_join(port): this process moves into the session the port stands for; its ID
	{
		int32_t session = audit_session_of((uint32_t) args[0]);
		if (session == 0)
		{
			ret = -22;
			break;
		}
		audit_resolve();
		audit_enter(session);
		ret = session;
		break;
	}
	case 126: // setreuid(real, effective)
	case 127: // setregid(real, effective)
	{
		// (sudo and su use them; the emulation has only setuid/seteuid and setgid/setegid.) The effective ID is set;
		// with both the same, both are (setuid/setgid as root set all three). A real ID alone is left as it is.
		uint32_t real = (uint32_t) args[0], effective = (uint32_t) args[1];
		ret = 0;
		if (effective != (uint32_t) -1)
		{
			long one[9] = { effective };
			ret = bsd(real == effective ? (nr == 126 ? 23 /* setuid */ : 181 /* setgid */)
				: (nr == 126 ? 183 /* seteuid */ : 182 /* setegid */), one);
		}
		break;
	}
	case 46: // sigaction(signal, new, old)
		// SIGSYS is how every system call of the program gets here: a handler of the program's own for it (LLVM's
		// tools set one for each signal that ends a program, so clang and swiftc do) must not replace this one, or the
		// next call ends the process ("Bad system call"). It is kept and answered back, and never runs.
		if (args[0] == 12 /* SIGSYS */)
		{
			static struct { uint64_t handler; uint32_t mask, flags; } programs_sigsys;
			const uint64_t* new = (const uint64_t*) args[1]; // (handler, trampoline, mask and flags)
			if (args[2])
				memcpy((void*) args[2], &programs_sigsys, sizeof(programs_sigsys));
			if (new)
			{
				programs_sigsys.handler = new[0];
				memcpy(&programs_sigsys.mask, &new[2], 8);
			}
			ret = 0;
			break;
		}
		if (args[1])
		{
			// ... and no handler runs with SIGSYS blocked (sudo's block every signal, sigfillset): a system call
			// made from inside one would end the process the same way.
			struct { uint64_t handler, trampoline; uint32_t mask, flags; } without;
			memcpy(&without, (const void*) args[1], sizeof(without));
			without.mask &= ~(1u << (12 - 1));
			long changed[9] = { args[0], (long) &without, args[2], args[3], args[4], args[5], args[6], args[7], args[8] };
			ret = bsd(nr, changed);
			break;
		}
		ret = bsd(nr, args);
		break;
	case 244: // posix_spawn(&pid, path, description, arguments, environment)
		// A child that is to start in another audit session (launchd, for what it starts in loginwindow's): the
		// port action that names the session's port. The child is told by a variable of its environment, which its
		// own applehost takes out again before the program sees it.
		// (while one is being started nothing is waited for: its ID is not noted yet)
		__atomic_add_fetch(&launchd_starting, 1, __ATOMIC_ACQUIRE);
		ret = audit_spawn(nr, args);
		if (ret == 0 && args[0])
			note_started(*(const int*) args[0]);
		__atomic_sub_fetch(&launchd_starting, 1, __ATOMIC_RELEASE);
		break;
	case SYS_coalition:
	{
		// launchd puts each service's processes in coalitions (resource accounting groups). There is no accounting
		// here: creating one answers a new ID, the rest succeed.
		static uint64_t next_coalition = 2;
		if (args[0] == 1 /* COALITION_OP_CREATE */ && args[1])
			*(uint64_t*) args[1] = __atomic_fetch_add(&next_coalition, 1, __ATOMIC_RELAXED);
		ret = 0;
		break;
	}
	case 97: // socket
		// A kernel event socket (PF_SYSTEM, SYSPROTO_EVENT: interfaces and addresses that come and go, read by configd,
		// which carries on without its queue and faults when there is none): one on which nothing ever arrives.
		if (args[0] == 32 && args[2] == 1)
		{
			long unix_datagram[9] = { 1, 2, 0 };
			ret = bsd(nr, unix_datagram);
			if (ret >= 0)
				event_sockets[__atomic_fetch_add(&event_socket_count, 1, __ATOMIC_RELAXED) % 8] = (int) ret;
		}
		else
			ret = bsd(nr, args);
		break;
	case 54: // ioctl
		ret = bsd(nr, args);
		if (ret < 0 && (((uint64_t) args[1] >> 8 & 0xff) == 'e' || ((uint64_t) args[1] >> 8 & 0xff) == 's'))
		{
			// its filter and the like (SIOCSKEVFILT, SIOCGKEVID...; the fsevents device's settings): taken
			bool ours = false;
			for (int i = 0; i < 8 && i < event_socket_count; i++)
				if (event_sockets[i] == (int) args[0])
					ours = true;
			if (ours)
				ret = 0;
			// FSEVENTS_CLONE ('s', 1): a descriptor of the watcher's own, written where its argument says
			// (struct fsevent_clone_args: event_list, num_events, event_queue_depth, fd)
			if (ours && ((uint64_t) args[1] >> 8 & 0xff) == 's' && (args[1] & 0xff) == 1 && args[2])
			{
				int32_t* fd_out = *(int32_t**) (args[2] + 16);
				long unix_datagram[9] = { 1, 2, 0 };
				long fd = bsd(97, unix_datagram);
				if (fd >= 0 && fd_out)
				{
					event_sockets[__atomic_fetch_add(&event_socket_count, 1, __ATOMIC_RELAXED) % 8] = (int) fd;
					*fd_out = (int32_t) fd;
				}
				else
					ret = -24; // EMFILE
			}
		}
		break;
	case 5:   // open
	case 398: // open_nocancel
	case 463: // openat
	case 464: // openat_nocancel
	{
		// /dev/fsevents (the kernel's feed of file system changes, which coreservicesd and fseventsd open and stop
		// without): a descriptor on which nothing ever arrives. No changes are reported here yet.
		const char* path = (const char*) (nr == 463 || nr == 464 ? args[1] : args[0]);
		if (path && strcmp(path, "/dev/fsevents") == 0)
		{
			long unix_datagram[9] = { 1, 2, 0 };
			ret = bsd(97, unix_datagram);
			if (ret >= 0)
				event_sockets[__atomic_fetch_add(&event_socket_count, 1, __ATOMIC_RELAXED) % 8] = (int) ret;
		}
		else
			ret = bsd(nr, args);
		break;
	}
	case 347: // getfsstat64(buffer, size, flags)
	{
		// The mount table as a Mac has it: the root first, and without the host's own mounts, which the emulation
		// lists where the container sees them (below /Volumes/SystemRoot: its disks, /proc, /sys, cgroups...).
		// DiskArbitration and CarbonCore take every entry for a volume to describe.
		enum { MOST = 48, ENTRY = 2168 };
		char* all = mmap(NULL, MOST * ENTRY, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
		if (all == MAP_FAILED)
		{
			ret = -12;
			break;
		}
		long all_args[9] = { (long) all, MOST * ENTRY, args[2] };
		long count = bsd(nr, all_args);
		char* out = (char*) args[0];
		long room = out ? args[1] / ENTRY : 0, kept = 0;
		for (int pass = 0; pass < 2 && count > 0; pass++)
			for (long i = 0; i < count; i++)
			{
				char* fs = all + i * ENTRY; // struct statfs64: f_fstypename at 72, f_mntonname at 88, f_mntfromname at 1112
				bool root = strcmp(fs + 88, "/") == 0;
				if (root != (pass == 0) || strncmp(fs + 88, "/Volumes/SystemRoot", 19) == 0)
					continue;
				// (Linux's /proc, which Darling mounts in the container: no volume of a Mac's. fseventsd took it for
				// one, could not make its event log there and never finished starting.)
				if (strcmp(fs + 88, "/proc") == 0)
					continue;
				if (strcmp(fs + 1112, "/dev/overlay") == 0 || strcmp(fs + 1112, "overlay") == 0 || strcmp(fs + 72, "overlay") == 0)
				{
					memset(fs + 1112, 0, 1024);
					strcpy(fs + 1112, "/dev/disk3s1s1");
					memset(fs + 72, 0, 16);
					strcpy(fs + 72, "apfs");
				}
				if (root)
					*(uint32_t*) (fs + 64) |= ROOT_MOUNT_FLAGS;
				if (out && kept < room)
					memcpy(out + kept * ENTRY, fs, ENTRY);
				if (!out || kept < room)
					kept++;
			}
		ret = count < 0 ? count : kept;
		munmap(all, MOST * ENTRY);
		break;
	}
	case 345: // statfs64
	case 346: // fstatfs64
	{
		// What the root is mounted from: the overlay Darling makes it of ("/dev/overlay", an "overlay" file system),
		// which no disk of IOKit's is. As on a Mac: an APFS snapshot, /dev/disk3s1s1 (iokitd publishes that disk);
		// diskarbitrationd then knows the volume, which runningboardd insists on.
		char* entries = (char*) (nr == 347 ? args[0] : args[1]);
		long room = nr == 347 ? args[1] : 2168;
		// (the Preboot volume, which CarbonCore asks about by name and takes for a volume of its own: with the
		// root's device ID it stops the program, "volume for device id already exists". A volume here too, in name.)
		bool preboot = nr == 345 && args[0] && strncmp((const char*) args[0], "/System/Volumes/Preboot", 23) == 0;
		ret = bsd(nr, args);
		if (preboot && ret == 0 && entries)
		{
			memset(entries + 88, 0, 1024);
			strcpy(entries + 88, "/System/Volumes/Preboot");
			memset(entries + 1112, 0, 1024);
			strcpy(entries + 1112, "/dev/disk3s2");
			memset(entries + 72, 0, 16);
			strcpy(entries + 72, "apfs");
			((int32_t*) (entries + 48))[0] += 1; // f_fsid: the device, another one
			break;
		}
		long count = nr == 347 ? (ret > 0 ? ret : 0) : (ret == 0 ? 1 : 0);
		if (verbose && !trace_terse && entries && count)
			LOG("applehost:   statfs: \"%s\" on \"%s\" from \"%s\"\n", entries + 72, entries + 88, entries + 1112);
		for (long i = 0; entries && i < count && (i + 1) * 2168 <= room; i++)
		{
			char* fs = entries + i * 2168; // struct statfs64: f_fstypename at 72, f_mntonname at 88, f_mntfromname at 1112
			if (strcmp(fs + 1112, "/dev/overlay") == 0 || strcmp(fs + 1112, "overlay") == 0 || strcmp(fs + 72, "overlay") == 0)
			{
				memset(fs + 1112, 0, 1024);
				strcpy(fs + 1112, "/dev/disk3s1s1");
				memset(fs + 72, 0, 16);
				strcpy(fs + 72, "apfs");
			}
			if (strcmp(fs + 88, "/") == 0)
				*(uint32_t*) (fs + 64) |= ROOT_MOUNT_FLAGS;
		}
		break;
	}
	case 220: // getattrlist(path, attrlist, buffer, size, options)
	case 228: // fgetattrlist(fd, attrlist, buffer, size, options)
	case 476: // getattrlistat(fd, path, attrlist, buffer, size, options)
	{
		// ATTR_VOL_MOUNTEDDEVICE: "overlay" from the emulation, as in statfs. The device the root is said to be on,
		// /dev/disk3s1s1 (Time Machine's look at a volume, which LaunchServices takes for every bundle it registers,
		// throws on a name that is no device's). The string is a reference in the buffer (offset from the reference,
		// length): the new one is put at the end and the reference pointed at it.
		const uint32_t* asked = (const uint32_t*) args[nr == 476 ? 2 : 1];
		char* buffer = (char*) args[nr == 476 ? 3 : 2];
		size_t room = (size_t) args[nr == 476 ? 4 : 3];
		bool device = asked && (asked[2] & 0x8000);
		ret = bsd(nr, args);
		if (ret == 0 && device && buffer && room >= 4)
		{
			uint32_t total = *(uint32_t*) buffer;
			static const char name[] = "/dev/disk3s1s1";
			for (uint32_t at = 4; at + 8 <= total && total <= room; at += 4)
			{
				int32_t offset = *(int32_t*) (buffer + at);
				uint32_t length = *(uint32_t*) (buffer + at + 4);
				if (length != 8 || offset <= 0 || at + (uint32_t) offset + 8 > total || memcmp(buffer + at + offset, "overlay", 8) != 0)
					continue;
				uint32_t end = (total + 7) & ~7u;
				if (end + sizeof(name) + 1 > room)
					break;
				memset(buffer + total, 0, end - total);
				memcpy(buffer + end, name, sizeof(name));
				*(int32_t*) (buffer + at) = (int32_t) (end - at);
				*(uint32_t*) (buffer + at + 4) = sizeof(name);
				*(uint32_t*) buffer = (end + sizeof(name) + 3) & ~3u;
				break;
			}
		}
		break;
	}
	case 427: // fsgetpath(buffer, size, fsid, object)
		// The file of the dyld cache, which dyld and the log tools find by the file system and object ID that the
		// cache's dynamic data holds (the emulation cannot go from an ID to a path): the cache as Apple ships it,
		// where a Mac has it, if the root has kept it (the log's format strings are read from it), or the baked one.
		ret = bsd(nr, args);
		if (ret < 0 && cache_inode && (uint64_t) args[3] == cache_inode && args[0])
		{
			const char* original = "/System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_arm64e";
			const char* path = access(original, R_OK) == 0 ? original : BAKED "/dyld_shared_cache_arm64e";
			size_t need = strlen(path) + 1;
			if ((size_t) args[1] >= need)
			{
				memcpy((void*) args[0], path, need);
				ret = (long) need;
			}
		}
		break;
	case 92: // fcntl(fd, command, argument)
	case 406: // fcntl_nocancel
		// A file's data protection class, as on a volume that has none to offer: every file is of class D (kept
		// available), and setting a class does nothing. (The emulation refuses both; containermanagerd then
		// answers every program that asks for a container with an error and stops.)
		if (args[1] == 63 /* F_GETPROTECTIONCLASS */)
			ret = 4;
		else if (args[1] == 64 /* F_SETPROTECTIONCLASS */)
			ret = 0;
		else
			ret = bsd(nr, args);
		break;
	case 169: // csops(pid, operation, buffer, size)
	case 170: // csops_audittoken(pid, operation, buffer, size, token)
		// A program's entitlements (operation 7, the property list; 16, its DER form): what its code signature
		// grants it, which the kernel keeps from when it loaded the program. The emulation has none, and servers that
		// ask about their callers turn them away (WindowServer, loginwindow's session: SecTaskCopyValueForEntitlement).
		// Read here from the signature in the program's file.
		if (args[1] == 7 || args[1] == 16)
		{
			static uint8_t blob[0x40000];
			static char taken;
			char path[1024] = "";
			long length = 0;
			while (__atomic_test_and_set(&taken, __ATOMIC_ACQUIRE))
				;
			const uint32_t* token = nr == 170 ? (const uint32_t*) args[4] : NULL;
			if (program_of(args[0] ? (int) args[0] : token && token[5] ? (int) token[5] : (int) getpid(), path, sizeof(path)))
				length = signature_blob(path, args[1] == 7 ? 0xfade7171u : 0xfade7172u, blob, sizeof(blob));
			if (verbose)
				LOG("applehost[%d]: csops %ld of process %ld (%s): %ld bytes of entitlements\n", trace_pid, args[1], args[0], path, length);
			if (length > 0 && args[2])
			{
				if ((uint64_t) args[3] < 8)
					ret = -34; // ERANGE
				else if ((uint64_t) length > (uint64_t) args[3])
				{
					// (too small: a header that says how long, as XNU answers)
					uint8_t header[8] = { 0, 0, 0, 0, (uint8_t) (length >> 24), (uint8_t) (length >> 16), (uint8_t) (length >> 8), (uint8_t) length };
					memcpy((void*) args[2], header, 8);
					ret = -34;
				}
				else
				{
					memcpy((void*) args[2], blob, length);
					ret = 0;
				}
				__atomic_clear(&taken, __ATOMIC_RELEASE);
				break;
			}
			__atomic_clear(&taken, __ATOMIC_RELEASE);
		}
		if (args[1] == 6 && args[2] && (uint64_t) args[3] >= 8)
		{
			// (operation 6, where in its file the running program starts: the arm64e slice of a file of several.
			// Security makes the caller's code object from it: authd, for everyone who connects.)
			const uint32_t* token = nr == 170 ? (const uint32_t*) args[4] : NULL;
			uint64_t offset = program_offset(args[0] ? (int) args[0] : token && token[5] ? (int) token[5] : (int) getpid());
			memcpy((void*) args[2], &offset, 8);
			ret = 0;
			break;
		}
		if (args[1] == 0 && args[2] && (uint64_t) args[3] >= 4)
		{
			// (operation 0, the signature's state: valid, signed, and the system's own, as everything here is)
			ret = bsd(nr, args);
			if (ret == 0)
				*(uint32_t*) args[2] |= 0x24000001u; // CS_VALID | CS_PLATFORM_BINARY | CS_SIGNED
			break;
		}
		if (args[1] == 5 && args[2] && (uint64_t) args[3] >= 20)
		{
			// (operation 5, the code directory's hash: 20 bytes of its SHA-256, or its SHA-1 for an old one)
			static uint8_t directory[0x40000];
			static char held;
			char path[1024] = "";
			const uint32_t* token = nr == 170 ? (const uint32_t*) args[4] : NULL;
			int pid = args[0] ? (int) args[0] : token && token[5] ? (int) token[5] : (int) getpid();
			long length = 0;
			uint8_t hash[32];
			while (__atomic_test_and_set(&held, __ATOMIC_ACQUIRE))
				;
			if (program_of(pid, path, sizeof(path)))
				length = signature_blob(path, 0xfade0c02u, directory, sizeof(directory));
			bool hashed = length >= 44 && (size_t) length <= sizeof(directory);
			if (hashed && directory[37] == 1)
				CC_SHA1(directory, (uint32_t) length, hash);
			else if (hashed)
				CC_SHA256(directory, (uint32_t) length, hash);
			__atomic_clear(&held, __ATOMIC_RELEASE);
			if (hashed)
			{
				memcpy((void*) args[2], hash, 20);
				ret = 0;
			}
			else
				ret = path[0] ? -2 : bsd(nr, args);
			break;
		}
		if (args[1] == 11 || args[1] == 14)
		{
			// (operation 11, the signing identifier, and 14, the team's: strings of the signature's code directory,
			// answered after an 8-byte header that holds the whole length; containermanagerd knows its callers by
			// the first)
			static uint8_t directory[0x40000];
			static char held;
			char path[1024] = "";
			const uint32_t* token = nr == 170 ? (const uint32_t*) args[4] : NULL;
			int pid = args[0] ? (int) args[0] : token && token[5] ? (int) token[5] : (int) getpid();
			long length = 0;
			const char* string = NULL;
			while (__atomic_test_and_set(&held, __ATOMIC_ACQUIRE))
				;
			if (program_of(pid, path, sizeof(path)))
				length = signature_blob(path, 0xfade0c02u, directory, sizeof(directory));
			if (length >= 52 && (size_t) length <= sizeof(directory))
			{
				uint32_t version = big32(directory + 8);
				uint32_t at = args[1] == 11 ? big32(directory + 20) : version >= 0x20200 ? big32(directory + 48) : 0;
				if (at && at < (uint32_t) length && memchr(directory + at, 0, length - at))
					string = (const char*) directory + at;
			}
			if (verbose)
				LOG("applehost[%d]: csops %ld of process %ld (token's %u; %s): %s\n", trace_pid, args[1], args[0], token ? token[5] : 0, path,
					string ? string : "none");
			if (string && args[2])
			{
				uint32_t whole = (uint32_t) strlen(string) + 1 + 8;
				uint8_t header[8] = { 0, 0, 0, 0, (uint8_t) (whole >> 24), (uint8_t) (whole >> 16), (uint8_t) (whole >> 8), (uint8_t) whole };
				if ((uint64_t) args[3] < 8)
					ret = -34; // ERANGE
				else
				{
					memcpy((void*) args[2], header, 8);
					if ((uint64_t) args[3] < whole)
						ret = -34;
					else
					{
						memcpy((char*) args[2] + 8, string, whole - 8);
						ret = 0;
					}
				}
				__atomic_clear(&held, __ATOMIC_RELEASE);
				break;
			}
			__atomic_clear(&held, __ATOMIC_RELEASE);
			if (path[0] && !string)
			{
				ret = -2; // ENOENT: no such string in its signature (or no signature)
				break;
			}
		}
		if (args[1] == 17 && args[2] && (uint64_t) args[3] >= 4)
		{
			// (operation 17, the validation category: who vouched for the signature. 1 is the platform's own, which
			// is all that runs here. secinitd asks it of a sandboxed program that registers with it, and answered
			// "CodeSignatureError" when the call was unknown: WallpaperAgent and every other App Sandbox program
			// then stopped in libsecinit before its main.)
			*(uint32_t*) args[2] = 1;
			ret = 0;
			break;
		}
		ret = bsd(nr, args);
		break;
	case 357: // getaudit_addr(info, length)
		// The audit session of the process (the emulation has none; see audit sessions below)
		if (args[0] && (uint64_t) args[1] >= sizeof(audit_mine))
		{
			audit_resolve();
			memcpy((void*) args[0], audit_mine, sizeof(audit_mine));
			ret = 0;
		}
		else
			ret = -22; // EINVAL
		break;
	case 358: // setaudit_addr(info, length)
		if (args[0] && (uint64_t) args[1] >= sizeof(audit_mine))
		{
			audit_resolve();
			memcpy(audit_mine, (const void*) args[0], sizeof(audit_mine));
			int32_t session;
			memcpy(&session, audit_mine + 36, 4);
			if (session == -1) // AU_ASSIGN_ASID: a new session, this process its first
			{
				session = 100000 + (int32_t) getpid();
				memcpy(audit_mine + 36, &session, 4);
			}
			audit_store(true);
			audit_tell();
			ret = 0;
		}
		else
			ret = -22;
		break;
	case 351: // auditon(command, data, length)
		if (args[0] == 32 /* A_GETSINFO_ADDR: a session's information, by its ID */ && args[1] && (uint64_t) args[2] >= sizeof(audit_mine))
		{
			int32_t session;
			memcpy(&session, (const char*) args[1] + 36, 4);
			char name[32];
			snprintf(name, sizeof(name), "s%d", session);
			uint8_t info[48];
			audit_resolve();
			if (audit_read(name, info))
				memcpy((void*) args[1], info, sizeof(info));
			else if (session == 100000)
			{
				uint8_t first[48] = { 0xff, 0xff, 0xff, 0xff };
				memcpy(first + 36, &session, 4);
				memcpy((void*) args[1], first, sizeof(first));
			}
			else
			{
				ret = -3; // ESRCH: no such session
				break;
			}
			ret = 0;
			break;
		}
		ret = bsd(nr, args);
		break;
	case 454: // system_override
		ret = 0; // launchd, as shutdown begins: system-wide I/O throttling and the like set aside; there is none
		break;
	case 293: // identitysvc
		// opendirectoryd registers as the kernel's resolver of identities (users and groups to UUIDs and SIDs, for
		// file permissions) and its worker waits for a question. No file system here asks one: registering and
		// the cache calls succeed, a worker (opcode bit 1) waits until a signal.
		if (args[0] & 2)
		{
			linux_syscall(0, 0, 0, 0, 0, 0, 73 /* ppoll: nothing to wait for, no timeout */);
			ret = -4; // EINTR
		}
		else
			ret = 0;
		break;
	case SYS_coalition_ledger:
		ret = 0; // limits on a coalition's ledger: none kept
		break;
	case SYS_coalition_info:
		// (flavor, &cid, buffer, &size). Resource usage (1): nothing measured, all zero. The others set something
		// (2 names the coalition, from the buffer: it is the caller's string, not to be written) or ask what is not kept.
		if (args[0] == 1 && args[2] && args[3])
			memset((void*) args[2], 0, *(size_t*) args[3]);
		ret = 0;
		break;
	case SYS_setsid:
		// process 1 is made a session leader before it is started; launchd makes itself one and takes "you are one"
		// for a fatal error
		ret = bsd(nr, args);
		if (ret == -1 /* EPERM */)
		{
			long none[9] = { 0 };
			long pid = bsd(SYS_getpid, none);
			if (pid == 1)
				ret = pid;
		}
		break;
	case SYS___sysctl:
		if (args[0] && args[1] >= 1 && ((const int*) args[0])[0] == SYSCTL_OWN)
		{
			ret = own_sysctl(((const int*) args[0])[1], (void*) args[2], (size_t*) args[3], (const void*) args[4], (size_t) args[5]);
			break;
		}
		if (args[1] == 4 && args[0] && ((const int*) args[0])[0] == 0 && ((const int*) args[0])[1] == 4
			&& ((const int*) args[0])[2] == SYSCTL_OWN)
		{
			// one of ours' kind and format, which the sysctl tool asks for before it prints a value: an int, a
			// 64-bit one or a string, by the value's size
			unsigned index = (unsigned) ((const int*) args[0])[3];
			ret = -2; // ENOENT
			if (index < sizeof(own_sysctls) / sizeof(own_sysctls[0]) && args[2] && args[3] && *(size_t*) args[3] >= 6)
			{
				size_t length = own_sysctls[index].length;
				uint32_t kind = 0x80000000 /* CTLFLAG_RD */ | (length == 4 ? 2 : length == 8 ? 4 : 3);
				memcpy((void*) args[2], &kind, 4);
				((char*) args[2])[4] = length == 4 ? 'I' : length == 8 ? 'Q' : 'A';
				((char*) args[2])[5] = 0;
				*(size_t*) args[3] = 6;
				ret = 0;
			}
			break;
		}
		if (args[1] == 2 && args[0] && ((const int*) args[0])[0] == 0 && ((const int*) args[0])[1] == 3 && args[4])
		{
			// a name's numbers: the emulation's, or (a name it does not have) one of ours
			// (ours first: kern.hv_vmm_present is one the emulation has too, as 0)
			int index = own_sysctl_index((const char*) args[4], (size_t) args[5]);
			if (index < 0)
				ret = bsd(nr, args);
			if (index >= 0 && args[2] && args[3] && *(size_t*) args[3] >= 2 * sizeof(int))
			{
				((int*) args[2])[0] = SYSCTL_OWN;
				((int*) args[2])[1] = index;
				*(size_t*) args[3] = 2 * sizeof(int);
				ret = 0;
			}
			break;
		}
		// kern.hostid, which the emulation does not have: 0, as a Mac's is. libbsm reads it for the host of an
		// audit session's terminal, and loginwindow gives a login up when that fails ("Error calling set terminal").
		if (args[1] == 2 && args[0] && ((const int*) args[0])[0] == 1 && ((const int*) args[0])[1] == 11)
		{
			size_t* length = (size_t*) args[3];
			if (args[2] && length && *length >= 4)
				memset((void*) args[2], 0, 4);
			if (length)
				*length = 4;
			ret = 0;
			break;
		}
		// kern.osversion: the build of the root's own system (the emulation names the one Darling was made for)
		if (os_build[0] && args[1] == 2 && args[0] && ((const int*) args[0])[0] == 1 && ((const int*) args[0])[1] == 65)
		{
			size_t need = strlen(os_build) + 1;
			size_t* length = (size_t*) args[3];
			if (args[2] && length && *length >= need)
				memcpy((void*) args[2], os_build, need);
			if (length)
				*length = need;
			ret = 0;
		}
		else
		{
			ret = bsd(nr, args);
			if (ret < 0 && verbose && args[0] && args[1] >= 2 && ((const int*) args[0])[0] != 0)
				LOG("applehost[%d]: sysctl { %d, %d, %d } (%ld numbers) = %ld\n", trace_pid, ((const int*) args[0])[0],
					((const int*) args[0])[1], args[1] >= 3 ? ((const int*) args[0])[2] : 0, args[1], ret);
		}
		break;
	case SYS_dup2:
		// onto itself: the descriptor, if it is one (Linux has only dup3, which refuses that)
		if (args[0] == args[1])
			ret = linux_syscall(args[0], 1 /* F_GETFD */, 0, 0, 0, 0, LINUX_NR_fcntl) >= 0 ? args[0] : -9 /* EBADF */;
		else
			ret = bsd(nr, args);
		break;
	case SYS_crossarch_trap:
		ret = -78; // ENOSYS: not a translated process
		break;
	case 236: // setxattr
	case 237: // fsetxattr
		// A code signature kept in extended attributes (com.apple.cs.CodeDirectory and the like, on a signed file
		// that is no Mach-O: some kilobytes) is more than ext4 keeps for one file (a block, 4 KB, for all of a
		// file's attributes: ENOSPC). APFS has no such limit, and cpio, unpacking Swift's toolchain package for
		// Bazel, takes the refusal for "Failed to restore metadata" and fails the whole archive. Nothing here
		// checks such a signature: said to be kept, and not kept.
		ret = bsd(nr, args);
		if (ret == -28 /* ENOSPC */ && args[1] && strncmp((const char*) args[1], "com.apple.cs.", 13) == 0)
			ret = 0;
		break;
	case 501: // necp_open
		ret = necp_open_here();
		break;
	case 502: // necp_client_action
		ret = necp_client_action_here((int) args[0], (uint32_t) args[1], (uint8_t*) args[2], (size_t) args[3], (uint8_t*) args[4], (size_t) args[5]);
		break;
	case SYS_proc_info:
		if (args[0] == PROC_INFO_CALL_SET_DYLD_IMAGES)
			ret = 0; // dyld tells the kernel where its image list is (for debuggers and crash reports): nothing keeps it here
		else if (args[0] == 2 && args[2] == 30 && args[4] && args[5] >= 4)
		{
			// PROC_PIDPLATFORMINFO: the platform a process was built for. macOS (1), as everything here.
			*(uint32_t*) args[4] = 1;
			ret = 4;
		}
		else if (args[0] == 2 && args[2] == 18 && args[4] && args[5] >= 192)
		{
			// PROC_PIDT_BSDINFOWITHUNIQID: proc_bsdinfo (136 bytes) and proc_uniqidentifierinfo (56), from the two
			// flavors the emulation has
			memset((void*) args[4], 0, 192);
			long info[9] = { 2, args[1], 3, 0, args[4], 136 };
			ret = bsd(nr, info);
			if (ret >= 0)
			{
				long unique[9] = { 2, args[1], 17, 0, args[4] + 136, 56 };
				if (bsd(nr, unique) < 0)
				{
					// uuid (16 bytes), then the process's and its parent's unique IDs: their pids here
					const uint32_t* b = (const uint32_t*) args[4];
					uint64_t* u = (uint64_t*) (args[4] + 136 + 16);
					u[0] = b[3]; // pbi_pid
					u[1] = b[4]; // pbi_ppid
				}
				program_uuid((int) args[1], (uint8_t*) (args[4] + 136));
				*(uint32_t*) args[4] |= 0x10; // PROC_FLAG_LP64: every program here is 64-bit (`log` reads %ld values by it)
				ret = 192;
			}
		}
		else
		{
			ret = bsd(nr, args);
			// PROC_PIDUNIQIDENTIFIERINFO: the UUID is that of the program's arm64e part, the one that runs
			if (args[0] == 2 && args[2] == 17 && ret >= 16 && args[4])
				program_uuid((int) args[1], (uint8_t*) args[4]);
			if (args[0] == 2 && args[2] == 3 && ret >= 4 && args[4])
				*(uint32_t*) args[4] |= 0x10; // PROC_PIDTBSDINFO: its flags, likewise
			if (args[0] == 2 && args[2] == 13 && ret >= 36 && args[4])
				*(uint32_t*) (args[4] + 32) |= 0x10; // PROC_PIDT_SHORTBSDINFO: its flags are after the name
		}
		break;
	case SYS___mac_syscall:
		// AMFI's answer to dyld: what this process may do with DYLD_ variables and the like. Everything: there is
		// no code signing policy here.
		if (args[0] && strcmp((const char*) args[0], "AMFI") == 0 && args[1] == AMFI_CHECK_DYLD_POLICY_SELF && args[2])
		{
			uint64_t* out = ((uint64_t**) args[2])[1];
			if (out)
				*out = 0x3ff;
			ret = 0;
		}
		else if (args[0] && strcmp((const char*) args[0], "AMFI") == 0 && args[1] == 0x66 && args[2])
		{
			// amfi_launch_constraint_matches_process: does a process (its audit token) meet a launch constraint?
			// It does: no signing policy here. (What is asked holds, at +0x30, where the reason for a "no" goes:
			// zero. containermanagerd asks before it lets a program have a group's container; airportd would not
			// start without the one for its logs.)
			uint32_t* reason = *(uint32_t**) ((char*) args[2] + 0x30);
			if (reason)
				*reason = 0;
			ret = 0;
		}
		else if (args[0] && strcmp((const char*) args[0], "Quarantine") == 0 && args[1] == 0xb4 && args[2])
		{
			// responsibility_get_pid_responsible_for_pid: which process answers for a process (the application an
			// XPC service or a tool belongs to; TCC asks). What is asked: the process, where the answer goes, where
			// its unique ID goes. Here each answers for itself. (The emulation said yes and wrote nothing: process 0.)
			uint64_t** asked = (uint64_t**) args[2];
			uint64_t pid = (uint64_t) asked[0];
			if (asked[1])
				*asked[1] = pid;
			if (asked[2])
				*asked[2] = pid;
			if (asked[3] && asked[4])
			{
				// (... and its program's path: the room's address, then the buffer's)
				char path[1024];
				uint64_t need = program_of((int) pid, path, sizeof(path)) ? strlen(path) + 1 : 0;
				if (need && *asked[3] >= need)
					memcpy(asked[4], path, need);
				*asked[3] = need;
			}
			ret = 0;
		}
		else if (args[0] && strcmp((const char*) args[0], "Quarantine") == 0 && args[1] == 0xb6 && args[2])
		{
			// ... and the same with who that is (responsibility_get_attribution_for_audittoken): twenty-five words,
			// the process and its version, then where each thing goes, strings as a length's address (the room
			// there, then what was written) and the buffer's: the program's path (+0x18, +0x20), its signing
			// identifier (+0x30, +0x38), its team's (+0x40, +0x48), its entitlements (+0x60, +0x68), its audit
			// token (+0x80), its process and version (+0x88, +0x90), its unique ID (+0x98), its signature's flags
			// (+0xa0), where its code starts in its file (+0xa8), whether it is the system's (+0xc0).
			uint64_t* asked = (uint64_t*) args[2];
			int pid = (int) asked[0];
			static char path[1024];
			static uint8_t directory[0x40000];
			static char held;
			while (__atomic_test_and_set(&held, __ATOMIC_ACQUIRE))
				;
			const char* identifier = "";
			path[0] = 0;
			if (program_of(pid, path, sizeof(path)))
			{
				long length = signature_blob(path, 0xfade0c02u, directory, sizeof(directory));
				if (length >= 52 && (size_t) length <= sizeof(directory))
				{
					uint32_t at = big32(directory + 20);
					if (at && at < (uint32_t) length && memchr(directory + at, 0, length - at))
						identifier = (const char*) directory + at;
				}
			}
			struct { int length_at, buffer_at; const char* string; } strings[] = { { 0x18, 0x20, path }, { 0x30, 0x38, identifier }, { 0x40, 0x48, "" } };
			for (unsigned i = 0; i < 3; i++)
			{
				uint64_t* length = (uint64_t*) asked[strings[i].length_at / 8];
				char* buffer = (char*) asked[strings[i].buffer_at / 8];
				uint64_t need = strings[i].string[0] ? strlen(strings[i].string) + 1 : 0;
				if (length && buffer && need && *length >= need)
					memcpy(buffer, strings[i].string, need);
				if (length)
					*length = need;
			}
			if (asked[0x60 / 8])
				*(uint64_t*) asked[0x60 / 8] = 0; // (no entitlements said here: csops answers those)
			// (its audit token, at +0x10 for the call that asks for the token alone, and at +0x80)
			for (int at = 0x10; at <= 0x80; at += 0x70)
				if (asked[at / 8])
				{
					uint32_t token[8] = { 0xffffffffu, 0, 0, 0, 0, (uint32_t) pid, 0, (uint32_t) asked[1] };
					memcpy((void*) asked[at / 8], token, sizeof(token));
				}
			if (asked[0x88 / 8])
				*(uint32_t*) asked[0x88 / 8] = (uint32_t) pid;
			if (asked[0x90 / 8])
				*(uint32_t*) asked[0x90 / 8] = (uint32_t) asked[1];
			if (asked[0x98 / 8])
				*(uint64_t*) asked[0x98 / 8] = (uint64_t) pid;
			if (asked[0xa0 / 8])
				*(uint32_t*) asked[0xa0 / 8] = 0x24000001; // (valid, signed, the system's own: as csops says)
			if (asked[0xa8 / 8])
				*(uint64_t*) asked[0xa8 / 8] = program_offset(pid);
			if (asked[0xb0 / 8])
				*(uint64_t*) asked[0xb0 / 8] = 0;
			if (asked[0xc0 / 8])
				*(uint8_t*) asked[0xc0 / 8] = 1;
			__atomic_clear(&held, __ATOMIC_RELEASE);
			if (verbose)
				LOG("applehost[%d]: who answers for process %d: itself, %s (%s)\n", trace_pid, pid, path, identifier);
			ret = 0;
		}
		else if (args[0] && strcmp((const char*) args[0], "AMFI") == 0 && args[1] == 0x5f && args[2])
		{
			// amfi_interface_cdhash_in_trustcache: is a program (the hash of its code directory) one of the
			// system's own? What is asked: the hash, its length, then where the answer goes. Yes: everything in
			// this root is Apple's system. (containermanagerd otherwise calls its callers' signatures invalid.)
			*(uint64_t*) ((char*) args[2] + 0x10) = 1;
			ret = 0;
		}
		else
		{
			ret = bsd(nr, args);
			// the sandbox: none here. A program that applies its profile (and stops if it cannot) is told it has.
			// (not its call 4, a process's container: "it has one, with no path" is what success with nothing written
			// says to dirhelper, which then answers no directory at all, and WindowServer ends for want of one)
			// (Darling answers some of the policy's calls itself, with 0 and nothing written: those come here too)
			if ((ret == -45 /* ENOTSUP */ || ret == 0) && args[0] && strcmp((const char*) args[0], "Sandbox") == 0 && args[1] != 4)
			{
				ret = 0;
				// (its calls 0 and 1 apply a profile to this process; call 2 asks whether a process may do something,
				// 0 for yes, and with no operation named, whether the process (the second word) is in a sandbox at all,
				// 1 for yes.
				// libxpc ends an XPC service whose bundle asks for a sandbox and that is not in one after applying
				// it ("XPC service requested sandbox, but is not sandboxed!"): the wallpaper's and the widgets'
				// extensions. So a process that applied a profile says it is in one.)
				static bool applied;
				const uint64_t* check = (const uint64_t*) args[2];
				if (args[1] == 0 || args[1] == 1)
					applied = true;
				else if (args[1] == 2 && check && check[0] && !check[2] && applied && (check[1] == 0 || (pid_t) check[1] == getpid()))
					*(uint64_t*) check[0] = 1; // (the answer goes where the first word points; the call itself returns 0)
				// (its call 5 issues an extension: a token, a string that lets another process past its sandbox for
				// one path or service. What is asked: the class, the type, the path or name, flags, then the buffer
				// (0x3ff0 bytes, not cleared) for the token. With no sandbox a token opens nothing and needs to
				// prove nothing, but it must be there: secinitd sends a program the token of its container, and
				// libsecinit stops a program whose reply has none. Written in the kernel's form, the hash zero.)
				const uint64_t* asked = (const uint64_t*) args[2];
				if (args[1] == 5 && asked && asked[4])
				{
					const char* class = asked[0] ? (const char*) asked[0] : "";
					const char* what = asked[1] != 3 && asked[2] ? (const char*) asked[2] : "";
					snprintf((char*) asked[4], 0x3ff0,
						"%064d;00;00000000;00000000;00000000;%016zx;%s;01;01000004;0000000000000002;01;%s",
						0, strlen(class), class, what);
				}
			}
			// Quarantine (the policy behind downloaded files' flags): not a policy that Darling has; nothing is
			// quarantined here, and cfprefsd ends when asking fails.
			if (ret == -103 /* ENOPOLICY */ && args[0] && strcmp((const char*) args[0], "Quarantine") == 0)
				ret = 0;
			if (verbose && ret < 0 && args[0])
				LOG("applehost[%d]: policy \"%.24s\" call %ld = %ld\n", trace_pid, (const char*) args[0], args[1], ret);
		}
		break;
	case 55: // reboot(how, message): who asks for the system's end is said in the last words
	{
		char program[160] = "?";
		long fd = linux_syscall(-100, (long) "/proc/self/cmdline", 0, 0, 0, 0, 56 /* openat */);
		long n = fd >= 0 ? linux_syscall(fd, (long) program, sizeof(program) - 1, 0, 0, 0, 63 /* read */) : 0;
		if (fd >= 0)
			linux_syscall(fd, 0, 0, 0, 0, 0, 57 /* close */);
		for (long i = 0; i + 1 < n; i++)
			if (!program[i])
				program[i] = ' ';
		program[n > 0 ? n : 1] = 0;
		last_words("process %ld (%s) calls reboot(0x%lx), from 0x%llx\n", linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */), program, args[0],
			(unsigned long long) (mc->x[30] & 0x0000ffffffffffffull));
		ret = bsd(nr, args);
		break;
	}
	case 37: // kill(pid, signal, posix)
		// (who ends the system: a SIGTERM or SIGKILL for process 1, for the caller's whole group or for everyone, said
		// in the last words. launchd takes a SIGTERM for "System shutdown initiated by kernel" and shuts down.)
		if ((args[1] == 15 || args[1] == 9) && args[0] <= 1)
		{
			char program[160] = "?";
			long fd = linux_syscall(-100, (long) "/proc/self/cmdline", 0, 0, 0, 0, 56 /* openat */);
			long n = fd >= 0 ? linux_syscall(fd, (long) program, sizeof(program) - 1, 0, 0, 0, 63 /* read */) : 0;
			if (fd >= 0)
				linux_syscall(fd, 0, 0, 0, 0, 0, 57 /* close */);
			for (long i = 0; i + 1 < n; i++)
				if (!program[i])
					program[i] = ' ';
			program[n > 0 ? n : 1] = 0;
			last_words("process %ld (parent %ld, group %ld; %s) sends signal %ld to %ld, from 0x%llx\n", linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */),
				linux_syscall(0, 0, 0, 0, 0, 0, 173 /* getppid */), linux_syscall(0, 0, 0, 0, 0, 0, 155 /* getpgid */), program, args[1], args[0],
				(unsigned long long) (mc->x[30] & 0x0000ffffffffffffull));
		}
		// launchd ends what is left of a job by its process group, which it reads when the job's process is gone;
		// for one that has just crashed (netbiosd, some boots) the group read is 0, and `kill(0, SIGTERM)` is
		// launchd's own group: itself and every daemon it started. "System shutdown initiated by kernel - launchd
		// got a SIGTERM", six seconds into one boot in thirty. There is no group 0 to end: no such process.
		if (process_one && args[0] == 0)
		{
			ret = -3; // ESRCH
			break;
		}
		ret = bsd(nr, args);
		break;
	case SYS_pipe:
	{
		// XNU answers both descriptors in registers
		int fds[2] = { -1, -1 };
		args[0] = (long) fds;
		ret = bsd(nr, args);
		if (ret >= 0)
		{
			ret = fds[0];
			mc->x[1] = fds[1];
		}
		break;
	}
	case SYS_fork:
	case SYS_vfork:
		ret = bsd(nr, args);
		if (ret == 0)
		{
			// the child: its one thread has a new Linux ID, and XNU says "child" in x1
			long tid = linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid);
			struct thread_entry* child = thread_entry(tid, true);
			child->native_tp = t->native_tp;
			child->apple_tsd = t->apple_tsd;
			child->kernel_tsd = t->kernel_tsd;
			mc->x[1] = 1;
		}
		else if (ret > 0)
			mc->x[1] = 0;
		break;
	case 116: // gettimeofday(time, zone, the mach time of that moment)
		// XNU says both clocks at once, and libdispatch's timer thread takes this mach time for "now" when it
		// wakes: in the program's ticks (see apple_ticks). In nanoseconds every timer on the uptime and the
		// continuous clock looked long overdue and ran at once.
		ret = bsd(nr, args);
		if (ret >= 0 && args[2])
			*(uint64_t*) args[2] = apple_ticks(mach_absolute_time());
		break;
	default:
		// (Process 1's stderr used to be pointed at the trace around the calls a thread waits in, to catch what the
		// emulation says before it gives up. A workqueue thread that ends in such a call never came back to close
		// the descriptor it had saved: one leaked a thread, and launchd died of it at some sixteen thousand.)
		if (nr == 305 && verbose && (args[6] || args[7]))
		{
			// (how long a condition wait with a time took, beside the time it was given)
			uint64_t before = mach_absolute_time();
			ret = bsd(nr, args);
			LOG("applehost:   cvwait of %ld s %ld ns took %llu ns\n", args[6], args[7], (unsigned long long) (mach_absolute_time() - before));
			break;
		}
		ret = bsd(nr, args);
		break;
	}
	if (verbose && !trace_terse && nr == 92 && args[1] == 50 && ret == 0 && args[2])
		LOG("applehost:   F_GETPATH(%ld) = \"%s\"\n", args[0], (const char*) args[2]);
	if (verbose && !trace_terse && nr == 441 && args[0])
		LOG("applehost:   guarded_open_np \"%s\" (flags 0x%lx)\n", (const char*) args[0], args[3]);
	if (nr == 197 && (args[2] & 5) == 5 && !(args[2] & 2) && (int) args[4] >= 0 && ret > 0 && args[1] >= 0x1000
		&& *(const uint32_t*) ret == MH_MAGIC_64)
	{
		// An image outside the cache that Apple's dyld maps (a bundle, a framework of an application): its
		// instructions get the rewrites the cache's got when it was baked, as the program's own did when it was
		// loaded. (Metal's plugin for the GPU reads its thread's data through the register Linux leaves zero.)
		const struct mach_header_64* image = (const struct mach_header_64*) ret;
		const struct load_command* lc = (const struct load_command*) (image + 1);
		for (uint32_t i = 0; i < image->ncmds && (uint64_t) ((const char*) lc - (const char*) image) + sizeof(struct segment_command_64) <= (uint64_t) args[1]; i++,
			lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
		{
			const struct segment_command_64* seg = (const struct segment_command_64*) lc;
			if (lc->cmd != LC_SEGMENT_64 || strcmp(seg->segname, "__TEXT") != 0)
				continue;
			if (seg->vmsize <= (uint64_t) args[1])
				patch_image_text(image, (uint64_t) ret - seg->vmaddr);
			break;
		}
	}
	if (verbose && !trace_terse && (nr == 220 || nr == 228 || nr == 476) && args[nr == 476 ? 2 : 1])
	{
		// getattrlist, fgetattrlist, getattrlistat: what was asked (common, volume, directory, file, fork) and how
		// the answer starts
		const uint32_t* asked = (const uint32_t*) args[nr == 476 ? 2 : 1];
		const uint32_t* got = (const uint32_t*) args[nr == 476 ? 3 : 2];
		LOG("applehost:   getattrlist: common 0x%x volume 0x%x dir 0x%x file 0x%x fork 0x%x, options 0x%lx = %ld: %x %x %x %x %x %x %x %x\n", asked[1], asked[2],
			asked[3], asked[4], asked[5], args[nr == 476 ? 5 : 4], ret, ret == 0 && got ? got[0] : 0, ret == 0 && got ? got[1] : 0, ret == 0 && got ? got[2] : 0,
			ret == 0 && got ? got[3] : 0, ret == 0 && got ? got[4] : 0, ret == 0 && got ? got[5] : 0, ret == 0 && got ? got[6] : 0, ret == 0 && got ? got[7] : 0);		if (ret == 0 && got && asked[2] && args[nr == 476 ? 4 : 3] >= 96)
			LOG("applehost:   getattrlist: room %ld; %x %x %x %x %x %x %x %x %x %x %x %x %x %x %x %x\n", args[nr == 476 ? 4 : 3], got[8], got[9], got[10], got[11],
				got[12], got[13], got[14], got[15], got[16], got[17], got[18], got[19], got[20], got[21], got[22], got[23]);
	}
	if ((nr == 374 || nr == 375) && ret > 0 && args[3])
	{
		// (... and out of what the call itself answers)
		struct kevent_qos* out = (struct kevent_qos*) args[3];
		long kept = 0;
		for (long i = 0; i < ret; i++)
		{
			if (!(out[i].flags & 0x4000 /* EV_ERROR */) && source_deleted(&out[i]))
				continue;
			if (kept != i)
				out[kept] = out[i];
			kept++;
		}
		ret = kept;
	}
	if (verbose && !trace_terse && (nr == 374 || nr == 375))
	{
		// kevent_qos / kevent_id: what was registered and what came back (an EV_ERROR's data is its errno)
		const struct kevent_qos* in = (const struct kevent_qos*) args[1];
		const struct kevent_qos* out = (const struct kevent_qos*) args[3];
		for (long i = 0; in && i < args[2] && i < 8; i++)
			LOG("applehost:   kevent in: ident 0x%llx filter %d flags 0x%x fflags 0x%x data %lld\n", in[i].ident, in[i].filter, in[i].flags, in[i].fflags, in[i].data);
		for (long i = 0; out && i < ret && i < 8; i++)
			LOG("applehost:   kevent out: ident 0x%llx filter %d flags 0x%x fflags 0x%x data %lld\n", out[i].ident, out[i].filter, out[i].flags, out[i].fflags, out[i].data);
	}
	if (verbose && !trace_terse)
		LOG("applehost: bsd %ld = %ld\n", nr, ret);
	else if (trace_terse && ret < 0 && ret >= -4095 && ret != -2 && ret != -35 && ret != -4 && ret != -60 && ret != -93 && ret != -62)
		LOG("applehost[%d]: bsd %ld = %ld\n", trace_pid, nr, ret); // an error other than the everyday ones
	if ((nr == SYS_ulock_wait || nr == SYS_ulock_wake || nr == SYS_ulock_wait2) && (args[0] & ULF_NO_ERRNO))
	{
		// XNU's answer to these with ULF_NO_ERRNO: the error, negative, as the call's value (no carry)
		mc->x[0] = ret;
		mc->pstate &= ~PSTATE_C;
		return;
	}
	// (a process launchd made by fork is launchd's to wait for, like one it spawned)
	if (process_one && (nr == 2 || nr == 66))
	{
		if (ret > 0 && linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */) == 1)
			note_started(ret);
		__atomic_sub_fetch(&launchd_starting, 1, __ATOMIC_RELEASE);
	}
	answer(mc, ret);
}

static void backtrace_of_call(long nr, const struct linux_mcontext* mc);

static void sigsys(int sig, void* info, void* uc)
{
	struct linux_mcontext* mc = MCONTEXT(uc);
	long tid = linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid);
	struct thread_entry* t = thread_entry(tid, false);
	if (!t)
	{
		// A process forked inside the emulation (posix_spawn's child, between its fork and its exec) has one thread,
		// with a new Linux ID, and is not told here as fork's child is. It makes no call of Apple's code as a rule;
		// when it does (a signal's handler run there, a callback), it is the thread that forked: the one whose TSD
		// the thread register still holds. Ended instead, as an unknown thread, a job launchd had just started was
		// gone with status 1 before it began, and one boot in some twenty went down with it.
		uint64_t tp = get_tp();
		for (unsigned i = 0; i < THREADS && !t; i++)
		{
			if (threads[i].tid && threads[i].apple_tsd == tp && tp)
			{
				struct thread_entry* child = thread_entry(tid, true);
				if (child)
				{
					child->native_tp = threads[i].native_tp;
					child->apple_tsd = threads[i].apple_tsd;
					child->kernel_tsd = threads[i].kernel_tsd;
					t = child;
					static int said;
					if (__atomic_fetch_add(&said, 1, __ATOMIC_RELAXED) < 4)
						last_words("process %ld: call %d from a forked child's thread (Linux thread %ld, pc 0x%llx): taken for the thread that forked\n",
							linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */), (int) mc->x[16], tid, (unsigned long long) mc->pc);
				}
			}
		}
	}
	if (!t)
	{
		// And a thread of the kernel side's own (Darling's libpthread: its helpers, which no hook adopts) now and then
		// makes a call through Apple's library, whose `close` or `write` its code was bound to: fseventsd's and the
		// display daemon's did within seconds of some boots, one in twenty-five, and ended as unknown threads their
		// processes went and the boot with them. Such a thread has one thread register for both sides: its call is
		// served with that, nothing switched.
		struct thread_entry* own = thread_entry(tid, true);
		if (own)
		{
			own->native_tp = own->apple_tsd = get_tp();
			own->kernel_tsd = NULL;
			own->wq_self = own->wq_stack = 0;
			t = own;
			static int said_own;
			if (__atomic_fetch_add(&said_own, 1, __ATOMIC_RELAXED) < 2)
				last_words("process %ld: call %d from a thread of the kernel side's own (Linux thread %ld, pc 0x%llx, lr 0x%llx): served as it is\n",
					linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */), (int) mc->x[16], tid, (unsigned long long) mc->pc,
					(unsigned long long) (mc->x[30] & 0x0000ffffffffffffull));
		}
	}
	if (!t)
	{
		LOG("applehost: a system call from a thread applehost does not know (Linux thread %ld)\n", tid);
		{
			// (which program, whose child, how many threads the table knows, what the thread register holds)
			char program[160] = "?";
			long fd = linux_syscall(-100, (long) "/proc/self/cmdline", 0, 0, 0, 0, 56 /* openat */);
			long n = fd >= 0 ? linux_syscall(fd, (long) program, sizeof(program) - 1, 0, 0, 0, 63 /* read */) : 0;
			if (fd >= 0)
				linux_syscall(fd, 0, 0, 0, 0, 0, 57 /* close */);
			for (long i = 0; i + 1 < n; i++)
				if (!program[i])
					program[i] = ' ';
			program[n > 0 ? n : 1] = 0;
			int known = 0;
			for (unsigned i = 0; i < THREADS; i++)
				known += threads[i].tid != 0;
			last_words("process %ld (parent %ld; %s): a system call (%d) from a thread applehost does not know (Linux thread %ld; %d known; thread register 0x%llx), pc 0x%llx lr 0x%llx: the process is ended\n",
				linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */), linux_syscall(0, 0, 0, 0, 0, 0, 173 /* getppid */), program, (int) mc->x[16], tid, known,
				(unsigned long long) get_tp(), (unsigned long long) mc->pc, (unsigned long long) (mc->x[30] & 0x0000ffffffffffffull));
		}
		linux_syscall(1, 0, 0, 0, 0, 0, 94); // exit_group
	}
	set_tp(t->native_tp);
	// (Not for a thread's last call, bsdthread_terminate: a joinable thread wakes its joiner just before it, and the
	// joiner, which on a Mac is then held until the thread is gone, here is not and may already have unmapped the
	// thread's pthread_t, its TSD with it. Read then, clang died of signal 11 with nothing said, one compile in a few
	// hundred when several ran side by side: its compiler thread, joined by the main one.)
	if ((int) mc->x[16] != 361)
		mirror_tsd(t);
	if (verbose && !trace_terse)
	{
		backtrace_of_call((int) mc->x[16], mc);
		t->in_call = mc;
	}
	int probe = -1;
	for (int i = 0; i < 4; i++)
		if (probe_addresses[i] && mc->pc - 4 == probe_addresses[i])
			probe = i;
	if (probe >= 0)
	{
		uint32_t probe_instruction = probe_instructions[probe];
		LOG("applehost[%d]: probe at 0x%llx:\n", trace_pid, probe_addresses[probe]);
		LOG("applehost:   x0 %llx %llx %llx %llx %llx %llx %llx %llx\n", mc->x[0], mc->x[1], mc->x[2], mc->x[3], mc->x[4], mc->x[5], mc->x[6], mc->x[7]);
		long mem = linux_syscall(-100, (long) "/proc/self/mem", 0, 0, 0, 0, 56);
		for (int r = 0; r <= 28; r++)
		{
			char text[81];
			long n = mem >= 0 ? linux_syscall(mem, (long) text, 80, (long) mc->x[r], 0, 0, 67) : -1;
			if (n < 8)
				continue;
			text[80] = 0;
			int printable = 0;
			while (printable < 80 && text[printable] >= 32 && text[printable] < 127)
				printable++;
			if (printable >= 4 && text[printable] == 0)
				LOG("applehost[%d]: probe: x%d -> \"%s\"\n", trace_pid, r, text);
		}
		for (int i = 0; i < probe_field_count && mem >= 0; i++)
		{
			uint64_t pointer = 0;
			char text[81] = { 0 };
			long n = linux_syscall(mem, (long) &pointer, 8, (long) (mc->x[probe_fields[i].reg] + probe_fields[i].off1), 0, 0, 67);
			if (n == 8 && probe_fields[i].off2 >= 0)
				n = linux_syscall(mem, (long) &pointer, 8, (long) (pointer + probe_fields[i].off2), 0, 0, 67);
			if (n == 8 && pointer)
				linux_syscall(mem, (long) text, 80, (long) pointer, 0, 0, 67);
			LOG("applehost[%d]: probe: [x%d + 0x%lx]%s = 0x%llx \"%s\"\n", trace_pid, probe_fields[i].reg, probe_fields[i].off1,
				probe_fields[i].off2 >= 0 ? " ->" : "", pointer, text);
			// (the watched string, found by the probe: watched at this address from here on, call by call)
			size_t whole = strlen(watch_pattern) - (watch_pattern[0] && watch_pattern[strlen(watch_pattern) - 1] == '$');
			if (whole && strlen(text) == whole && memcmp(text, watch_pattern, whole) == 0)
			{
				watch_at[0] = pointer;
				watch_found = 1;
				watch_direct = true;
			}
		}
		if (mem >= 0)
			linux_syscall(mem, 0, 0, 0, 0, 0, 57);
		// the instruction that was there: mov xD, xS
		mc->x[probe_instruction & 31] = mc->x[(probe_instruction >> 16) & 31];
		linux_syscall(0, 0, (long) ((char*) uc + UC_SIGMASK), 8, 0, 0, LINUX_NR_rt_sigprocmask);
		*(unsigned long*) ((char*) uc + UC_SIGMASK) &= ~(1ul << (LINUX_SIGSYS - 1));
		set_tp(t->apple_tsd);
		return;
	}
	int nr = (int) mc->x[16];
	if ((uint32_t) nr == PLATFORM_SYSCALL)
	{
		switch (mc->x[3])
		{
		case 0: // sys_icache_invalidate(start, length)
			__builtin___clear_cache((char*) mc->x[0], (char*) mc->x[0] + mc->x[1]);
			mc->x[0] = 0;
			break;
		case 1: // sys_dcache_flush
			mc->x[0] = 0;
			break;
		case 2: // thread_set_cthread_self: Apple's side of the thread only
			t->apple_tsd = mc->x[0];
			mc->x[0] = 0;
			break;
		case 3: // thread_get_cthread_self
			mc->x[0] = t->apple_tsd;
			break;
		default:
			LOG("applehost: platform system call %llu is not known\n", mc->x[3]);
			mc->x[0] = -1;
		}
	}
	else if (nr == MACH_ARM_TRAP_ABSTIME || nr == MACH_ARM_TRAP_CONTTIME)
	{
		mc->x[0] = apple_ticks(nr == MACH_ARM_TRAP_ABSTIME ? mach_absolute_time() : mach_continuous_time());
		if (verbose && !trace_terse)
			LOG("applehost: clock trap %d = %llu (called from %llx)\n", nr, mc->x[0], mc->x[30] & 0x7fffffffffull);
	}
	else if (nr < 0)
	{
		long args[9];
		memcpy(args, &mc->x[0], 9 * sizeof(long));
		if (verbose && !trace_terse)
			LOG("applehost: mach %d (%lx, %lx, %lx, %lx)\n", -nr, args[0], args[1], args[2], args[3]);
		// semaphore_timedwait_trap, semaphore_timedwait_signal_trap: the time is two 32-bit numbers, in registers whose
		// upper halves hold what the caller left there (Apple's libdispatch: the other half of its mach_timespec_t).
		// Taken as 64 bits, the wait is over at once ("timed out"), and whatever waits with a timeout spins.
		// mach_port_construct: MPO_TG_BLOCK_TRACKING (0x200: a thread group is told when the port's receiver blocks;
		// WindowServer's session ports ask for it) is not an option of darlingserver's XNU, which refuses the whole
		// call for it. There are no thread groups here: left out.
		uint64_t construct_options[4];
		if (-nr == 24 && args[1] && (((const uint32_t*) args[1])[0] & 0x200))
		{
			memcpy(construct_options, (const void*) args[1], sizeof(construct_options));
			((uint32_t*) construct_options)[0] &= ~0x200u;
			args[1] = (long) construct_options;
		}
		if (-nr == 38)
		{
			args[1] = (uint32_t) args[1];
			args[2] = (uint32_t) args[2];
		}
		if (-nr == 39)
		{
			args[2] = (uint32_t) args[2];
			args[3] = (uint32_t) args[3];
		}
		// mach time from the program, in its ticks (see apple_ticks): mach_wait_until's deadline, mk_timer_arm's
		// and mk_timer_arm_leeway's times
		if (-nr == 90)
			args[0] = (long) apple_nanoseconds((uint64_t) args[0]);
		if (-nr == 93)
			args[1] = (long) apple_nanoseconds((uint64_t) args[1]);
		if (-nr == 95)
		{
			args[2] = (long) apple_nanoseconds((uint64_t) args[2]);
			args[3] = (long) apple_nanoseconds((uint64_t) args[3]);
		}
		if (verbose && !trace_terse && -nr == 24 && args[1])
			LOG("applehost: mach_port_construct: options 0x%x, limit %u, more 0x%llx\n", ((const uint32_t*) args[1])[0], ((const uint32_t*) args[1])[1],
				((const uint64_t*) args[1])[1]);
		if (verbose && -nr == MACH_TRAP_vm_deallocate && (uint64_t) args[1] >= KERNEL_SIDE)
			LOG("applehost[%d]: vm_deallocate frees 0x%lx + 0x%lx (kernel-side addresses)\n", trace_pid, args[1], args[2]);
		if (-nr == MACH_TRAP_vm_deallocate || -nr == MACH_TRAP_vm_protect)
		{
			// XNU takes any range and acts on the pages it touches (Apple's malloc trims its regions by unaligned
			// amounts); the emulation wants whole pages
			uint64_t start = args[1] & ~(HOST_PAGE - 1), end = (args[1] + args[2] + HOST_PAGE - 1) & ~(HOST_PAGE - 1);
			args[1] = start;
			args[2] = end - start;
		}
		if (-nr == MACH_TRAP_vm_allocate && (args[3] & VM_FLAGS_ANYWHERE) && args[1])
			mc->x[0] = low_map((uint64_t*) args[1], args[2], 0, 3);
		else if (-nr == MACH_TRAP_vm_map && (args[4] & VM_FLAGS_ANYWHERE) && args[1])
			mc->x[0] = low_map((uint64_t*) args[1], args[2], args[3], (int) args[5]);
		else if (-nr == MACH_TRAP_mach_msg2)
			mc->x[0] = mach_msg2(args);
		else if (-nr == MACH_TRAP_iokit_user_client)
			mc->x[0] = user_client_trap(args);
		else if (-nr == 89 && args[0])
		{
			// mach_timebase_info: a tick is 125/3 ns
			((uint32_t*) args[0])[0] = 125;
			((uint32_t*) args[0])[1] = 3;
			mc->x[0] = 0;
		}
		else if (-nr == 48 || -nr == 49 || (-nr >= 51 && -nr <= 53))
			mc->x[0] = 0; // macx_swapon, macx_swapoff, macx_triggers, backing store: launchd turns swap on at boot; there is none to turn
		else
		{
			mc->x[0] = mach(-nr, args);
			if (-nr == MACH_TRAP_task_self)
				task_self_name = (uint32_t) mc->x[0];
			// (mk_timer_cancel says when the timer would have gone off: in ticks)
			if (-nr == 94 && mc->x[0] == 0 && args[1])
				*(uint64_t*) args[1] = apple_ticks(*(uint64_t*) args[1]);
		}
		if (verbose && !trace_terse)
			LOG("applehost: mach %d = %llx\n", -nr, mc->x[0]);
	}
	else
		unix_syscall(mc, t);
	// the signal mask the call left (sigprocmask and the like change it) is the one to return with, not the one
	// saved at the trap
	linux_syscall(0, 0, (long) ((char*) uc + UC_SIGMASK), 8, 0, 0, LINUX_NR_rt_sigprocmask);
	// (never with SIGSYS blocked, whatever the call left: the next system call would kill the process)
	*(unsigned long*) ((char*) uc + UC_SIGMASK) &= ~(1ul << (LINUX_SIGSYS - 1));
	t->in_call = NULL;
	set_tp(t->apple_tsd);
}

// A fault in Apple's code, said before Darling's own handling of it (APPLEHOST_VERBOSE): where, and how it got there
static struct linux_sigaction previous_fault[32];

// who makes a call: <root>/private/var/db/applehost-backtrace holds its number (a Mach trap's negative); the first
// few times a process with the full trace makes it, the return addresses up its stack are said
static long backtrace_call;
static int backtraces_left = -1;
static uint64_t dump_at;
static long watch_selector = -1;

static void backtrace_of_call(long nr, const struct linux_mcontext* mc)
{
	if (backtraces_left < 0)
	{
		backtraces_left = 0;
		char text[32] = "";
		int fd = open("/private/var/db/applehost-backtrace", O_RDONLY);
		if (fd >= 0)
		{
			long n = read(fd, text, sizeof(text) - 1);
			close(fd);
			text[n > 0 ? n : 0] = 0;
			backtrace_call = atol(text);
			backtraces_left = backtrace_call ? 6 : 0;
			// (a second number: that many of them instead of six)
			const char* more = strchr(text, ' ');
			if (backtrace_call && more && atol(more + 1) > 0)
				backtraces_left = (int) atol(more + 1);
			// "dump <seconds>": that long after the process started, every thread that is in a call, once
			if (strncmp(text, "dump ", 5) == 0)
				dump_at = mach_absolute_time() + (uint64_t) atol(text + 5) * 1000000000ull;
			// "selector <number>": the callers of every IOConnectCallMethod with that selector
			if (strncmp(text, "selector ", 9) == 0)
				watch_selector = atol(text + 9);
		}
	}
	if (dump_at && mach_absolute_time() > dump_at)
	{
		dump_at = 0;
		for (unsigned i = 0; i < THREADS; i++)
		{
			const struct linux_mcontext* other = threads[i].in_call;
			if (!threads[i].tid || !other || other == mc)
				continue;
			// (a thread that ended inside its last call left its entry behind, and its stack is gone)
			if (linux_syscall(linux_syscall(0, 0, 0, 0, 0, 0, 172 /* getpid */), threads[i].tid, 0, 0, 0, 0, 131 /* tgkill */) != 0)
				continue;
			LOG("applehost: thread %ld is in call %d from 0x%llx (%llx, %llx, %llx), lr 0x%llx\n", threads[i].tid, (int) other->x[16], other->pc - 4,
				other->x[0], other->x[1], other->x[2], other->x[30] & 0x0000ffffffffffffull);
			uint64_t fp = other->x[29];
			for (int n = 0; n < 16 && fp > 0x1000 && !(fp & 7); n++)
			{
				const uint64_t* frame = (const uint64_t*) fp;
				LOG("applehost:   from 0x%llx\n", frame[1] & 0x0000ffffffffffffull);
				if (frame[0] <= fp)
					break;
				fp = frame[0];
			}
		}
	}
	bool selected = false;
	if (watch_selector >= 0 && nr == -47 && mc->x[0] && !(mc->x[1] & MACH64_MSG_VECTOR) && (uint32_t) (mc->x[4] >> 32) == 2865)
		selected = ((const uint32_t*) mc->x[0])[8] == (uint32_t) watch_selector;
	if (!selected && (!backtraces_left || nr != backtrace_call))
		return;
	if (!selected)
		backtraces_left--;
	LOG("applehost: call %ld from 0x%llx, lr 0x%llx\n", nr, mc->pc - 4, mc->x[30] & 0x0000ffffffffffffull);
	uint64_t fp = mc->x[29];
	for (int i = 0; i < 24 && fp > 0x1000 && !(fp & 7); i++)
	{
		const uint64_t* frame = (const uint64_t*) fp;
		LOG("applehost:   from 0x%llx\n", frame[1] & 0x0000ffffffffffffull);
		if (frame[0] <= fp)
			break;
		fp = frame[0];
	}
}

// Which file an address of code is mapped from, and where in it: Linux's own record (/proc/self/maps), for the
// libraries that are in no dyld cache (a program's own, Xcode's). "<path> + <file offset>" is what a disassembler
// of the file wants; nothing is said for the cache and for anonymous memory.
static void report_mapping(const char* what, uint64_t address)
{
	static char buffer[8192];
	long fd = linux_syscall(-100, (long) "/proc/self/maps", 0, 0, 0, 0, 56 /* openat */);
	if (fd < 0)
		return;
	size_t have = 0;
	for (;;)
	{
		long n = linux_syscall(fd, (long) buffer + have, sizeof(buffer) - 1 - have, 0, 0, 0, 63 /* read */);
		if (n <= 0)
			break;
		have += n;
		buffer[have] = 0;
		char* line = buffer;
		for (char* end; (end = strchr(line, '\n')); line = end + 1)
		{
			*end = 0;
			char* rest;
			uint64_t from = strtoull(line, &rest, 16);
			uint64_t to = *rest == '-' ? strtoull(rest + 1, &rest, 16) : 0;
			if (address < from || address >= to)
				continue;
			while (*rest == ' ')
				rest++;
			while (*rest && *rest != ' ')
				rest++; // (the permissions)
			uint64_t offset = strtoull(rest, &rest, 16);
			const char* path = strchr(rest, '/');
			if (path)
				LOG("applehost:   %s 0x%llx is %s + 0x%llx\n", what, address, path, address - from + offset);
			linux_syscall(fd, 0, 0, 0, 0, 0, LINUX_NR_close);
			return;
		}
		have = strlen(line);
		memmove(buffer, line, have);
	}
	linux_syscall(fd, 0, 0, 0, 0, 0, LINUX_NR_close);
}

static void report_fault(int sig, void* uc, bool apple)
{
	struct linux_mcontext* mc = MCONTEXT(uc);
	LOG("applehost[%d]: signal %d at pc 0x%llx (address 0x%llx), lr 0x%llx sp 0x%llx, %s code\n", trace_pid, sig, mc->pc, mc->fault_address,
		mc->x[30], mc->sp, apple ? "Apple's" : "Darling's");
	for (int i = 0; i < 30; i += 5)
		LOG("applehost:   x%d %llx %llx %llx %llx %llx\n", i, mc->x[i], mc->x[i + 1], mc->x[i + 2], mc->x[i + 3], mc->x[i + 4]);
	report_mapping("pc", mc->pc);
	uint64_t fp = mc->x[29];
	for (int i = 0; i < 24 && fp > 0x1000 && !(fp & 7); i++)
	{
		const uint64_t* frame = (const uint64_t*) fp;
		LOG("applehost:   from 0x%llx\n", frame[1] & 0x0000ffffffffffffull);
		if (i < 8)
			report_mapping("that", frame[1] & 0x0000ffffffffffffull);
		if (frame[0] <= fp)
			break;
		fp = frame[0];
	}
	// <root>/private/var/db/applehost-fault-words holds an address: the pointer there, the words it points to, and
	// the words each of those points to (read through /proc/self/mem: any of them may be no address at all)
	{
		char text[32] = "";
		int fd = open("/private/var/db/applehost-fault-words", O_RDONLY);
		long n = fd >= 0 ? read(fd, text, sizeof(text) - 1) : 0;
		if (fd >= 0)
			close(fd);
		text[n > 0 ? n : 0] = 0;
		uint64_t at = strtoull(text, NULL, 16), pointer = 0, words[8], more[8];
		if (text[0] == 'x')
		{
			// ("x21": the 48 words that a register of the fault points to)
			int n = atoi(text + 1);
			uint64_t from = n >= 0 && n < 31 ? mc->x[n] : 0, block[48];
			long self = linux_syscall(-100, (long) "/proc/self/mem", 0, 0, 0, 0, 56 /* openat */);
			if (self >= 0 && linux_syscall(self, (long) block, sizeof(block), (long) from, 0, 0, 67 /* pread64 */) == sizeof(block))
				for (int i = 0; i < 48; i += 6)
					LOG("applehost:   x%d + 0x%x: %llx %llx %llx %llx %llx %llx\n", n, i * 8, block[i], block[i + 1], block[i + 2], block[i + 3], block[i + 4], block[i + 5]);
			else
				LOG("applehost:   x%d (0x%llx) points to nothing readable\n", n, from);
			if (self >= 0)
				linux_syscall(self, 0, 0, 0, 0, 0, 57 /* close */);
			at = 0;
		}
		long mem = at ? linux_syscall(-100, (long) "/proc/self/mem", 0, 0, 0, 0, 56 /* openat */) : -1;
		if (mem >= 0 && linux_syscall(mem, (long) &pointer, 8, (long) at, 0, 0, 67 /* pread64 */) == 8)
		{
			LOG("applehost:   [0x%llx] = 0x%llx\n", at, pointer);
			long got = linux_syscall(mem, (long) words, sizeof(words), (long) pointer, 0, 0, 67);
			if (got != sizeof(words))
				LOG("applehost:     (not readable: %ld)\n", got);
			if (got == sizeof(words))
			{
				LOG("applehost:     -> %llx %llx %llx %llx %llx %llx %llx %llx\n", words[0], words[1], words[2], words[3], words[4], words[5], words[6], words[7]);
				for (int i = 0; i < 8; i++)
					if (words[i] > 0x10000 && linux_syscall(mem, (long) more, sizeof(more), (long) words[i], 0, 0, 67) == sizeof(more))
						LOG("applehost:     [%d] -> %llx %llx %llx %llx %llx %llx %llx %llx\n", i, more[0], more[1], more[2], more[3], more[4], more[5], more[6], more[7]);
			}
		}
		if (mem >= 0)
			linux_syscall(mem, 0, 0, 0, 0, 0, 57 /* close */);
	}
	// what the code was saying: the strings of the cache that its registers and stack point to
	for (int i = 0; i < 31 + 160; i++)
	{
		uint64_t v = i < 31 ? mc->x[i] : ((const uint64_t*) mc->sp)[i - 31];
		if (v < cache_base || v >= cache_base + cache_size)
			continue;
		const unsigned char* text = (const unsigned char*) v;
		int n = 0;
		while (n < 200 && (text[n] == '\n' || text[n] == '\t' || (text[n] >= 32 && text[n] < 127)))
			n++;
		if (n >= 8 && text[n] == 0)
			LOG("applehost:   \"%s\"\n", (const char*) text);
	}
}

static void fault(int sig, void* info, void* uc)
{
	uint64_t tp = get_tp();
	struct thread_entry* t = thread_entry(linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid), false);
	bool apple = t && tp != t->native_tp;
	if (apple)
		set_tp(t->native_tp);
	report_fault(sig, uc, apple);
	if (verbose && !apple)
	{
		extern void* sys_thread_get_tsd_base(void) __attribute__((weak));
		LOG("applehost:   this thread: Linux %ld, %s; kernel TSD 0x%llx, Apple TSD 0x%llx, workqueue self 0x%llx, TSD base now 0x%llx, offsets 0x%llx (Darling) 0x%llx (Apple)\n",
			linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid), t ? "known" : "not known", t ? (uint64_t) t->kernel_tsd : 0, t ? t->apple_tsd : 0,
			t ? t->wq_self : 0, sys_thread_get_tsd_base ? (uint64_t) sys_thread_get_tsd_base() : 0, darling_tsd_offset, apple_tsd_offset);
	}
	// Darling's handler next: the instruction faults again once this one is no longer in the way
	linux_syscall(sig, (long) &previous_fault[sig], 0, 8, 0, 0, LINUX_NR_rt_sigaction);
	if (apple)
		set_tp(tp);
}

static void report_faults(void)
{
	static const int signals[] = { 4, 7, 11, 5, 8 }; // Linux's SIGILL, SIGBUS, SIGSEGV, SIGTRAP, SIGFPE
	for (unsigned i = 0; i < sizeof(signals) / sizeof(signals[0]); i++)
	{
		// (on the thread's alternate stack, where it has one: a fault for want of stack is reported too)
		struct linux_sigaction sa = { .handler = fault, .flags = LINUX_SA_SIGINFO | 0x08000000 /* SA_ONSTACK */ };
		linux_syscall(signals[i], (long) &sa, (long) &previous_fault[signals[i]], 8, 0, 0, LINUX_NR_rt_sigaction);
	}
}

// The thread register around Darling's signal handlers and the program's own (patch-signals.py)

static void* signal_enter(int sig, void* info, void* uc)
{
	uint64_t tp = get_tp();
	struct thread_entry* t = thread_entry(linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid), false);
	bool apple = t && tp != t->native_tp;
	if (apple)
		set_tp(t->native_tp);
	// (tracing: a fault, said here too: the program's own handlers, set through the emulation, replaced fault())
	if (verbose && uc && (sig == 4 || sig == 5 || sig == 7 || sig == 8 || sig == 11))
		report_fault(sig, uc, apple);
	return apple ? (void*) tp : NULL; // NULL: it interrupted the emulation itself
}

static void signal_exit(void* token)
{
	if (token)
		set_tp((uint64_t) token);
}

static void* app_handler_enter(void)
{
	uint64_t tp = get_tp();
	struct thread_entry* t = thread_entry(linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid), false);
	if (!t || tp != t->native_tp)
		return NULL;
	set_tp(t->apple_tsd);
	return (void*) tp;
}

static void app_handler_exit(void* token)
{
	if (token)
		set_tp((uint64_t) token);
}

static bool trap_system_calls(void)
{
	// SA_NODEFER: the handler runs with the thread's own mask (an exec from inside it must not leave SIGSYS blocked
	// in the new program, whose first system call would then kill it). And unblocked now, for a program started so.
	struct linux_sigaction sa = { .handler = sigsys, .flags = LINUX_SA_SIGINFO | LINUX_SA_NODEFER };
	unsigned long sigsys_bit = 1ul << (LINUX_SIGSYS - 1);
	linux_syscall(1 /* SIG_UNBLOCK */, (long) &sigsys_bit, 0, 8, 0, 0, LINUX_NR_rt_sigprocmask);
	long r = linux_syscall(LINUX_SIGSYS, (long) &sa, 0, 8, 0, 0, LINUX_NR_rt_sigaction);
	if (r != 0)
	{
		LOG("applehost: cannot handle SIGSYS: %ld\n", r);
		return false;
	}
	// by the upper half of the caller's address: the kernel side's code may call Linux, everything else is Apple's
	static struct sock_filter filter[] = {
		{ 0x20, 0, 0, 12 },                              // A = instruction_pointer >> 32
		{ 0x35, 2, 0, (uint32_t) (KERNEL_SIDE >> 32) },  // A >= 2^46 >> 32 ? allow
		{ 0x15, 1, 0, DARLING_DYLD_GB4 },                // A == Darling's dyld ? allow
		{ 0x06, 0, 0, SECCOMP_RET_TRAP },
		{ 0x06, 0, 0, SECCOMP_RET_ALLOW },
	};
	struct sock_fprog prog = { .len = sizeof(filter) / sizeof(filter[0]), .filter = filter };
	// one filter serves a process and all it execs (filters are inherited and never leave): only a process that has
	// none installs it
	if (linux_syscall(21 /* PR_GET_SECCOMP */, 0, 0, 0, 0, 0, LINUX_NR_prctl) == LINUX_SECCOMP_MODE_FILTER)
		return true;
	r = linux_syscall(LINUX_PR_SET_SECCOMP, LINUX_SECCOMP_MODE_FILTER, (long) &prog, 0, 0, 0, LINUX_NR_prctl);
	if (r != 0)
	{
		// not root in its user namespace: a filter then needs no_new_privs
		linux_syscall(LINUX_PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0, 0, LINUX_NR_prctl);
		r = linux_syscall(LINUX_PR_SET_SECCOMP, LINUX_SECCOMP_MODE_FILTER, (long) &prog, 0, 0, 0, LINUX_NR_prctl);
	}
	if (r != 0)
	{
		LOG("applehost: cannot install the system call filter: %ld\n", r);
		return false;
	}
	return true;
}

// ---------------------------------------------------------------------------------------------------------------------
// Code outside the cache: the same rewrites dscbake makes

static void patch_words(uint32_t* words, uint64_t count)
{
	for (uint64_t i = 0; i < count; i++)
	{
		uint32_t w = words[i];
		if ((w & ~0x1fu) == 0xd53bd060) // mrs xN, tpidrro_el0 -> mrs xN, tpidr_el0
			words[i] = 0xd53bd040 | (w & 0x1f);
		else if ((w & ~0x1fu) == 0xd53bd040) // mrs xN, tpidr_el0 (the CPU number) -> mov xN, #0
			words[i] = 0xd2800000 | (w & 0x1f);
	}
}

// the sections of instructions of a mapped image; writable_text: its __TEXT is still writable (else made so, and back)
static void patch_image(const struct mach_header_64* mh, uint64_t slide, bool writable_text)
{
	const struct load_command* lc = (const struct load_command*) (mh + 1);
	for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
	{
		if (lc->cmd != LC_SEGMENT_64)
			continue;
		const struct segment_command_64* seg = (const struct segment_command_64*) lc;
		const struct section_64* sect = (const struct section_64*) (seg + 1);
		for (uint32_t j = 0; j < seg->nsects; j++, sect++)
		{
			if (!(sect->flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS)) || sect->size == 0)
				continue;
			uint64_t start = sect->addr + slide;
			uint64_t page = start & ~0x3fffULL, end = (start + sect->size + 0x3fff) & ~0x3fffULL;
			if (!writable_text && mprotect((void*) page, end - page, PROT_READ | PROT_WRITE) != 0)
			{
				LOG("applehost: cannot make %.16s writable\n", sect->sectname);
				continue;
			}
			patch_words((uint32_t*) start, sect->size / 4);
			if (!writable_text)
				mprotect((void*) page, end - page, PROT_READ | PROT_EXEC);
		}
	}
}

// (only the segment of instructions, for an image dyld has just mapped: its other segments are not there yet)
static void patch_image_text(const struct mach_header_64* mh, uint64_t slide)
{
	const struct load_command* lc = (const struct load_command*) (mh + 1);
	for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
	{
		const struct segment_command_64* seg = (const struct segment_command_64*) lc;
		if (lc->cmd != LC_SEGMENT_64 || strcmp(seg->segname, "__TEXT") != 0)
			continue;
		const struct section_64* sect = (const struct section_64*) (seg + 1);
		for (uint32_t j = 0; j < seg->nsects; j++, sect++)
		{
			if (!(sect->flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS)) || sect->size == 0)
				continue;
			uint64_t start = sect->addr + slide;
			// (the host's pages, 4K: the image's segments end on those, and the next one is not mapped yet)
			uint64_t page = start & ~(HOST_PAGE - 1), end = (start + sect->size + HOST_PAGE - 1) & ~(HOST_PAGE - 1);
			if (mprotect((void*) page, end - page, PROT_READ | PROT_WRITE) != 0)
			{
				LOG("applehost: cannot make %.16s writable\n", sect->sectname);
				continue;
			}
			patch_words((uint32_t*) start, sect->size / 4);
			mprotect((void*) page, end - page, PROT_READ | PROT_EXEC);
		}
		break;
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Audit sessions. XNU keeps each process's (struct auditinfo_addr: the audit user, a mask, the terminal, the
// session's ID at +36, flags at +40); a child has its parent's, and a process makes a new one with setaudit_addr
// and AU_ASSIGN_ASID (loginwindow, for the session at its screen). LaunchServices keeps its sessions by that ID and
// stops when two are the same; with no session at all (ID 0) it stops the program that asks. The emulation keeps
// none, so they are files here, one per process that is not in the first session (100000, launchd's and what it
// starts), by process ID in /private/var/db/applehost-audit (emptied by process 1 when it starts), and one per
// session ("s" and its ID). A process takes its own file if there is one (it set a session and then replaced its
// program), else its parent's, else the first session.
#define AUDIT_DIR "/private/var/db/applehost-audit"
static bool audit_known;

static bool audit_read(const char* name, uint8_t* info)
{
	char path[96];
	snprintf(path, sizeof(path), AUDIT_DIR "/%s", name);
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		return false;
	bool whole = read(fd, info, 48) == 48;
	close(fd);
	return whole;
}

static void audit_write(const char* name, const uint8_t* info)
{
	char path[96];
	snprintf(path, sizeof(path), AUDIT_DIR "/%s", name);
	int fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0644);
	if (fd < 0)
	{
		mkdir(AUDIT_DIR, 0755);
		fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0644);
	}
	if (fd < 0)
		return;
	write(fd, info, 48);
	close(fd);
}

// The session's ID into the task's audit token, which darlingserver keeps and stamps on what the task sends
// (task_set_info with a flavor of this project's: macos/install.sh). Servers know their callers' sessions by it.
static void audit_tell(void)
{
	if (!kernel)
		return;
	long none[9] = { 0 };
	uint32_t task = (uint32_t) mach(MACH_TRAP_task_self, none);
	uint32_t reply_port = (uint32_t) mach(26 /* mach_reply_port */, none);
	// (the session, then the audit user: RunningBoard picks the launchd domain an application starts in by the
	// asking process's audit user, and loginwindow's, which is none, is what names the login window's domain)
	uint32_t message[24] = { 0x1513, 48, task, reply_port, 0, 3406 /* task_set_info */, 0, 1, 0x41554454, 2 };
	memcpy(&message[10], audit_mine + 36, 4);
	memcpy(&message[11], audit_mine, 4);
	long send[9] = { (long) message, 3, 48, sizeof(message), reply_port, 0, 0, 0, 0 };
	long r = mach(MACH_TRAP_mach_msg_overwrite, send);
	if (verbose && (r != 0 || message[8] != 0))
		LOG("applehost[%d]: the audit session was not taken: 0x%lx, 0x%x\n", trace_pid, r, message[8]);
	long drop[9] = { task, reply_port, 1 /* the receive right */, -1 };
	mach(19 /* mach_port_mod_refs */, drop);
}

static void audit_store(bool session_too)
{
	char name[32];
	snprintf(name, sizeof(name), "%d", (int) getpid());
	audit_write(name, audit_mine);
	if (session_too)
	{
		int32_t session;
		memcpy(&session, audit_mine + 36, 4);
		snprintf(name, sizeof(name), "s%d", session);
		audit_write(name, audit_mine);
	}
}

static void audit_resolve(void)
{
	static int resolved_for;
	int pid = (int) getpid();
	if (audit_known && resolved_for == pid)
		return;
	char name[32];
	snprintf(name, sizeof(name), "%d", pid);
	if (audit_known && resolved_for != pid)
	{
		// (a fork's child: what its parent had is in its memory; in a file too, for the children it will have)
		int32_t session;
		memcpy(&session, audit_mine + 36, 4);
		if (session != 100000)
			audit_write(name, audit_mine);
	}
	else if (!audit_read(name, audit_mine))
	{
		snprintf(name, sizeof(name), "%d", (int) getppid());
		if (audit_read(name, audit_mine))
			audit_store(false);
		else
		{
			int32_t first = 100000;
			memset(audit_mine, 0, sizeof(audit_mine));
			memset(audit_mine, 0xff, 4); // no audit user
			memcpy(audit_mine + 36, &first, 4);
		}
	}
	resolved_for = pid;
	audit_known = true;
	audit_tell();
}

// A session's port: XNU has one port for a session, which launchd asks for by the session's ID
// (audit_session_port), hands to posix_spawn for a child that is to start in the session, and which a process joins
// a session by (audit_session_join). Here a port of the asking process's own stands for the session, in that
// process only: enough for those three, each of which happens within one process.
static struct { uint32_t port; int32_t session; } audit_ports[64];

static uint32_t audit_port(int32_t session)
{
	for (unsigned i = 0; i < sizeof(audit_ports) / sizeof(audit_ports[0]); i++)
		if (audit_ports[i].port && audit_ports[i].session == session)
		{
			// (each asking gets a send right of its own, as from the kernel)
			long more[9] = { task_self_name, audit_ports[i].port, 0 /* MACH_PORT_RIGHT_SEND */, 1 };
			mach(19 /* mach_port_mod_refs */, more);
			return audit_ports[i].port;
		}
	long none[9] = { 0 };
	uint32_t task = task_self_name ? task_self_name : (uint32_t) mach(MACH_TRAP_task_self, none);
	uint32_t name = 0;
	long allocate[9] = { task, 1 /* MACH_PORT_RIGHT_RECEIVE */, (long) &name };
	if (mach(16 /* mach_port_allocate */, allocate) != 0 || !name)
		return 0;
	long insert[9] = { task, name, name, 20 /* MACH_MSG_TYPE_MAKE_SEND */ };
	mach(21 /* mach_port_insert_right */, insert);
	for (unsigned i = 0; i < sizeof(audit_ports) / sizeof(audit_ports[0]); i++)
		if (!audit_ports[i].port)
		{
			audit_ports[i].port = name;
			audit_ports[i].session = session;
			break;
		}
	return name;
}

static int32_t audit_session_of(uint32_t port)
{
	for (unsigned i = 0; port && i < sizeof(audit_ports) / sizeof(audit_ports[0]); i++)
		if (audit_ports[i].port == port)
			return audit_ports[i].session;
	return 0;
}

// This process is in a session from now on (what the session's first process set, if it is on record)
static void audit_enter(int32_t session)
{
	char name[32];
	snprintf(name, sizeof(name), "s%d", session);
	if (!audit_read(name, audit_mine))
	{
		memset(audit_mine, 0, sizeof(audit_mine));
		memset(audit_mine, 0xff, 4);
	}
	memcpy(audit_mine + 36, &session, 4);
	audit_known = true;
	audit_store(false);
	audit_tell();
}

#define AUDIT_VARIABLE "APPLEHOST_AUDIT_SESSION="
static int32_t audit_inherited; // (from the environment, when this program was started into a session)

static long audit_spawn(long nr, long* args)
{
	// the description's port actions: a count at +4, then 24 bytes each, of which one word is the port
	const uint64_t* description = (const uint64_t*) args[2];
	int32_t session = 0;
	if (description && description[4] >= 8 && description[5])
	{
		const int32_t* actions = (const int32_t*) description[5];
		int count = actions[1];
		for (int i = 0; i < count && i < 16 && !session; i++)
			for (int k = 0; k < 6 && !session; k++)
				session = audit_session_of((uint32_t) actions[2 + 6 * i + k]);
	}
	const char* const* environment = (const char* const*) args[4];
	if (verbose && !trace_terse)
	{
		const char* const* arguments = (const char* const*) args[3];
		LOG("applehost[%d]: posix_spawn \"%s\" (\"%s\"), flags 0x%x, %d bytes of port actions, session %d\n", trace_pid,
			(const char*) args[1], arguments && arguments[0] && arguments[1] ? arguments[1] : "",
			description && description[0] >= 2 && description[1] ? *(const uint16_t*) description[1] : 0,
			description ? (int) description[4] : 0, session);
		// the description's (size, pointer) pairs: attributes, file actions, port actions, then the newer ones
		for (int i = 0; description && i < 12; i++)
			if (description[2 * i] || description[2 * i + 1])
				LOG("applehost[%d]:   description %d: %llu bytes at 0x%llx\n", trace_pid, i,
					(unsigned long long) description[2 * i], (unsigned long long) description[2 * i + 1]);
		if (description && description[0] && description[1])
		{
			const uint32_t* words = (const uint32_t*) description[1];
			for (uint64_t i = 0; i + 8 <= description[0] / 4 && i < 96; i += 8)
				LOG("applehost[%d]:   attributes +%llu: %x %x %x %x %x %x %x %x\n", trace_pid, (unsigned long long) i * 4,
					words[i], words[i + 1], words[i + 2], words[i + 3], words[i + 4], words[i + 5], words[i + 6], words[i + 7]);
		}
		if (description && description[2] >= 8 && description[3])
		{
			// file actions: allocated and used counts, then 1040 bytes each (type, descriptor, then a path or more)
			const int32_t* actions = (const int32_t*) description[3];
			LOG("applehost[%d]:   %d file actions in %llu bytes\n", trace_pid, actions[1], (unsigned long long) description[2]);
			for (int i = 0; i < actions[1] && i < 16; i++)
			{
				const int32_t* action = (const int32_t*) ((const char*) actions + 8 + (size_t) i * 1040);
				LOG("applehost[%d]:   file action: type %d descriptor %d: %x %x %x \"%.80s\"\n", trace_pid, action[0], action[1],
					action[2], action[3], action[4], (const char*) (action + 4));
			}
		}
	}
	if (!session || !environment)
		return bsd(nr, args);
	const char* with[1024];
	char variable[48];
	int n = 0;
	for (; environment[n] && n < 1022; n++)
		with[n] = environment[n];
	if (environment[n])
		return bsd(nr, args);
	snprintf(variable, sizeof(variable), AUDIT_VARIABLE "%d", session);
	with[n] = variable;
	with[n + 1] = NULL;
	long changed[9] = { args[0], args[1], args[2], args[3], (long) with, args[5], args[6], args[7], args[8] };
	return bsd(nr, changed);
}

// (when a program starts: process 1 empties the directory; every other finds its session)
static void audit_start(void)
{
	if (getpid() != 1)
	{
		if (audit_inherited)
			audit_enter(audit_inherited);
		else
			audit_resolve();
		return;
	}
	DIR* directory = opendir(AUDIT_DIR);
	if (!directory)
		return;
	for (struct dirent* entry; (entry = readdir(directory)); )
	{
		if (entry->d_name[0] == '.')
			continue;
		char path[96 + sizeof(entry->d_name)];
		snprintf(path, sizeof(path), AUDIT_DIR "/%s", entry->d_name);
		unlink(path);
	}
	closedir(directory);
}

// ---------------------------------------------------------------------------------------------------------------------
// Code signatures: what a program is entitled to

// the path of a process's program (the first string of its arguments, as ps reads it)
static bool program_of(int pid, char* path, size_t room)
{
	char arguments[2048];
	int name[3] = { 1 /* CTL_KERN */, 49 /* KERN_PROCARGS2 */, pid };
	size_t length = sizeof(arguments);
	long a[9] = { (long) name, 3, (long) arguments, (long) &length, 0, 0 };
	if (bsd(202 /* sysctl */, a) != 0 || length < 6)
		return false;
	arguments[sizeof(arguments) - 1] = 0;
	strncpy(path, arguments + 4, room - 1);
	path[room - 1] = 0;
	return path[0] == '/';
}

static uint32_t big32(const uint8_t* p)
{
	return (uint32_t) p[0] << 24 | (uint32_t) p[1] << 16 | (uint32_t) p[2] << 8 | p[3];
}

// One blob of the code signature of a program's file (of its arm64e part), by its magic number: its length, with
// the blob in `out` when it fits; 0 when there is none.
static long signature_blob(const char* path, uint32_t magic, uint8_t* out, size_t room)
{
	static uint8_t commands[0x8000]; // (under the caller's lock)
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		return 0;
	long found = 0;
	uint64_t base = 0;
	uint8_t head[1024];
	if (pread(fd, head, sizeof(head), 0) >= 32 && big32(head) == 0xcafebabe)
	{
		uint32_t count = big32(head + 4);
		for (uint32_t i = 0; i < count && 8 + 20 * (i + 1) <= sizeof(head); i++)
		{
			const uint8_t* arch = head + 8 + 20 * i;
			if (big32(arch) == 0x0100000c && (base == 0 || (big32(arch + 4) & 0xffffff) == 2))
				base = big32(arch + 8);
		}
	}
	struct mach_header_64 mh;
	if (pread(fd, &mh, sizeof(mh), base) == sizeof(mh) && mh.magic == MH_MAGIC_64 && mh.sizeofcmds <= sizeof(commands)
		&& pread(fd, commands, mh.sizeofcmds, base + sizeof(mh)) == (ssize_t) mh.sizeofcmds)
	{
		const struct load_command* lc = (const struct load_command*) commands;
		for (uint32_t i = 0; i < mh.ncmds && (const uint8_t*) lc + 16 <= commands + mh.sizeofcmds; i++,
			lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
		{
			if (lc->cmd != 0x1d /* LC_CODE_SIGNATURE */ || lc->cmdsize < 16)
				continue;
			uint32_t offset = ((const uint32_t*) lc)[2];
			uint8_t super[12 + 8 * 32];
			if (pread(fd, super, sizeof(super), base + offset) < 12 || big32(super) != 0xfade0cc0)
				break;
			uint32_t blobs = big32(super + 8);
			for (uint32_t k = 0; k < blobs && k < 32; k++)
			{
				uint32_t at = big32(super + 12 + 8 * k + 4);
				uint8_t header[8];
				if (pread(fd, header, 8, base + offset + at) != 8 || big32(header) != magic)
					continue;
				found = big32(header + 4);
				if ((size_t) found <= room && pread(fd, out, found, base + offset + at) != found)
					found = 0;
				break;
			}
			break;
		}
	}
	close(fd);
	return found;
}

// The UUID of a process's program: of the arm64e part of its file, which is the one that runs here. (Apple's
// programs carry a second part for newer processors, arm64e.x1; the emulation answered that one's, logd filed the
// program's log strings under it, and `log show` then put together messages out of the wrong strings.) Left as it
// is when the file cannot be read.
// Where the slice that runs here (arm64e) starts in a program's file: 0 in a file of one
static uint64_t slice_offset(int fd)
{
	uint64_t base = 0;
	uint8_t head[1024];
	if (pread(fd, head, sizeof(head), 0) >= 32 && big32(head) == 0xcafebabe)
	{
		uint32_t count = big32(head + 4);
		for (uint32_t i = 0; i < count && 8 + 20 * (i + 1) <= sizeof(head); i++)
		{
			const uint8_t* arch = head + 8 + 20 * i;
			if (big32(arch) == 0x0100000c && ((big32(arch + 4) & 0xffffff) == 2 || base == 0))
				base = big32(arch + 8); // (the arm64e slice, or the first arm64 one of a file without)
			if (big32(arch) == 0x0100000c && (big32(arch + 4) & 0xffffff) == 2)
				break;
		}
	}
	return base;
}

static uint64_t program_offset(int pid)
{
	char path[1024];
	if (!program_of(pid, path, sizeof(path)))
		return 0;
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		return 0;
	uint64_t base = slice_offset(fd);
	close(fd);
	return base;
}

static void program_uuid(int pid, uint8_t* uuid)
{
	char path[1024];
	if (!program_of(pid ? pid : (int) getpid(), path, sizeof(path)))
		return;
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		return;
	uint64_t base = slice_offset(fd);
	struct mach_header_64 mh;
	static uint8_t commands[0x8000];
	static char held;
	while (__atomic_test_and_set(&held, __ATOMIC_ACQUIRE))
		;
	if (pread(fd, &mh, sizeof(mh), base) == sizeof(mh) && mh.magic == MH_MAGIC_64 && mh.sizeofcmds <= sizeof(commands)
		&& pread(fd, commands, mh.sizeofcmds, base + sizeof(mh)) == (ssize_t) mh.sizeofcmds)
	{
		const struct load_command* lc = (const struct load_command*) commands;
		for (uint32_t i = 0; i < mh.ncmds && (const uint8_t*) lc + 24 <= commands + mh.sizeofcmds; i++,
			lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
			if (lc->cmd == LC_UUID)
			{
				memcpy(uuid, (const uint8_t*) lc + 8, 16);
				break;
			}
	}
	__atomic_clear(&held, __ATOMIC_RELEASE);
	close(fd);
}

// ---------------------------------------------------------------------------------------------------------------------
// The cache

static uint64_t hex(const char** p)
{
	uint64_t v = 0;
	const char* s = *p;
	while (*s == ' ')
		s++;
	if (s[0] == '0' && s[1] == 'x')
		s += 2;
	for (;; s++)
	{
		int d = *s >= '0' && *s <= '9' ? *s - '0' : *s >= 'a' && *s <= 'f' ? *s - 'a' + 10 : -1;
		if (d < 0)
			break;
		v = v * 16 + d;
	}
	*p = s;
	return v;
}

static bool map_cache(void)
{
	static char text[64 * 1024];
	int fd = open(BAKED "/map.txt", O_RDONLY);
	if (fd < 0)
		return false;
	ssize_t n = read(fd, text, sizeof(text) - 1);
	close(fd);
	if (n <= 0)
		return false;
	text[n] = 0;
	uint64_t dynamic = 0, dynamic_size = 0;
	int mapped = 0;
	for (const char* line = text; *line;)
	{
		const char* end = strchr(line, '\n');
		if (!end)
			end = line + strlen(line);
		if (strncmp(line, "map ", 4) == 0)
		{
			char path[256] = BAKED "/";
			const char* p = line + 4;
			size_t len = strlen(path);
			while (*p != ' ' && len < sizeof(path) - 1)
				path[len++] = *p++;
			path[len] = 0;
			uint64_t offset = hex(&p), address = hex(&p), size = hex(&p), init = hex(&p);
			int file = open(path, O_RDONLY);
			if (file < 0)
			{
				LOG("applehost: cannot open %s\n", path);
				return false;
			}
			void* at = mmap((void*) address, size, (int) init & 7, MAP_FIXED | MAP_PRIVATE, file, offset);
			close(file);
			if (at != (void*) address)
			{
				LOG("applehost: cannot map %s at 0x%llx\n", path, address);
				return false;
			}
			mapped++;
		}
		else if (strncmp(line, "base ", 5) == 0)
		{
			const char* p = line + 5;
			cache_base = hex(&p);
		}
		else if (strncmp(line, "size ", 5) == 0)
		{
			const char* p = line + 5;
			cache_size = hex(&p);
		}
		else if (strncmp(line, "dynamic ", 8) == 0)
		{
			const char* p = line + 8;
			dynamic = hex(&p);
			dynamic_size = hex(&p);
		}
		line = *end ? end + 1 : end;
	}
	if (!cache_base || !mapped)
		return false;
	// the cache's dynamic data, which the first dyld of a Mac writes for the others: which file the cache is
	if (dynamic && dynamic_size >= 0x4000)
	{
		char* d = mmap((void*) dynamic, 0x4000, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
		if (d == (char*) dynamic)
		{
			struct stat st;
			memcpy(d, "dyld_data    v3", 16);
			if (stat(BAKED "/dyld_shared_cache_arm64e", &st) == 0)
			{
				uint32_t fsid[2] = { (uint32_t) st.st_dev, 0 };
				uint64_t inode = st.st_ino;
				cache_inode = inode;
				memcpy(d + 16, fsid, 8);
				memcpy(d + 24, &inode, 8);
			}
			uint32_t path_offset = 80;
			memcpy(d + 36, &path_offset, 4);
			strlcpy(d + 80, BAKED "/dyld_shared_cache_arm64e", 0x4000 - 80);
			mprotect(d, 0x4000, PROT_READ);
		}
	}
	if (verbose)
		LOG("applehost: the cache is mapped at 0x%llx (%d mappings)\n", cache_base, mapped);
	return true;
}

// ---------------------------------------------------------------------------------------------------------------------
// Apple's dyld

// Maps the arm64e slice of a Mach-O file as XNU does at exec: a program (MH_EXECUTE) at the addresses it was linked for,
// a dyld (MH_DYLINKER) at `base`. Answers where its header is and, for a dyld, its entry point; false if the file is
// not such a file.
static bool map_image(const char* path, uint32_t filetype, uint64_t base, uint64_t* header, uint64_t* entry)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		return false;
	uint64_t slice = 0;
	struct fat_header fat;
	if (pread(fd, &fat, sizeof(fat), 0) != sizeof(fat))
		goto fail;
	if (fat.magic == OSSwapInt32(FAT_MAGIC))
	{
		// (the arm64e slice; of a program that has none, its plain arm64 one: other people's programs are arm64,
		// and a Mac runs them on the same cache with the same dyld)
		bool found = false, arm64e = false;
		for (uint32_t i = 0; i < OSSwapInt32(fat.nfat_arch) && !arm64e; i++)
		{
			struct fat_arch arch;
			if (pread(fd, &arch, sizeof(arch), sizeof(fat) + i * sizeof(arch)) != sizeof(arch))
				goto fail;
			if (OSSwapInt32(arch.cputype) != CPU_TYPE_ARM64)
				continue;
			arm64e = (OSSwapInt32(arch.cpusubtype) & 0xffffff) == CPU_SUBTYPE_ARM64E;
			if (arm64e || (!found && filetype == MH_EXECUTE))
			{
				slice = OSSwapInt32(arch.offset);
				found = true;
			}
		}
		if (!found)
			goto fail;
	}
	static char commands[64 * 1024];
	struct mach_header_64 mh;
	if (pread(fd, &mh, sizeof(mh), slice) != sizeof(mh) || mh.magic != MH_MAGIC_64 || mh.filetype != filetype
		|| mh.cputype != CPU_TYPE_ARM64 || ((mh.cpusubtype & 0xffffff) != CPU_SUBTYPE_ARM64E && filetype != MH_EXECUTE)
		|| mh.sizeofcmds > sizeof(commands) || pread(fd, commands, mh.sizeofcmds, slice + sizeof(mh)) != mh.sizeofcmds)
		goto fail;
	*header = 0;
	*entry = 0;
	const struct load_command* lc = (const struct load_command*) commands;
	for (uint32_t i = 0; i < mh.ncmds; i++, lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
	{
		if (lc->cmd == LC_SEGMENT_64)
		{
			const struct segment_command_64* seg = (const struct segment_command_64*) lc;
			if (seg->vmsize == 0 || (seg->initprot == 0 && seg->filesize == 0)) // __PAGEZERO: nothing to map
				continue;
			uint64_t size = (seg->vmsize + 0x3fff) & ~0x3fffULL;
			// writable while it is filled and patched; its own protection afterwards
			char* at = mmap((void*) (base + seg->vmaddr), size, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
			if (at != (char*) (base + seg->vmaddr))
				goto fail;
			if (seg->filesize && pread(fd, at, seg->filesize, slice + seg->fileoff) != (ssize_t) seg->filesize)
				goto fail;
			if (seg->fileoff == 0 && seg->filesize)
				*header = base + seg->vmaddr;
		}
		else if (lc->cmd == LC_UNIXTHREAD)
		{
			// arm_thread_state64: flavor, count, x0-x28, fp, lr, sp, pc
			const uint64_t* state = (const uint64_t*) ((const char*) lc + 16);
			*entry = base + state[32];
		}
	}
	close(fd);
	if (!*header)
		return false;
	patch_image((const struct mach_header_64*) *header, base, true);
	lc = (const struct load_command*) commands;
	for (uint32_t i = 0; i < mh.ncmds; i++, lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
	{
		if (lc->cmd != LC_SEGMENT_64)
			continue;
		const struct segment_command_64* seg = (const struct segment_command_64*) lc;
		if (seg->vmsize && !(seg->initprot == 0 && seg->filesize == 0))
			mprotect((void*) (base + seg->vmaddr), (seg->vmsize + 0x3fff) & ~0x3fffULL, seg->initprot & 7);
	}
	return true;
fail:
	close(fd);
	return false;
}

// ---------------------------------------------------------------------------------------------------------------------
// The stack at exec: the program's header, argc, argv, envp and XNU's "apple" strings. mldr built one for Darling's
// dyld; Apple's dyld and libSystem want the strings XNU gives (libpthread stops at once without ptr_munge).

#define LINUX_NR_getrandom 278
#define MACH_TRAP_thread_self 27
static char apple_strings[8][96];
static uint64_t exec_vectors[16384];

static char* put(char* p, const char* text)
{
	while (*text)
		*p++ = *text++;
	*p = 0;
	return p;
}

static char* put_hex(char* p, uint64_t v)
{
	p = put(p, "0x");
	int digits = 1;
	for (uint64_t r = v >> 4; r; r >>= 4)
		digits++;
	for (int i = digits - 1; i >= 0; i--)
		*p++ = "0123456789abcdef"[(v >> (i * 4)) & 15];
	*p = 0;
	return p;
}

static bool has_key(const char** apple, const char* key)
{
	size_t n = strlen(key);
	for (; *apple; apple++)
		if (strncmp(*apple, key, n) == 0 && (*apple)[n] == '=')
			return true;
	return false;
}

// a copy of the stack's vectors below the stack mldr made (its strings stay where they are), with XNU's apple strings
// added, into exec_vectors; how many words
static char executable_path[1100];

static long exec_stack(uint64_t* sp, uint64_t program, const char* path)
{
	long argc = (long) sp[1];
	const char** argv = (const char**) &sp[2];
	const char** envp = argv + argc + 1;
	long envc = 0, applec = 0;
	while (envp[envc])
		envc++;
	const char** apple = envp + envc + 1;
	while (apple[applec])
		applec++;
	const char* added[8];
	int n = 0;
	// (Darling's libSystem has used up, and blanked, the two that follow)
	if (!has_key(apple, "stack_guard"))
	{
		uint64_t guard = 0;
		linux_syscall((long) &guard, sizeof(guard), 0, 0, 0, 0, LINUX_NR_getrandom);
		put_hex(put(apple_strings[n], "stack_guard="), guard & ~0xffull);
		added[n] = apple_strings[n];
		n++;
	}
	if (!has_key(apple, "malloc_entropy"))
	{
		uint64_t entropy[2] = { 0, 0 };
		linux_syscall((long) entropy, sizeof(entropy), 0, 0, 0, 0, LINUX_NR_getrandom);
		put_hex(put(put_hex(put(apple_strings[n], "malloc_entropy="), entropy[0]), ","), entropy[1]);
		added[n] = apple_strings[n];
		n++;
	}
	if (!has_key(apple, "ptr_munge"))
	{
		uint64_t token = 0;
		linux_syscall((long) &token, sizeof(token), 0, 0, 0, 0, LINUX_NR_getrandom);
		put_hex(put(apple_strings[n], "ptr_munge="), token | 1);
		added[n] = apple_strings[n];
		n++;
	}
	if (!has_key(apple, "th_port"))
	{
		long none[9] = { 0 };
		put_hex(put(apple_strings[n], "th_port="), (uint32_t) mach(MACH_TRAP_thread_self, none));
		added[n] = apple_strings[n];
		n++;
	}
	if (!has_key(apple, "main_stack"))
	{
		// the stack mldr made ends just below the commpage and grows down as far as the stack limit (8 MB by default)
		uint64_t top = ((uint64_t) sp + 0x3fff) & ~0x3fffull, size = 8ull << 20;
		char* p = put_hex(put(apple_strings[n], "main_stack="), top);
		p = put_hex(put(p, ","), size);
		p = put_hex(put(p, ","), top);
		put_hex(put(p, ","), size);
		added[n] = apple_strings[n];
		n++;
	}
	if (!has_key(apple, "arm64e_abi"))
	{
		put(apple_strings[n], "arm64e_abi=os");
		added[n] = apple_strings[n];
		n++;
	}
	// built aside: this code is running on the very stack the vectors go to
	long words = 2 + (argc + 1) + (envc + 1) + (applec + n + 1);
	if (words > (long) (sizeof(exec_vectors) / sizeof(exec_vectors[0])))
	{
		LOG("applehost: too many arguments and environment variables (%ld words)\n", words);
		_exit(71);
	}
	uint64_t* p = exec_vectors;
	*p++ = program;
	*p++ = sp[1];
	for (long i = 0; i <= argc; i++)
		*p++ = (uint64_t) argv[i];
	// the environment as the program was given it: mldr hid its DYLD_ variables from Darling's dyld (which loaded
	// this program) by their first letter
	for (long i = 0; i < envc; i++)
	{
		if (strncmp(envp[i], "dYLD_", 5) == 0)
			((char*) envp[i])[0] = 'D';
		*p++ = (uint64_t) envp[i];
	}
	*p++ = 0;
	// XNU's first apple string
	put(put(executable_path, "executable_path="), strlen(path) < 1000 ? path : "");
	*p++ = (uint64_t) executable_path;
	for (long i = 1; i < applec; i++)
		if (apple[i][0])
			*p++ = (uint64_t) apple[i];
	for (int i = 0; i < n; i++)
	{
		*p++ = (uint64_t) added[i];
	}
	*p++ = 0;
	return p - exec_vectors;
}

// copies the vectors to the stack (below the ones mldr made) and jumps to Apple's dyld, as XNU leaves a new process:
// sp at the program's header, the registers clear. No stack of its own: it writes where its callers' frames are.
__attribute__((noreturn, naked)) static void enter(uint64_t entry, uint64_t* stack, uint64_t tsd, const uint64_t* vectors, long words)
{
	__asm__("sub x1, x1, x4, lsl #3\n"
			"and x1, x1, #~15\n"
			"mov x5, x1\n"
			"1: ldr x6, [x3], #8\n"
			"str x6, [x5], #8\n"
			"subs x4, x4, #1\n"
			"b.ne 1b\n"
			"msr tpidr_el0, x2\n"
			"mov sp, x1\n"
			"mov x16, x0\n"
			"mov x0, #0\n"
			"mov x1, #0\n"
			"mov x2, #0\n"
			"mov x3, #0\n"
			"mov x4, #0\n"
			"mov x5, #0\n"
			"mov x6, #0\n"
			"mov x29, #0\n"
			"mov x30, #0\n"
			"br x16\n");
}

int main(int argc, const char** argv, const char** envp, const char** apple)
{
	for (const char** e = envp; *e; e++)
		if (strncmp(*e, "APPLEHOST_VERBOSE=", 18) == 0)
			verbose = true;
	for (const char** e = envp; *e; e++)
		if (strncmp(*e, AUDIT_VARIABLE, sizeof(AUDIT_VARIABLE) - 1) == 0)
		{
			// (started into an audit session: see audit_spawn. The program does not see the variable.)
			audit_inherited = (int32_t) atol(*e + sizeof(AUDIT_VARIABLE) - 1);
			for (const char** rest = e; (rest[0] = rest[1]); rest++)
				;
			break;
		}
	// (the root can ask too, for the processes launchd starts: it gives them an environment of their own and closes
	// their descriptors. Their trace goes to a file of the host.)
	bool by_root = !verbose && access("/private/var/db/applehost-verbose", F_OK) == 0;
	if (by_root)
		verbose = trace_terse = log_shared = true;
	if (by_root)
	{
		// the file's first line, if it has one: processes with that in an argument get the full trace
		char pattern[128] = "";
		int fd = open("/private/var/db/applehost-verbose", O_RDONLY);
		if (fd >= 0)
		{
			long n = read(fd, pattern, sizeof(pattern) - 1);
			close(fd);
			pattern[n > 0 ? n : 0] = 0;
			char* end = strchr(pattern, '\n');
			if (end)
				*end = 0;
		}
		for (int i = 0; pattern[0] && i < argc; i++)
			if (strstr(argv[i], pattern))
				trace_terse = false;
	}
	if (verbose)
	{
		// descriptor 200, kept across exec: the log of the process that started this one, if it had one
		if (linux_syscall(LOG_FD, 1 /* F_GETFD */, 0, 0, 0, 0, LINUX_NR_fcntl) >= 0)
			log_fd = LOG_FD;
		else if (by_root)
		{
			int fd = open("/Volumes/SystemRoot/tmp/applehost-trace.log", O_WRONLY | O_APPEND | O_CREAT, 0644);
			if (fd >= 0)
			{
				if (linux_syscall(fd, 0 /* F_DUPFD */, LOG_FD, 0, 0, 0, LINUX_NR_fcntl) == LOG_FD)
					log_fd = LOG_FD;
				close(fd);
			}
		}
		else if (linux_syscall(2, 0 /* F_DUPFD */, LOG_FD, 0, 0, 0, LINUX_NR_fcntl) == LOG_FD)
			log_fd = LOG_FD;
	}
	// the program: the one mldr was asked to run (executable_path), not this one
	// (the first apple string; Darling's dyld has taken its "executable_path=" off)
	const char* path = apple[0];
	if (path && strncmp(path, "executable_path=", 16) == 0)
		path += 16;
	if (path && path[0] != '/')
		path = NULL;
	if (!path)
	{
		LOG("applehost: started without a program (it is started by mldr, in place of a program of Apple's macOS)\n");
		for (const char** a = apple; *a; a++)
			LOG("applehost:   apple: %s\n", *a);
		for (int i = 0; i < argc; i++)
			LOG("applehost:   argv[%d]: %s\n", i, argv[i]);
		return 71;
	}
	trace_pid = getpid();
	if (verbose)
		LOG("applehost[%d]: %s %s %s\n", trace_pid, path, argc > 1 ? argv[1] : "", argc > 2 ? argv[2] : "");
	keep_stderr = verbose && getpid() == 1;
	{
		// <root>/private/var/db/applehost-watch: a string to watch for in this process's memory
		int fd = verbose ? open("/private/var/db/applehost-watch", O_RDONLY) : -1;
		if (fd >= 0)
		{
			ssize_t n = read(fd, watch_pattern, sizeof(watch_pattern) - 1);
			close(fd);
			watch_pattern[n > 0 ? n : 0] = 0;
			// (lines after the string: check every so many calls, from this call on every call)
			char* line = strchr(watch_pattern, '\n');
			if (line)
			{
				*line++ = 0;
				watch_every = atol(line) > 0 ? atol(line) : 50;
				line = strchr(line, '\n');
				if (line)
					watch_closely_from = atol(line + 1);
			}
		}
	}
	kernel = __darling_applehost_interface();
	audit_start();
	*kernel->apple_userland = true;
	// Darling's libpthread's TSD, in its thread structure
	// (slot 0 of a thread's TSD holds its pthread_self)
	extern void* pthread_self(void);
	uint64_t self = (uint64_t) pthread_self();
	// (not its first field, the structure's signature: the thread's address under a mask that can come out zero)
	for (int i = 1; i < 512; i++)
		if (((const uint64_t*) self)[i] == self)
		{
			darling_tsd_offset = i * 8;
			break;
		}
	if (!map_cache())
	{
		LOG("applehost: cannot map the dyld cache of " BAKED "\n");
		return 71;
	}
	{
		static char plist[4096];
		int fd = open("/System/Library/CoreServices/SystemVersion.plist", O_RDONLY);
		ssize_t n = fd >= 0 ? read(fd, plist, sizeof(plist) - 1) : -1;
		if (fd >= 0)
			close(fd);
		const char* key = n > 0 ? strstr(plist, "<key>ProductBuildVersion</key>") : NULL;
		const char* value = key ? strstr(key, "<string>") : NULL;
		if (value)
			for (int i = 0; i < 30 && value[8 + i] && value[8 + i] != '<'; i++)
				os_build[i] = value[8 + i];
		key = n > 0 ? strstr(plist, "<key>ProductVersion</key>") : NULL;
		value = key ? strstr(key, "<string>") : NULL;
		int version = own_sysctl_index("kern.osproductversion", 21);
		if (value && version >= 0)
		{
			int i = 0;
			for (; i < 30 && value[8 + i] && value[8 + i] != '<'; i++)
				own_sysctls[version].value[i] = value[8 + i];
			own_sysctls[version].value[i] = 0;
			own_sysctls[version].length = i + 1;
		}
	}
	uint64_t program = 0, dyld = 0, entry = 0, unused = 0;
	if (!map_image(path, MH_EXECUTE, 0, &program, &unused))
	{
		LOG("applehost: %s is not an arm64e program\n", path);
		return 71;
	}
	{
		char text[160] = { 0 };
		int fd = verbose ? open("/private/var/db/applehost-probe", O_RDONLY) : -1;
		if (fd >= 0)
		{
			read(fd, text, sizeof(text) - 1);
			close(fd);
			const char* p = text;
			for (int i = 0; i < 4; i++)
			{
				uint64_t address = hex(&p);
				uint32_t* instruction = (uint32_t*) address;
				uint64_t page = address & ~0x3fffull;
				if (address && mprotect((void*) page, 0x4000, PROT_READ | PROT_WRITE) == 0)
				{
					if ((*instruction & 0xffe0ffe0) == 0xaa0003e0) // mov xD, xS
					{
						probe_instructions[i] = *instruction;
						*instruction = 0xd4001001; // svc #0x80
						probe_addresses[i] = address;
					}
					mprotect((void*) page, 0x4000, PROT_READ | PROT_EXEC);
				}
				if (*p != ' ')
					break;
			}
			while (*p == '\n' && probe_field_count < 8)
			{
				p++;
				if (!*p)
					break;
				probe_fields[probe_field_count].reg = (int) hex(&p);
				probe_fields[probe_field_count].off1 = (long) hex(&p);
				probe_fields[probe_field_count].off2 = *p == ' ' ? (long) hex(&p) : -1;
				probe_field_count++;
			}
		}
	}
	if (!map_image(BAKED "/dyld", MH_DYLINKER, APPLE_DYLD_BASE, &dyld, &entry) && !map_image("/usr/lib/dyld", MH_DYLINKER, APPLE_DYLD_BASE, &dyld, &entry))
	{
		LOG("applehost: no arm64e dyld at " BAKED "/dyld or /usr/lib/dyld\n");
		return 71;
	}
	long tid = linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid);
	struct thread_entry* t = thread_entry(tid, true);
	t->native_tp = get_tp();
	t->apple_tsd = (uint64_t) zero_tsd;
	t->kernel_tsd = (uint64_t*) (self + darling_tsd_offset);
	*kernel->thread_adopt = thread_adopt_hook;
	*kernel->signal_enter = signal_enter;
	*kernel->signal_exit = signal_exit;
	*kernel->app_handler_enter = app_handler_enter;
	*kernel->app_handler_exit = app_handler_exit;
	if (!trap_system_calls())
		return 71;
	// <root>/private/var/db/applehost-faults holds a word: a program with it in its path says its faults (to its
	// standard error, where a build shows them) without the rest of the trace, which a Java server does not survive
	bool say_faults = verbose;
	if (!say_faults)
	{
		char word[64] = "";
		int fd = open("/private/var/db/applehost-faults", O_RDONLY);
		if (fd >= 0)
		{
			long n = read(fd, word, sizeof(word) - 1);
			close(fd);
			word[n > 0 ? n : 0] = 0;
			char* end = strchr(word, '\n');
			if (end)
				*end = 0;
			say_faults = word[0] && argc > 0 && strstr(argv[0], word);
		}
	}
	if (say_faults)
		report_faults();
	if (verbose)
		LOG("applehost: the program at 0x%llx, Apple's dyld at 0x%llx, entry 0x%llx\n", program, dyld, entry);
	// the stack mldr built (the program's header, argc, argv, envp, apple), remade for Apple's dyld
	long words = exec_stack((uint64_t*) (argv - 2), program, path);
	enter(entry, (uint64_t*) (argv - 2), t->apple_tsd, exec_vectors, words);
}
