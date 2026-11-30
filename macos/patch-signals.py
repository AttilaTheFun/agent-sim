#!/usr/bin/env python3
# Darling's signal handlers and applehost's thread register (macos/applehost.c): every handler the emulation gives
# Linux enters and leaves through a hook, and so does its call of the program's own handler. With no hook set (a
# program on Darling's own libSystem) nothing changes.
#   patch-signals.py <emulation/src>
import sys

src = sys.argv[1]
HOOKS = """
// applehost (dyld): the thread register (TPIDR_EL0) holds the Darwin TSD base while Apple's own code runs and Linux's
// thread pointer while this emulation does. A signal can arrive in either: a handler of the emulation switches to
// Linux's on entry (the hook answers what to put back on exit), and to Darwin's around the program's own handler.
extern void* (*__darling_signal_enter_hook)(void);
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
	void* token = __darling_signal_enter_hook ? __darling_signal_enter_hook() : 0;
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
print("signal hooks in place")
