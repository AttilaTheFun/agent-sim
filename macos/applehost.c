// applehost: Apple's own macOS userland on Darling's kernel emulation.
//
// Part of Darling's dyld (built into it by patches/darling-arm64; this file is linked as darling/src/applehost.c).
// Darling runs a macOS program with its own dyld and its own libSystem. A program of Apple's macOS itself (arm64e,
// from a restore image) needs Apple's dyld and Apple's dyld shared cache instead, which hold Apple's libSystem and
// call the kernel themselves (`svc #0x80`). When the root has a baked cache (dscbake), Darling's dyld does not load
// the program: it stays in the process as its kernel. It
//
//   - maps the baked cache at the cache's own address, as a Mac's kernel has it mapped in every process;
//   - maps Apple's dyld (/usr/lib/dyld's arm64e slice) as a Mac's kernel does at exec;
//   - has Linux deliver every system call made by Apple's code (a seccomp filter on the caller's address) as a
//     SIGSYS, whose handler runs the call in Darling's emulation and answers as XNU does;
//   - jumps to Apple's dyld with the stack mldr built.
//
// The thread register: Apple's code reads its thread's TSD base from TPIDRRO_EL0, which Linux leaves zero. dscbake
// (and patch_code here, for images outside the cache) turned those reads into reads of TPIDR_EL0, so TPIDR_EL0 holds
// the Darwin TSD base while Apple's code runs and Linux's thread pointer (glibc's, which mldr's native side needs)
// while the handler does. The handler finds its thread's two values by Linux thread ID.
#include <fcntl.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

extern void _simple_dprintf(int fd, const char* format, ...);
extern long linux_syscall(long a1, long a2, long a3, long a4, long a5, long a6, int nr);
// Darling's emulation of XNU's system calls and Mach traps (libsystem_kernel, linked into dyld), by number
extern void* __bsd_syscall_table[];
extern void* __mach_syscall_table[128];
extern unsigned long __applehost_bsd_syscall_count(void);
extern void sys_thread_set_tsd_base(void* base, int unused);
extern uint64_t mach_absolute_time(void);
extern uint64_t mach_continuous_time(void);

#define BAKED "/System/Library/dyld/baked"
#define APPLE_DYLD_BASE 0x17e000000ULL
// Apple's code lives in [4 GB, 64 GB): the program, Apple's dyld, the cache, and what the emulation maps for them.
// Darling's dyld (this code) is at 64 GB, mldr and Linux's libraries far above.
#define TRAP_LOW_GB 1
#define TRAP_HIGH_GB 16

// Linux, arm64
#define LINUX_NR_rt_sigaction 134
#define LINUX_NR_prctl 167
#define LINUX_NR_gettid 178
#define LINUX_NR_fcntl 25
#define LOG_FD 200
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
};
#define THREADS 4096
static struct thread_entry threads[THREADS];
static uint64_t zero_tsd[512]; // a thread's TSD before its libpthread sets one: reads answer zero

static bool verbose;
static int log_fd = 2; // the process's stderr as it was at exec: Apple's code may point 2 elsewhere (dyld does, for process 1)
#define LOG(...) _simple_dprintf(log_fd, __VA_ARGS__)
static uint64_t cache_base, cache_size;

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
#define SYS_munmap 73
#define SYS_mprotect 74
#define SYS_madvise 75
#define SYS_crossarch_trap 38
#define SYS_shared_region_check_np 294
#define SYS_proc_info 336
#define SYS___mac_syscall 381
#define SYS_objc_bp_assist_cfg_np 535
#define SYS_map_with_linking_np 550
#define PROC_INFO_CALL_SET_DYLD_IMAGES 15
#define AMFI_CHECK_DYLD_POLICY_SELF 0x5a
#define PLATFORM_SYSCALL 0x80000000u
#define MACH_ARM_TRAP_ABSTIME (-3)
#define MACH_ARM_TRAP_CONTTIME (-4)

typedef long (*call9)(long, long, long, long, long, long, long, long, long);

