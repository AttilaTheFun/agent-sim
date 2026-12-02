#!/usr/bin/env python3
# Darling's XNU emulation (libsystem_kernel) for applehost (macos/applehost.c):
#  - every signal handler the emulation gives Linux enters and leaves through a hook, and so does its call of the
#    program's own handler (applehost switches the thread register there). With no hook set nothing changes.
#  - __darling_applehost_interface(): the system call and Mach trap tables, the registered thread entry points, the
#    hooks, and a flag that says the program's libSystem is Apple's (what x86Sim calls a foreign libSystem).
#   patch-kernel.py <emulation/src>
import sys

src = sys.argv[1]
HOOKS = """
// applehost (dyld): the thread register (TPIDR_EL0) holds the Darwin TSD base while Apple's own code runs and Linux's
// thread pointer while this emulation does. A signal can arrive in either: a handler of the emulation switches to
// Linux's on entry (the hook answers what to put back on exit), and to Darwin's around the program's own handler.
extern void* (*__darling_signal_enter_hook)(int, void*, void*);
extern void (*__darling_signal_exit_hook)(void*);
extern void* (*__darling_app_handler_enter_hook)(void);
extern void (*__darling_app_handler_exit_hook)(void*);
"""

def wrap(s, definition, name, args, static=False):
    assert definition in s, definition
    inner = definition.replace(name + "(", name + "_inner(", 1)
    if not inner.startswith("static "):
        inner = "static " + inner
    s = s.replace(definition, inner, 1)
    s += """
%svoid %s(int signum, struct linux_siginfo* info, %s ctxt)
{
	void* token = __darling_signal_enter_hook ? __darling_signal_enter_hook(signum, info, (void*) ctxt) : 0;
	%s_inner(signum, info, ctxt);
	if (__darling_signal_exit_hook)
		__darling_signal_exit_hook(token);
}
""" % ("static " if static else "", name, args, name)
    return s

p = src + "/conversion/signal/sigaction.c"
s = open(p).read()
if "__darling_signal_enter_hook" not in s:
    decl = "void handler_linux_to_bsd(int linux_signum, struct linux_siginfo *info, void *ctxt);"
    assert decl in s
    s = s.replace(decl, HOOKS.replace("extern ", "") .replace("(void);", "(void) = 0;").replace("(void*);", "(void*) = 0;") + decl, 1)
    call = "	handler(bsd_signum, info ? &binfo : NULL, (lc != NULL) ? &bc : NULL);"
    assert call in s
    s = s.replace(call, """	{
		void* token = __darling_app_handler_enter_hook ? __darling_app_handler_enter_hook() : 0;
	""" + call + """
		if (__darling_app_handler_exit_hook)
			__darling_app_handler_exit_hook(token);
	}""", 1)
    s = wrap(s, "void handler_linux_to_bsd(int linux_signum, struct linux_siginfo* info, void* ctxt)\n{", "handler_linux_to_bsd", "void*")
    open(p, "w").write(s)

p = src + "/xnu_syscall/bsd/impl/signal/sigaction.c"
s = open(p).read()
if "__darling_signal_enter_hook" not in s:
    s = wrap(s, "static void handler_linux_to_bsd_wrapper(int linux_signum, struct linux_siginfo* info, void* ctxt) {", "handler_linux_to_bsd_wrapper", "void*", static=True)
    first = "static void handler_linux_to_bsd_wrapper(int linux_signum, struct linux_siginfo* info, void* ctxt);"
    assert first in s
    s = s.replace(first, HOOKS + first, 1)
    open(p, "w").write(s)

p = src + "/linux_premigration/signal/sigexc.c"
s = open(p).read()
if "__darling_signal_enter_hook" not in s:
    s = wrap(s, "void sigrt_handler(int signum, struct linux_siginfo* info, struct linux_ucontext* ctxt)\n{", "sigrt_handler", "struct linux_ucontext*")
    s = wrap(s, "void sigexc_handler(int linux_signum, struct linux_siginfo* info, struct linux_ucontext* ctxt)\n{", "sigexc_handler", "struct linux_ucontext*")
    first = "void sigrt_handler(int signum, struct linux_siginfo* info, struct linux_ucontext* ctxt);"
    assert first in s
    s = s.replace(first, HOOKS + first, 1)
    open(p, "w").write(s)

