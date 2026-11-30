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
	};
	return &interface;
}
#endif
"""
    open(p, "w").write(s)
print("kernel patches in place")