static long bsd(long nr, long* a)
{
	if (nr <= 0 || nr >= (long) __applehost_bsd_syscall_count() || !__bsd_syscall_table[nr])
	{
		LOG("applehost: BSD system call %ld is not emulated\n", nr);
		return -78; // ENOSYS
	}
	return ((call9) __bsd_syscall_table[nr])(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8]);
}

static long mach(long nr, long* a)
{
	if (nr <= 0 || nr >= 128 || !__mach_syscall_table[nr])
	{
		LOG("applehost: Mach trap %ld is not emulated\n", nr);
		return 0x10000003; // MACH_SEND_INVALID_DEST, what an unknown trap answers
	}
	return ((call9) __mach_syscall_table[nr])(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8]);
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
	long args[9] = { (long) data, (long) (uint32_t) options, send_size, rcv_size, rcv_name, (long) timeout, priority, (long) rcv_addr, 0 };
	if (verbose)
		LOG("applehost: mach_msg2: options 0x%llx, id %u to 0x%x (reply to 0x%x), %u bytes, receive %u bytes on 0x%x\n", options, id,
			remote, local, send_size, rcv_size, rcv_name);
	if (verbose && (options & MACH64_SEND_MSG) && send_size >= 56)
	{
		const uint32_t* q = (const uint32_t*) data;
		LOG("applehost: mach_msg2: sent %x %x %x %x %x %x %x %x %x %x %x %x %x %x\n", q[6], q[7], q[8], q[9], q[10], q[11], q[12], q[13],
			q[14], q[15], q[16], q[17], q[18], q[19]);
	}
	long ret = mach(MACH_TRAP_mach_msg_overwrite, args);
	if (verbose && (options & 2) && ret == 0)
	{
		const uint32_t* r = (const uint32_t*) (rcv_addr ? rcv_addr : data);
		LOG("applehost: mach_msg2: received id %u, %u bytes: %x %x %x %x %x %x %x %x\n", r[5], r[1], r[6], r[7], r[8], r[9], r[10], r[11],
			r[12], r[13]);
	}
	return ret;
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

static void unix_syscall(struct linux_mcontext* mc, struct thread_entry* t)
{
	long nr = (int) mc->x[16];
	long args[9];
	memcpy(args, &mc->x[0], 9 * sizeof(long));
	if (nr == 0) // syscall(2): the number is the first argument
	{
		nr = args[0];
		memmove(&args[0], &args[1], 8 * sizeof(long));
	}
	if (verbose)
		LOG("applehost: bsd %ld (%lx, %lx, %lx, %lx) from %llx\n", nr, args[0], args[1], args[2], args[3], mc->pc - 4);
	long ret;
	switch (nr)
	{
	case SYS_msync:
	case SYS_munmap:
	case SYS_mprotect:
	case SYS_madvise:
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
	case SYS_crossarch_trap:
		ret = -78; // ENOSYS: not a translated process
		break;
	case SYS_proc_info:
		// dyld tells the kernel where its image list is (for debuggers and crash reports): nothing keeps it here
		ret = args[0] == PROC_INFO_CALL_SET_DYLD_IMAGES ? 0 : bsd(nr, args);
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
		else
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
			mc->x[1] = 1;
		}
		else if (ret > 0)
			mc->x[1] = 0;
		break;
	default:
		ret = bsd(nr, args);
		break;
	}
	if (verbose)
		LOG("applehost: bsd %ld = %ld\n", nr, ret);
	answer(mc, ret);
}