for name in ("/conversion/signal/sigaction.c", "/xnu_syscall/bsd/impl/signal/sigaction.c", "/linux_premigration/signal/sigexc.c", "/xnu_syscall/bsd/bsd_syscall_table.c"):
    t = open(src + name).read()
    u = t.replace("(*__darling_signal_enter_hook)(void)", "(*__darling_signal_enter_hook)(int, void*, void*)")
    u = u.replace("__darling_signal_enter_hook() : 0", "__darling_signal_enter_hook(signum, info, (void*) ctxt) : 0")
    u = u.replace("void* (**signal_enter)(void);", "void* (**signal_enter)(int, void*, void*);")
    if u != t:
        open(src + name, "w").write(u)

# a new thread, first thing: applehost gives it the kernel side's TSD before the emulation writes anything to "its TSD"
# (which, until then, is the TSD of Apple's libpthread's thread: what was stored there Apple's libpthread freed at exit)
p = src + "/xnu_syscall/bsd/impl/bsdthread/bsdthread_register.c"
s = open(p).read()
if "__darling_thread_adopt_hook" not in s:
    old = """void pthread_entry_point_wrapper(void* self, int thread_port, void* funptr,
		void* funarg, unsigned long stack_addr, unsigned int flags)
{
	sigexc_thread_setup();"""
    assert old in s
    s = s.replace(old, """void (*__darling_thread_adopt_hook)(void* self, int workqueue) = 0;

void pthread_entry_point_wrapper(void* self, int thread_port, void* funptr,
		void* funarg, unsigned long stack_addr, unsigned int flags)
{
	if (__darling_thread_adopt_hook)
		__darling_thread_adopt_hook(self, 0);
	sigexc_thread_setup();""", 1)
    old = """void wqueue_entry_point_wrapper(void* self, int thread_port, void* stackaddr,
		void* item, int reuse, int nevents)
{
	uintptr_t sp;

	sigexc_thread_setup();"""
    assert old in s
    s = s.replace(old, """void wqueue_entry_point_wrapper(void* self, int thread_port, void* stackaddr,
		void* item, int reuse, int nevents)
{
	uintptr_t sp;

	if (__darling_thread_adopt_hook)
		__darling_thread_adopt_hook(self, 1);
	sigexc_thread_setup();""", 1)
    open(p, "w").write(s)

# (and that first thing is where mldr's new thread has "the kernel" set its TSD base: before it checks in with
# darlingserver and asks for its port, which already keep things per thread)
for name, workqueue in (("bsdthread_create.c", 0), ("workq_kernreturn.c", 1)):
    p = src + "/xnu_syscall/bsd/impl/bsdthread/" + name
    s = open(p).read()
    if "applehost_set_tsd_base" not in s:
        old = "static const struct darling_thread_create_callbacks callbacks = {"
        assert old in s
        s = s.replace(old, """extern void (*__darling_thread_adopt_hook)(void* self, int workqueue);

// the TSD base "the kernel" gives a new thread: Darling's libpthread's, or, for applehost, the kernel side's own
static void applehost_set_tsd_base(void* base, int unused)
{
	sys_thread_set_tsd_base(base, unused);
	if (__darling_thread_adopt_hook)
		__darling_thread_adopt_hook(base, %d | 2);
}

""" % workqueue + old, 1)
        old = "	.thread_set_tsd_base = &sys_thread_set_tsd_base,"
        assert old in s
        s = s.replace(old, "	.thread_set_tsd_base = &applehost_set_tsd_base,", 1)
        open(p, "w").write(s)

p = src + "/xnu_syscall/bsd/bsd_syscall_table.c"
s = open(p).read()
if "thread_adopt" not in s and "__darling_applehost_interface" in s:
    s = s.replace("	bool* apple_userland;\n};", "	bool* apple_userland;\n	void (**thread_adopt)(void*, int);\n};", 1)
    s = s.replace("		&darling_apple_userland,\n	};", "		&darling_apple_userland,\n		&__darling_thread_adopt_hook,\n	};", 1)
    s = s.replace("extern bool darling_apple_userland;\n", "extern bool darling_apple_userland;\nextern void (*__darling_thread_adopt_hook)(void*, int);\n", 1)
    open(p, "w").write(s)

# The red zone. Darwin's arm64 and x86-64 ABIs let a function use the 128 bytes below its stack pointer, and XNU puts
# a signal's frame below them. Linux puts it right at the stack pointer: a signal whose handler runs on the
# interrupted stack overwrites whatever a leaf function kept there (seen as strings cut short and stray crashes in
# Apple's launchd). So every handler the emulation installs starts on the alternate stack, where Linux's frame
# harms nothing; sigexc_run_app_handler() already moves a handler that did not ask for the alternate stack back to
# the interrupted one, below the red zone. (Until now only the fault signals did that.)
p = src + "/linux_premigration/signal/sigexc.c"
s = open(p).read()
if "red zone: always the alternate stack" not in s:
    old = """	if (onstack)
		sa.sa_flags |= LINUX_SA_ONSTACK;
	sa.sa_restorer = sig_restorer;"""
    assert old in s
    s = s.replace(old, """	if (onstack || SIGEXC_RED_ZONE != 0) // red zone: always the alternate stack
		sa.sa_flags |= LINUX_SA_ONSTACK;
	sa.sa_restorer = sig_restorer;""", 1)
    open(p, "w").write(s)
p = src + "/xnu_syscall/bsd/impl/signal/sigaction.c"
s = open(p).read()
if "red zone: always the alternate stack" not in s:
    old = "		sa.sa_flags = sigflags_bsd_to_linux(nsa->sa_flags) | LINUX_SA_RESTORER;"
    n = s.count(old)
    assert n >= 1
    s = s.replace(old, """		sa.sa_flags = sigflags_bsd_to_linux(nsa->sa_flags) | LINUX_SA_RESTORER;
#if defined(__x86_64__) || defined(__aarch64__) || defined(__arm64__)
		sa.sa_flags |= LINUX_SA_ONSTACK; // red zone: always the alternate stack
#endif""")
    open(p, "w").write(s)

p = src + "/other/mach/lkm.c"
s = open(p).read()
if "darling_apple_userland" not in s:
    old = "	return darling_x86sim_arm64 || (_libkernel_functions != NULL && !darling_libkernel_functions_present());"
    assert old in s
    s = s.replace(old, "	return darling_x86sim_arm64 || darling_apple_userland || (_libkernel_functions != NULL && !darling_libkernel_functions_present());", 1)
    old = "// True when libSystem is not Darling's (e.g. an iOS simulator runtime's)"
    assert old in s
    s = s.replace(old, "// applehost: the program and its libSystem are Apple's macOS's own, served through system calls\nbool darling_apple_userland;\n\n" + old, 1)
    open(p, "w").write(s)

p = src + "/xnu_syscall/bsd/bsd_syscall_table.c"
s = open(p).read()
if "__darling_applehost_interface" not in s:
    s += """
#ifndef VARIANT_DYLD
// applehost (macos/applehost.c) serves a program of Apple's macOS through these
#include <stdbool.h>
#include <darling/emulation/xnu_syscall/mach/mach_syscall_table.h>
#include <darling/emulation/xnu_syscall/bsd/impl/bsdthread/bsdthread_register.h>
extern void* (*__darling_signal_enter_hook)(int, void*, void*);
extern void (*__darling_signal_exit_hook)(void*);
extern void* (*__darling_app_handler_enter_hook)(void);
extern void (*__darling_app_handler_exit_hook)(void*);
extern bool darling_apple_userland;
extern void (*__darling_thread_adopt_hook)(void*, int);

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

__attribute__((visibility("default")))
const struct darling_applehost_interface* __darling_applehost_interface(void)
{
	static const struct darling_applehost_interface interface = {
		__bsd_syscall_table, sizeof(__bsd_syscall_table) / sizeof(__bsd_syscall_table[0]),
		__mach_syscall_table, sizeof(__mach_syscall_table) / sizeof(__mach_syscall_table[0]),
		(void**) &pthread_entry_point, (void**) &wqueue_entry_point,
		&__darling_signal_enter_hook, &__darling_signal_exit_hook,
		&__darling_app_handler_enter_hook, &__darling_app_handler_exit_hook,
		&darling_apple_userland,
		&__darling_thread_adopt_hook,
	};
	return &interface;
}
#endif
"""
    open(p, "w").write(s)