static void sigsys(int sig, void* info, void* uc)
{
	struct linux_mcontext* mc = MCONTEXT(uc);
	long tid = linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid);
	struct thread_entry* t = thread_entry(tid, false);
	if (!t)
	{
		LOG("applehost: a system call from a thread applehost does not know (Linux thread %ld)\n", tid);
		linux_syscall(1, 0, 0, 0, 0, 0, 94); // exit_group
	}
	set_tp(t->native_tp);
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
		case 2: // thread_set_cthread_self
			t->apple_tsd = mc->x[0];
			sys_thread_set_tsd_base((void*) mc->x[0], 0);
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
	else if (nr == MACH_ARM_TRAP_ABSTIME)
		mc->x[0] = mach_absolute_time();
	else if (nr == MACH_ARM_TRAP_CONTTIME)
		mc->x[0] = mach_continuous_time();
	else if (nr < 0)
	{
		long args[9];
		memcpy(args, &mc->x[0], 9 * sizeof(long));
		if (verbose)
			LOG("applehost: mach %d (%lx, %lx, %lx, %lx)\n", -nr, args[0], args[1], args[2], args[3]);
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
		else
		{
			mc->x[0] = mach(-nr, args);
			if (-nr == MACH_TRAP_task_self)
				task_self_name = (uint32_t) mc->x[0];
		}
		if (verbose)
			LOG("applehost: mach %d = %llx\n", -nr, mc->x[0]);
	}
	else
		unix_syscall(mc, t);
	// the signal mask the call left (sigprocmask and the like change it) is the one to return with, not the one
	// saved at the trap
	linux_syscall(0, 0, (long) ((char*) uc + UC_SIGMASK), 8, 0, 0, LINUX_NR_rt_sigprocmask);
	set_tp(t->apple_tsd);
}

// A fault in Apple's code, said before Darling's own handling of it (APPLEHOST_VERBOSE): where, and how it got there
static struct linux_sigaction previous_fault[32];

static void fault(int sig, void* info, void* uc)
{
	struct linux_mcontext* mc = MCONTEXT(uc);
	uint64_t tp = get_tp();
	struct thread_entry* t = thread_entry(linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid), false);
	bool apple = t && tp != t->native_tp;
	if (apple)
		set_tp(t->native_tp);
	LOG("applehost: signal %d at pc 0x%llx (address 0x%llx), lr 0x%llx sp 0x%llx, %s code\n", sig, mc->pc, mc->fault_address,
		mc->x[30], mc->sp, apple ? "Apple's" : "Darling's");
	for (int i = 0; i < 30; i += 5)
		LOG("applehost:   x%d %llx %llx %llx %llx %llx\n", i, mc->x[i], mc->x[i + 1], mc->x[i + 2], mc->x[i + 3], mc->x[i + 4]);
	uint64_t fp = mc->x[29];
	for (int i = 0; i < 24 && fp > 0x1000 && !(fp & 7); i++)
	{
		const uint64_t* frame = (const uint64_t*) fp;
		LOG("applehost:   from 0x%llx\n", frame[1] & 0x0000ffffffffffffull);
		if (frame[0] <= fp)
			break;
		fp = frame[0];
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
		struct linux_sigaction sa = { .handler = fault, .flags = LINUX_SA_SIGINFO };
		linux_syscall(signals[i], (long) &sa, (long) &previous_fault[signals[i]], 8, 0, 0, LINUX_NR_rt_sigaction);
	}
}

// The thread register around Darling's signal handlers and the program's own (patch-signals.py)
extern void* (*__darling_signal_enter_hook)(void);
extern void (*__darling_signal_exit_hook)(void*);
extern void* (*__darling_app_handler_enter_hook)(void);
extern void (*__darling_app_handler_exit_hook)(void*);

static void* signal_enter(void)
{
	uint64_t tp = get_tp();
	struct thread_entry* t = thread_entry(linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid), false);
	if (!t || tp == t->native_tp)
		return NULL; // it interrupted the emulation itself
	set_tp(t->native_tp);
	return (void*) tp;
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
	// the upper half of the caller's address, in GB/4: trap [TRAP_LOW_GB * 4 GB, TRAP_HIGH_GB * 4 GB)
	static struct sock_filter filter[] = {
		{ 0x20, 0, 0, 12 },                  // A = instruction_pointer >> 32
		{ 0x35, 0, 2, TRAP_LOW_GB },         // A >= low ? next : allow
		{ 0x35, 1, 0, TRAP_HIGH_GB },        // A >= high ? allow : trap
		{ 0x06, 0, 0, SECCOMP_RET_TRAP },
		{ 0x06, 0, 0, SECCOMP_RET_ALLOW },
	};
	struct sock_fprog prog = { .len = sizeof(filter) / sizeof(filter[0]), .filter = filter };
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