print("kernel patches in place")

# An IPv4 address with neither a broadcast address nor a point-to-point peer (the loopback's): XNU names the address
# itself as its destination, and configd reads it without looking (a fault in its interface walk at start).
p = src + "/xnu_syscall/bsd/helper/network/ifinfo.c"
s = open(p).read()
old = """		out.ifam.ifam_addrs |= RTA_BRD;
		p += put_sockaddr(p, af, a.broadcast, 0);
	}
"""
if old in s and "the loopback's destination" not in s:
    s = s.replace(old, old[:-3] + """	} else if (af == AF_INET) {
		out.ifam.ifam_addrs |= RTA_BRD; // the loopback's destination: itself
		p += put_sockaddr(p, af, own, 0);
	}
""", 1)
    open(p, "w").write(s)

# getattrlist: the sizes of five volume attributes that are packed (extended mount flags, the file system type's
# name, its subtype, the owner, the space used) were missing from the count of the fixed part, so with any of them
# asked for the strings began inside it and later fields wrote over them: a volume's mount point, device and type
# name came back as garbage (Time Machine's look at "/" then threw in lsd, at every bundle registration).
p = src + "/../include/xnu_syscall/bsd/helper/xattr/getattrlist_generic.c"
s = open(p).read()
old = "			8, 32, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8, 8, 40, 0 };"
if old in s:
    s = s.replace(old, "			8, 32, 16, 4, 8, 4, 4, 8, 0, 0, 0, 0, 8, 8, 40, 0 };", 1)
    open(p, "w").write(s)

# ... and two volume attributes were packed out of XNU's order (bsd/vfs/vfs_attrlist.c, getvolattrlist): the space
# used comes right after the space available, the extended mount flags after the UUID. With either asked for, what
# follows was read shifted (Time Machine's request has the space used: its device name came out empty).
s = open(p).read()
used = """	if (vol & ATTR_VOL_SPACEUSED) // x86Sim
		getattr_put_u64(&p, (uint64_t) (sfs.f_blocks - sfs.f_bfree) * sfs.f_bsize);
"""
ext = """	if (vol & ATTR_VOL_MOUNTEXTFLAGS) // x86Sim: packed as XNU does, right after the mount flags
		getattr_put_u32(&p, 0);
"""
avail = """	if (vol & ATTR_VOL_SPACEAVAIL)
		getattr_put_u64(&p, (uint64_t) sfs.f_bavail * sfs.f_bsize);
"""
if used in s and ext in s and avail in s:
    s = s.replace(used, "", 1).replace(ext, "", 1)
    s = s.replace(avail, avail + used.replace(" // x86Sim", ""), 1)
    s = s.replace("	if (vol & ATTR_VOL_QUOTA_SIZE)\n", ext.replace(" // x86Sim: packed as XNU does, right after the mount flags", "") + "	if (vol & ATTR_VOL_QUOTA_SIZE)\n", 1)
    open(p, "w").write(s)

# A program started suspended (POSIX_SPAWN_START_SUSPENDED) is a stopped process on XNU, which SIGCONT sets going:
# LaunchServices starts every application that way and has launchservicesd send the SIGCONT once the application is
# on record. The emulation suspended the task instead, which only task_resume undoes, and the application never ran.
p = src + "/linux_premigration/signal/sigexc.c"
s = open(p).read()
if "started suspended: a stopped process" not in s:
    old = "		task_suspend(mach_task_self());\n"
    assert s.count(old) == 1
    s = s.replace(old, "		LINUX_SYSCALL(__NR_kill, LINUX_SYSCALL(__NR_getpid), 19 /* SIGSTOP */); // started suspended: a stopped process\n")
    open(p, "w").write(s)

# "/.resolve/<flags>/<path>" (macOS 26+) is <path> resolved under the rules the number names (no symlinks, no
# firmlinks and the like): what Setup Assistant's framework builds to look for /var/db/.AppleSetupDone, so that
# loginwindow took every boot for the first and started Setup Assistant. Taken literally the path is a tree that is
# not there. The prefix is dropped; of the rules, none is kept. (One for patches/darling-arm64 once iOS needs it.)
p = src + "/linux_premigration/vchroot_userspace.c"
s = open(p).read()
if '"/.resolve/"' not in s:
    old = """	if (*input_path == '\\0')
		return -LINUX_ENOENT;
"""
    assert s.count(old) == 1
    s = s.replace(old, """	if (strncmp(input_path, "/.resolve/", 10) == 0)
	{
		const char* rest = input_path + 10;
		while (*rest >= '0' && *rest <= '9')
			rest++;
		if (rest > input_path + 10 && *rest == '/')
			input_path = rest;
	}

""" + old)
    open(p, "w").write(s)

# dup2() of a descriptor onto itself answers that descriptor. Linux on arm64 has only dup3, which refuses the pair
# (EINVAL); the emulation meant to catch that, but compared the negative result with the positive number, so the
# error came back. In a posix_spawn's file actions that pair has a meaning of its own: the child keeps the
# descriptor (its close-on-exec flag is cleared), which is how Xcode's actool hands its output to the asset agent
# it starts; the spawn failed with "Invalid argument". (One for patches/darling-arm64 too.)
p = src + "/xnu_syscall/bsd/impl/unistd/dup2.c"
s = open(p).read()
if "ret == -LINUX_EINVAL" not in s:
    old = "		if (ret == LINUX_EINVAL && fd_from == fd_to)\n"
    assert s.count(old) == 1
    s = s.replace(old, "		if (ret == -LINUX_EINVAL && fd_from == fd_to)\n")
    open(p, "w").write(s)
p = src + "/xnu_syscall/bsd/impl/process/posix_spawn.c"
s = open(p).read()
if "onto itself: the child keeps it" not in s:
    old = """						ret = sys_dup2(act->psfaa_filedes, act->psfaa_dup2args.psfad_newfiledes);
						if (ret < 0)
							goto fail;
"""
    assert s.count(old) == 1
    s = s.replace(old, old + """						if (act->psfaa_filedes == act->psfaa_dup2args.psfad_newfiledes)
						{
							// onto itself: the child keeps it
							ret = sys_fcntl_nocancel(act->psfaa_filedes, F_GETFD, 0);
							if (ret >= 0)
								sys_fcntl_nocancel(act->psfaa_filedes, F_SETFD, ret & ~FD_CLOEXEC);
						}
""")
    open(p, "w").write(s)

# A program that marks every descriptor close-on-exec before it starts another (sudo does, from 3 up, with
# fcntl(F_SETFD)) marked the emulation's own too: the socket to darlingserver and the pipe that says the process
# lives, which the next program inherits by number. That program then died at once ("Bad system call" under sudo).
# The emulation's descriptors keep their flags, as posix_spawn's close-on-exec default already leaves them.
p = src + "/xnu_syscall/bsd/impl/fcntl/fcntl.c"
s = open(p).read()
if "the emulation's own descriptors keep their flags" not in s:
    old = """		case F_SETFD:
			if (arg & ~FD_CLOEXEC)
				return -EINVAL;
"""
    assert s.count(old) == 1
    s = s.replace(old, old + """			if (guard_table_check(fd, guard_flag_prevent_close))
				return 0; // the emulation's own descriptors keep their flags
""")
    if "common/guarded/table.h" not in s:
        s = s.replace("#include <darling/emulation/common/simple.h>\n", "#include <darling/emulation/common/simple.h>\n#include <darling/emulation/common/guarded/table.h>\n", 1)
    open(p, "w").write(s)

# inotify_init() on arm64 (Linux has only inotify_init1 there) made the instance and returned nothing: its caller
# got whatever was in the register. libkqueue's file watches (EVFILT_VNODE) then asked for a watch on a descriptor
# that was no inotify instance (EINVAL: with install.sh's change of the x86-64 system call numbers there, the two
# reasons no file watch ever worked on arm64).
p = src + "/linux_premigration/ext/inotify_init.c"
s = open(p).read()
if "return inotify_init1(0);" not in s:
    old = "		inotify_init1(0);\n"
    assert s.count(old) == 1
    s = s.replace(old, "		return inotify_init1(0);\n")
    open(p, "w").write(s)