// maps the arm64e slice of a dyld at APPLE_DYLD_BASE; its entry point, or 0
static uint64_t map_apple_dyld(const char* path)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		return 0;
	uint64_t slice = 0;
	struct fat_header fat;
	if (pread(fd, &fat, sizeof(fat), 0) != sizeof(fat))
		goto fail;
	if (fat.magic == OSSwapInt32(FAT_MAGIC))
	{
		bool found = false;
		for (uint32_t i = 0; i < OSSwapInt32(fat.nfat_arch) && !found; i++)
		{
			struct fat_arch arch;
			if (pread(fd, &arch, sizeof(arch), sizeof(fat) + i * sizeof(arch)) != sizeof(arch))
				goto fail;
			if (OSSwapInt32(arch.cputype) == CPU_TYPE_ARM64 && (OSSwapInt32(arch.cpusubtype) & 0xffffff) == CPU_SUBTYPE_ARM64E)
			{
				slice = OSSwapInt32(arch.offset);
				found = true;
			}
		}
		if (!found)
			goto fail;
	}
	static char commands[32 * 1024];
	struct mach_header_64 mh;
	if (pread(fd, &mh, sizeof(mh), slice) != sizeof(mh) || mh.magic != MH_MAGIC_64 || mh.filetype != MH_DYLINKER
		|| mh.sizeofcmds > sizeof(commands) || pread(fd, commands, mh.sizeofcmds, slice + sizeof(mh)) != mh.sizeofcmds)
		goto fail;
	uint64_t entry = 0;
	const struct load_command* lc = (const struct load_command*) commands;
	for (uint32_t i = 0; i < mh.ncmds; i++, lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
	{
		if (lc->cmd == LC_SEGMENT_64)
		{
			const struct segment_command_64* seg = (const struct segment_command_64*) lc;
			if (seg->vmsize == 0)
				continue;
			uint64_t size = (seg->vmsize + 0x3fff) & ~0x3fffULL;
			// writable while it is filled and patched; its own protection afterwards
			char* at = mmap((void*) (APPLE_DYLD_BASE + seg->vmaddr), size, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
			if (at != (char*) (APPLE_DYLD_BASE + seg->vmaddr))
				goto fail;
			if (seg->filesize && pread(fd, at, seg->filesize, slice + seg->fileoff) != (ssize_t) seg->filesize)
				goto fail;
		}
		else if (lc->cmd == LC_UNIXTHREAD)
		{
			// arm_thread_state64: flavor, count, x0-x28, fp, lr, sp, pc
			const uint64_t* state = (const uint64_t*) ((const char*) lc + 16);
			entry = APPLE_DYLD_BASE + state[32];
		}
	}
	close(fd);
	patch_image((const struct mach_header_64*) APPLE_DYLD_BASE, APPLE_DYLD_BASE, true);
	lc = (const struct load_command*) commands;
	for (uint32_t i = 0; i < mh.ncmds; i++, lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
	{
		if (lc->cmd != LC_SEGMENT_64)
			continue;
		const struct segment_command_64* seg = (const struct segment_command_64*) lc;
		if (seg->vmsize)
			mprotect((void*) (APPLE_DYLD_BASE + seg->vmaddr), (seg->vmsize + 0x3fff) & ~0x3fffULL, seg->initprot & 7);
	}
	return entry;
fail:
	close(fd);
	return 0;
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
static long exec_stack(uint64_t* sp)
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
	*p++ = sp[0];
	*p++ = sp[1];
	for (long i = 0; i <= argc; i++)
		*p++ = (uint64_t) argv[i];
	for (long i = 0; i <= envc; i++)
		*p++ = (uint64_t) envp[i];
	for (long i = 0; i < applec; i++)
	{
		if (verbose)
			LOG("applehost: apple[%ld] %s\n", i, apple[i]);
		*p++ = (uint64_t) apple[i];
	}
	for (int i = 0; i < n; i++)
	{
		if (verbose)
			LOG("applehost: apple[+] %s\n", added[i]);
		*p++ = (uint64_t) added[i];
	}
	*p = 0;
	return words;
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

// Called by Darling's dyld once it can make system calls, before it looks at the program. Returns when the program is
// not Apple's (not arm64e) or the root has no baked cache: Darling's dyld then loads it as ever.
void darling_apple_host(const struct mach_header_64* program, const char** argv)
{
	const char** envp = argv;
	while (*envp)
		envp++;
	for (envp++; *envp; envp++)
		if (strncmp(*envp, "APPLEHOST_VERBOSE=", 18) == 0)
			verbose = true;
	if (verbose)
	{
		// descriptor 200, kept across exec: the log of the process that started this one, if it had one
		if (linux_syscall(LOG_FD, 1 /* F_GETFD */, 0, 0, 0, 0, LINUX_NR_fcntl) >= 0)
			log_fd = LOG_FD;
		else if (linux_syscall(2, 0 /* F_DUPFD */, LOG_FD, 0, 0, 0, LINUX_NR_fcntl) == LOG_FD)
			log_fd = LOG_FD;
	}
	if (verbose)
		LOG("applehost: %s: cpu type 0x%x subtype 0x%x\n", argv[0], program->cputype, program->cpusubtype);
	if (program->cputype != CPU_TYPE_ARM64 || (program->cpusubtype & 0xffffff) != CPU_SUBTYPE_ARM64E)
		return;
	if (access(BAKED "/map.txt", R_OK) != 0)
	{
		if (verbose)
			LOG("applehost: no " BAKED "/map.txt\n");
		return;
	}
	if (!map_cache())
	{
		LOG("applehost: cannot map the dyld cache of " BAKED "\n");
		_exit(71);
	}
	uint64_t entry = map_apple_dyld(BAKED "/dyld");
	if (!entry)
		entry = map_apple_dyld("/usr/lib/dyld");
	if (!entry)
	{
		LOG("applehost: no arm64e dyld at " BAKED "/dyld or /usr/lib/dyld\n");
		_exit(71);
	}
	// the program itself (mldr mapped it): its own reads of the thread register
	uint64_t slide = 0;
	const struct load_command* lc = (const struct load_command*) (program + 1);
	for (uint32_t i = 0; i < program->ncmds; i++, lc = (const struct load_command*) ((const char*) lc + lc->cmdsize))
		if (lc->cmd == LC_SEGMENT_64 && strcmp(((const struct segment_command_64*) lc)->segname, "__TEXT") == 0)
			slide = (uint64_t) program - ((const struct segment_command_64*) lc)->vmaddr;
	patch_image(program, slide, false);

	long tid = linux_syscall(0, 0, 0, 0, 0, 0, LINUX_NR_gettid);
	struct thread_entry* t = thread_entry(tid, true);
	t->native_tp = get_tp();
	t->apple_tsd = (uint64_t) zero_tsd;
	__darling_signal_enter_hook = signal_enter;
	__darling_signal_exit_hook = signal_exit;
	__darling_app_handler_enter_hook = app_handler_enter;
	__darling_app_handler_exit_hook = app_handler_exit;
	if (!trap_system_calls())
		_exit(71);
	if (verbose)
		report_faults();
	if (verbose)
		LOG("applehost: Apple's dyld at 0x%llx, entry 0x%llx\n", APPLE_DYLD_BASE, entry);
	long words = exec_stack((uint64_t*) (argv - 2));
	enter(entry, (uint64_t*) (argv - 2), t->apple_tsd, exec_vectors, words);
}