# kern.proc lists a process that has ended and is not yet waited for, as XNU does: the emulation left out every
# process the server no longer has a task for, and a zombie has none. Bazel's process-wrapper waits for a spawned
# command's process group by asking for the group's processes until only its leader, by then a zombie, is left;
# given no process at all it stopped with "Must have found the group leader at least" and no action ever ran.
p = src + "/xnu_syscall/bsd/helper/misc/sysctl_proc.c"
s = open(p).read()
if "proc_is_zombie" not in s:
    old = "static struct kinfo_proc_chain* load_proc(const char* name, int what, int flag)\n{\n"
    assert old in s
    s = s.replace(old, """static bool proc_is_zombie(const char* name)
{
	char path[56];
	char stat[1024];
	__simple_sprintf(path, "/proc/%s/stat", name);
	if (!read_string(path, stat, sizeof(stat)))
		return false;
	// (pid, the name in parentheses, which may hold parentheses and spaces of its own, then the state)
	const char* end = strrchr(stat, ')');
	return end != NULL && end[1] == ' ' && end[2] == 'Z';
}

""" + old, 1)
    old = """	if (dserver_rpc_task_is_64_bit(kinfo->kinfo.kp_proc.p_pid, &is_64_bit) < 0) {
		goto retnull;
	}
"""
    assert old in s
    s = s.replace(old, """	if (dserver_rpc_task_is_64_bit(kinfo->kinfo.kp_proc.p_pid, &is_64_bit) < 0) {
		if (!proc_is_zombie(name))
			goto retnull;
		is_64_bit = true;
	}
""", 1)
    old = """			if (dserver_rpc_task_is_64_bit(pid, &is_64_bit) < 0)
			{
				pos += dent->d_reclen;
				continue;
			}
"""
    assert old in s
    s = s.replace(old, """			if (dserver_rpc_task_is_64_bit(pid, &is_64_bit) < 0 && !proc_is_zombie(dent->d_name))
			{
				pos += dent->d_reclen;
				continue;
			}
""", 1)
    open(p, "w").write(s)
if "static bool proc_is_zombie(const char* name);" not in s:
    # (declared before the list is walked, where it is first used)
    old = "static bool kernel_proc_matches(int what, int flag)\n"
    assert old in s
    s = s.replace(old, "static bool proc_is_zombie(const char* name);\n" + old, 1)
    open(p, "w").write(s)

# lseek's SEEK_HOLE and SEEK_DATA are 3 and 4 on Darwin and 4 and 3 on Linux, and went to Linux as they came. Apple's
# cp looks for a file's data with them (copyfile, to keep holes): asked for the next data it was told where the next
# hole is, the end of the file, took the whole file for a hole and made a copy of the right length with nothing in
# it. rules_applecross stages LLVM with `cp -a`: clang++ "cannot execute binary file".
p = src + "/xnu_syscall/bsd/impl/unistd/lseek.c"
s = open(p).read()
if "Darwin's SEEK_HOLE" not in s:
    old = "	long long ret;\n\n#ifdef __NR__llseek\n"
    assert old in s
    s = s.replace(old, """	long long ret;

	// Darwin's SEEK_HOLE is 3 and its SEEK_DATA 4; Linux has them the other way round
	if (whence == 3)
		whence = 4;
	else if (whence == 4)
		whence = 3;

#ifdef __NR__llseek
""", 1)
    open(p, "w").write(s)

# What the emulation has to say (an fsctl it does not have, a proc_info flavor) goes to the program's standard error,
# not its standard output: `swift package dump-package` printed "fsctl: unsupported request ..." before its JSON,
# and rules_swift_package_manager could not read a package it had just fetched.
p = src + "/common/simple.c"
s = open(p).read()
old = "	LINUX_SYSCALL3(__NR_write, 1, buffer, __simple_strlen(buffer));\n}\n\n__attribute__ ((visibility (\"default\")))\nvoid __simple_kprintf("
if old in s:
    s = s.replace(old, old.replace("__NR_write, 1,", "__NR_write, 2,"), 1)
    open(p, "w").write(s)
else:
    assert "__NR_write, 2, buffer, __simple_strlen(buffer));\n}\n\n__attribute__ ((visibility (\"default\")))\nvoid __simple_kprintf(" in s, "simple.c: __simple_printf is not as expected"
