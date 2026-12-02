#!/bin/bash
# Puts applehost into a patched Darling checkout (setup-arm64.sh's ~/darling) and rebuilds its dyld.
#   macos/install.sh [darling checkout]
set -e
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
D=${1:-$HOME/darling}
DYLD=$D/src/external/dyld
EMU=$D/src/external/xnu/darling/src/libsystem_kernel/emulation
# (an earlier applehost was part of Darling's dyld: out of it again)
rm -f "$DYLD/darling/src/applehost.c"
sed -i '/darling\/src\/applehost.c/d' "$DYLD/CMakeLists.txt"
python3 - "$DYLD/src" <<'PY'
import sys
d = sys.argv[1]
p = d + "/dyldInitialization.cpp"
s = open(p).read()
s = s.replace('extern "C" void darling_apple_host(const void* program, const char** argv);\n', '')
s = s.replace("\t// a program of Apple's macOS itself, in a root with a baked dyld cache: Apple's dyld loads it (never returns)\n\tdarling_apple_host(appsMachHeader, argv);\n", '')
# a program loaded above 2^46 (applehost: the kernel side of an Apple program) keeps its dylibs there too, out of the
# low addresses the Apple program's own images and memory take
if "gDarlingDylibArenaBase" not in s:
    old = "#ifdef DARLING\n\tsigexc_setup();\n#endif\n"
    assert old in s
    s = s.replace(old, "#ifdef DARLING\n\tsigexc_setup();\n#if defined(__arm64__)\n\tif ((uintptr_t)appsMachHeader >= 0x400000000000ULL)\n\t\tgDarlingDylibArenaBase = 0x480000000000ULL;\n#endif\n#endif\n", 1)
    s = s.replace('extern "C" void sigexc_setup(void);\n', 'extern "C" void sigexc_setup(void);\nextern "C" uintptr_t gDarlingDylibArenaBase;\n', 1)
open(p, "w").write(s)
p = d + "/ImageLoaderMachO.cpp"
s = open(p).read()
# (set on first use, not by a dynamic initializer: that would take a C++ guard, which dyld cannot this early)
lazy = "	static uintptr_t fgDarlingNextDylibAddr = 0;\n	if ( fgDarlingNextDylibAddr == 0 )\n		fgDarlingNextDylibAddr = gDarlingDylibArenaBase;"
s = s.replace("	static uintptr_t fgDarlingNextDylibAddr = gDarlingDylibArenaBase;", lazy)
if "gDarlingDylibArenaBase" not in s:
    old = "	static uintptr_t fgDarlingNextDylibAddr = DARLING_DYLIB_ARENA_BASE;"
    assert old in s
    s = s.replace(old, lazy, 1)
    old = '#include "DarlingDylibArena.h"'
    assert old in s
    s = s.replace(old, old + '\nextern "C" { uintptr_t gDarlingDylibArenaBase = DARLING_DYLIB_ARENA_BASE; }', 1)
open(p, "w").write(s)
PY
# the size of the BSD table, which only its own file knows
grep -q __applehost_bsd_syscall_count "$EMU/src/xnu_syscall/bsd/bsd_syscall_table.c" || cat >> "$EMU/src/xnu_syscall/bsd/bsd_syscall_table.c" <<'C'

// applehost (dyld) dispatches Apple's own system calls through the table
unsigned long __applehost_bsd_syscall_count(void)
{
	return sizeof(__bsd_syscall_table) / sizeof(__bsd_syscall_table[0]);
}
C
# darlingserver: DARLING_LOWER_PATH, the prefix's lower layer (Apple's system volume) where it is not Darling's own tree
grep -q DARLING_LOWER_PATH "$D/src/startup/launcher-env.c" || sed -i 's|^\t"DSERVER_INIT",$|\t"DSERVER_INIT",\n\t"DARLING_LOWER_PATH",\n\t"DSERVER_INIT_LOG",\n\t"APPLEHOST_VERBOSE",|' "$D/src/startup/launcher-env.c"
# DSERVER_INIT_LOG: where the first process's output goes (a file of the host), instead of nowhere
grep -q DSERVER_INIT_LOG "$D/src/external/darlingserver/src/darlingserver.cpp" || python3 - "$D/src/external/darlingserver/src/darlingserver.cpp" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """	dup2(fd, STDIN_FILENO);
	dup2(fd, STDOUT_FILENO);
	dup2(fd, STDERR_FILENO);
"""
assert old in s
s = s.replace(old, """	dup2(fd, STDIN_FILENO);
	const char* log = getenv("DSERVER_INIT_LOG");
	int out = (log && log[0] == '/') ? open(log, O_WRONLY | O_CREAT | O_APPEND, 0644) : -1;
	dup2(out >= 0 ? out : fd, STDOUT_FILENO);
	dup2(out >= 0 ? out : fd, STDERR_FILENO);
	if (out > STDERR_FILENO)
		close(out);
""", 1)
open(p, 'w').write(s)
PY
grep -q DARLING_LOWER_PATH "$D/src/external/darlingserver/src/darlingserver.cpp" || python3 - "$D/src/external/darlingserver/src/darlingserver.cpp" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
n = s.count('"lowerdir=" + DarlingServer::Config::libexecPath()')
assert n >= 1
s = s.replace('"lowerdir=" + DarlingServer::Config::libexecPath()', '"lowerdir=" + lowerPath()')
s = s.replace('optionPathsArePlain({ DarlingServer::Config::libexecPath(),', 'optionPathsArePlain({ lowerPath(),')
anchor = "static FsMode resolveFsMode("
assert anchor in s
s = s.replace(anchor, """// The prefix's lower layer: Darling's own tree, or (DARLING_LOWER_PATH) another root, such as Apple's system volume
static std::string lowerPath() {
	const char* lower = getenv("DARLING_LOWER_PATH");
	return (lower && lower[0] == '/') ? std::string(lower) : DarlingServer::Config::libexecPath();
}

""" + anchor, 1)
open(p, 'w').write(s)
PY
# darlingserver: the container's processes get Linux's bottom-up address layout, so that what Linux places itself
# (memory darlingserver maps into a process, out-of-line message data, native libraries) is below macOS's 47-bit limit
# for user addresses, not at 0xffff...: Apple's malloc packs pointers into fewer bits and refuses those.
grep -q ADDR_COMPAT_LAYOUT "$D/src/external/darlingserver/src/darlingserver.cpp" || python3 - "$D/src/external/darlingserver/src/darlingserver.cpp" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "	detachStdio();\n	std::string mldrPath = DarlingServer::Config::defaultMldrPath();"
assert old in s
s = s.replace(old, """	// inherited by every process of the container
	personality(personality(0xffffffff) | ADDR_COMPAT_LAYOUT);
""" + old, 1)
s = s.replace("#include <", "#include <sys/personality.h>\n#include <", 1)
open(p, 'w').write(s)
PY
# the emulation: applehost's interface to it, and its signal handlers' hooks
python3 "$HERE/patch-kernel.py" "$EMU/src"
# mldr: the commpage's read-only page (macOS 14 and later read the page sizes and other fixed fields from a second
# page, 32K below the first), and the main thread's stack below it instead of over it
grep -q "read-only commpage" "$D/src/startup/mldr/commpage.c" || python3 - "$D/src/startup/mldr" <<'PY'
import sys
d = sys.argv[1]
p = d + "/commpage.c"
s = open(p).read()
old = """	// The commpage is only written here; guest code only reads it. Darling"""
assert old in s
s = s.replace(old, """#if defined(__aarch64__)
	if (_64bit)
	{
		// the read-only commpage: the same fields at the same offsets (the page shifts above all), at 0xFFFFF4000
		*(uint16_t*)CGET(_COMM_PAGE_START_ADDRESS + 0x026) = 64; // cache line size
		*(uint8_t*)CGET(_COMM_PAGE_START_ADDRESS + 0x02F) = 1;   // CPU clusters
		void* ro = mmap((void*)0xFFFFF4000UL, 0x4000, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE, -1, 0);
		if (ro == (void*)0xFFFFF4000UL)
		{
			memcpy(ro, commpage, length < 0x4000 ? length : 0x4000);
			mprotect(ro, 0x4000, PROT_READ);
		}
		else
			fprintf(stderr, "Cannot mmap the read-only commpage: %s\\n", strerror(errno));
	}
#endif
""" + old, 1)
open(p, "w").write(s)
p = d + "/mldr.c"
s = open(p).read()
old = """#if __x86_64__ || __aarch64__
	lr->stack_top = commpage_address(true);"""
assert old in s
s = s.replace(old, """#if __aarch64__
	lr->stack_top = 0xFFFFF4000UL; // below the read-only commpage
#elif __x86_64__
	lr->stack_top = commpage_address(true);""", 1)
open(p, "w").write(s)
PY
# darling (the launcher): a prefix over another root (DARLING_LOWER_PATH) starts empty. Darling's own skeleton (a real
# /var, its passwd and group files) would lie over Apple's files: /var is a link to private/var there.
grep -q "a prefix over another root" "$D/src/startup/darling.c" || python3 - "$D/src/startup/darling.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """		// Inspect the user-controlled tree with the invoking user's credentials.
		useInvokingIds();
		enum darling_prefix_state state = darlingClassifyPrefix(prefix);"""
assert old in s
s = s.replace(old, """		// a prefix over another root: whatever is there is its writable layer
		if (getenv("DARLING_LOWER_PATH") != NULL)
			return 1;
""" + old, 1)
old = "	fprintf(stderr, \"Setting up a new Darling prefix at %s\\n\", prefix);"
assert old in s
s = s.replace(old, """	if (getenv("DARLING_LOWER_PATH") != NULL)
	{
		createDir(prefix);
		return;
	}
""" + old, 1)
open(p, "w").write(s)
PY
# darlingserver: a new prefix over another root (DARLING_LOWER_PATH) is not given a copy of every directory of
# Darling's own tree. Those directories lay in the writable layer over whatever Apple's root has at the same path,
# and where that is a link (/System/Library/PrivateFrameworks/MobileDevice.framework and two more are links into
# /Library/Apple) an empty directory took its place: "dyld: Library not loaded: .../MobileDevice.framework/
# Versions/A/MobileDevice" for whatever links to it (Xcode's CoreDevice, and so actool).
grep -q "another root has its own directories" "$D/src/external/darlingserver/src/darlingserver.cpp" || python3 - "$D/src/external/darlingserver/src/darlingserver.cpp" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """static bool mirrorDirectoriesIntoPrefix(int prefixFd, uid_t uid, gid_t gid) {
"""
assert old in s
s = s.replace(old, old + """	// (another root has its own directories: nothing of Darling's tree is mirrored over them)
	if (getenv("DARLING_LOWER_PATH") != NULL)
		return true;
""", 1)
open(p, "w").write(s)
PY
# darlingserver: a thread's semaphore for calls the server makes into its program is gone (and its pointer null)
# while the program execs and once the thread has ended; a call into the program that finishes just then gave the
# null pointer to the semaphore's "up" and the server stopped, and with it every program of the container, a few
# seconds into some boots and more often under load (a build's many short processes).
sed -i 's/^\(\t*\)dtape_semaphore_up(_s2cPerformSempahore);/\1if (_s2cPerformSempahore) dtape_semaphore_up(_s2cPerformSempahore);/; s/if (!dtape_semaphore_down_simple(_s2cPerformSempahore)) {/if (!_s2cPerformSempahore || !dtape_semaphore_down_simple(_s2cPerformSempahore)) {/' "$D/src/external/darlingserver/src/thread.cpp"
# darlingserver's XNU: mach_ports_register takes a port whose receive right is immovable, as today's XNU does
# (launchd makes its bootstrap port so, then registers it; the older check refused it and launchd aborted)
sed -i 's/if (IP_VALID(ports\[i\]) \&\& (ports\[i\]->ip_immovable_receive || ports\[i\]->ip_immovable_send)) {/if (IP_VALID(ports[i]) \&\& ports[i]->ip_immovable_send) {/' "$D/src/external/darlingserver/duct-tape/xnu/osfmk/kern/ipc_tt.c"
# ... and so does task_set_special_port (xpcproxy gives a service of a per-user domain its bootstrap port, whose
# receive right launchd made immovable; refused, xpcproxy stops with: assertion failure: "kr" -> 17)
python3 - "$D/src/external/darlingserver/duct-tape/xnu/osfmk/kern/ipc_tt.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
at = s.index("\ntask_set_special_port(\n")
old = "	if (IP_VALID(port) && (port->ip_immovable_receive || port->ip_immovable_send)) {"
if old in s[at:at + 600]:
    s = s[:at] + s[at:].replace(old, "	if (IP_VALID(port) && port->ip_immovable_send) {", 1)
    open(p, "w").write(s)
PY
# ... and a task's audit session: task_set_info with a flavor of applehost's own ('AUDT') puts the session's ID and its audit user in the
# task's audit token, which every message the task sends carries and its children start with. (XNU keeps the
# session with the process's credentials; the emulation has none, and applehost keeps them: macos/applehost.c.)
python3 - "$D/src/external/darlingserver/duct-tape/src/task.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """	if (task == TASK_NULL) {
		return KERN_INVALID_ARGUMENT;
	}
	return flavor == TASK_TRACE_MEMORY_INFO ? KERN_NOT_SUPPORTED : KERN_INVALID_ARGUMENT;
"""
new = """	if (task == TASK_NULL) {
		return KERN_INVALID_ARGUMENT;
	}
	if (flavor == 0x41554454 && task_info_count >= 2) {
		// agent-sim (macos): the task's audit session and audit user
		task_lock(task);
		task->audit_token.val[6] = (unsigned int) task_info_in[0];
		task->audit_token.val[0] = (unsigned int) task_info_in[1];
		task_unlock(task);
		dtape_sq_task_tokens_changed(dtape_task_for_xnu_task(task));
		return KERN_SUCCESS;
	}
	return flavor == TASK_TRACE_MEMORY_INFO ? KERN_NOT_SUPPORTED : KERN_INVALID_ARGUMENT;
"""
if "task_info_in[1];" not in s:
    if "0x41554454" in s:
        # (an earlier form of this edit, which took the session alone)
        a = s.index("	if (flavor == 0x41554454")
        s = s[:a] + s[s.index("	return flavor == TASK_TRACE_MEMORY_INFO", a):]
    assert s.count(old) == 1
    open(p, "w").write(s.replace(old, new))
PY
# mldr: a program for macOS (an arm64e or arm64 slice, in a root with a baked cache) is started as applehost, which
# serves it. Its DYLD_ variables are hidden from Darling's dyld, which loads applehost from Darling's own tree.
python3 - "$D/src/startup/mldr/mldr.c" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
m = re.search(r"static void host_apple_program\(struct load_results\* lr\)\n\{.*?\n\}\n", s, re.S)
if m and "nenv" in m.group(0):
    s = s[:m.start()] + """static void host_apple_program(struct load_results* lr)
{
	for (size_t i = 0; i < lr->envc; i++)
		if (strncmp(lr->envp[i], "DYLD_", 5) == 0)
			lr->envp[i][0] = 'd';
}
""" + s[m.end():]
    open(p, "w").write(s)
PY
grep -q apple_userland_program "$D/src/startup/mldr/mldr.c" || python3 - "$D/src/startup/mldr/mldr.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "int main(int argc, char** argv, char** envp)\n{"
assert old in s
s = s.replace(old, r"""#if defined(__aarch64__)
// applehost (agent-sim's macos/): is this a program of Apple's macOS, in a root whose dyld cache is baked?
static bool apple_userland_program(const char* path)
{
	uint8_t head[8 + 20 * 8];
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return false;
	ssize_t n = read(fd, head, sizeof(head));
	close(fd);
	if (n < 32)
		return false;
	bool arm64e = false;
	uint32_t magic = ((uint32_t)head[0] << 24) | (head[1] << 16) | (head[2] << 8) | head[3];
	if (magic == 0xcafebabe)
	{
		uint32_t count = ((uint32_t)head[4] << 24) | (head[5] << 16) | (head[6] << 8) | head[7];
		for (uint32_t i = 0; i < count && 8 + (i + 1) * 20 <= (uint32_t)n; i++)
		{
			const uint8_t* a = head + 8 + i * 20;
			uint32_t type = ((uint32_t)a[0] << 24) | (a[1] << 16) | (a[2] << 8) | a[3];
			uint32_t subtype = ((uint32_t)a[4] << 24) | (a[5] << 16) | (a[6] << 8) | a[7];
			if (type == 0x0100000c) // (any arm64 slice: see below)
				arm64e = true;
		}
	}
	else if (magic == 0xcffaedfe)
	{
		uint32_t type, subtype, filetype;
		memcpy(&type, head + 4, 4);
		memcpy(&subtype, head + 8, 4);
		memcpy(&filetype, head + 12, 4);
		// (arm64e, the system's own, or plain arm64, what everybody else's programs are: a Mac runs both on the
		// arm64e cache, with Apple's dyld)
		arm64e = type == 0x0100000c && filetype == 2 /* MH_EXECUTE */;
	}
	if (!arm64e)
		return false;
	// the root: the directory above the program that holds a baked cache
	static char dir[4096], marker[4200];
	strncpy(dir, path, sizeof(dir) - 1);
	for (;;)
	{
		char* slash = strrchr(dir, '/');
		if (slash == NULL || slash == dir)
			return false;
		*slash = '\0';
		snprintf(marker, sizeof(marker), "%s/System/Library/dyld/baked/map.txt", dir);
		if (access(marker, R_OK) == 0)
			return true;
	}
}

// Its DYLD_ variables are for Apple's dyld, not for Darling's (which loads applehost): out of Darling's dyld's sight,
// in place (the strings' lengths and places stay: the stack is built from them as they lie). applehost puts them back.
static void host_apple_program(struct load_results* lr)
{
	for (size_t i = 0; i < lr->envc; i++)
		if (strncmp(lr->envp[i], "DYLD_", 5) == 0)
			lr->envp[i][0] = 'd';
}
#endif

""" + old, 1)
old = """#ifdef __i386__
	load(filename, CPU_TYPE_X86, false, argv, &mldr_load_results); // accept i386 only
#else
	load(filename, 0, false, argv, &mldr_load_results);
#endif"""
assert old in s
s = s.replace(old, """#ifdef __i386__
	load(filename, CPU_TYPE_X86, false, argv, &mldr_load_results); // accept i386 only
#elif defined(__aarch64__)
	if (apple_userland_program(filename))
	{
		// filename stays the program's (executable_path, which applehost reads); applehost is what is loaded
		host_apple_program(&mldr_load_results);
		load(INSTALL_PREFIX "/libexec/darling/usr/libexec/darling/applehost", 0, false, argv, &mldr_load_results);
	}
	else
		load(filename, 0, false, argv, &mldr_load_results);
#else
	load(filename, 0, false, argv, &mldr_load_results);
#endif""", 1)
open(p, "w").write(s)
PY
# (a checkout whose mldr.c was patched before plain arm64 programs were taken too: the same change, in place)
python3 - "$D/src/startup/mldr/mldr.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
a = "			if (type == 0x0100000c && (subtype & 0xffffff) == 2)\n				arm64e = true;"
b = "		arm64e = type == 0x0100000c && (subtype & 0xffffff) == 2 && filetype == 2 /* MH_EXECUTE */;"
if a in s or b in s:
    s = s.replace(a, "			if (type == 0x0100000c)\n				arm64e = true;")
    s = s.replace(b, "		arm64e = type == 0x0100000c && filetype == 2 /* MH_EXECUTE */;")
    open(p, "w").write(s)
PY
# mldr: of a universal file's arm64 slices, arm64e before the ones it does not know (macOS 27's files carry a third
# slice, subtype 12, after arm64e; "the last one" took it)
grep -q mldr_subtype_rank "$D/src/startup/mldr/fat_slice.c" || python3 - "$D/src/startup/mldr/fat_slice.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """		if (native != 0 && s.cputype == native)
		{
			native_best = s;
			have_native = 1;
		}"""
assert old in s
s = s.replace(old, """		if (native != 0 && s.cputype == native)
		{
			if (!have_native || mldr_subtype_rank(s.cpusubtype) >= mldr_subtype_rank(native_best.cpusubtype))
				native_best = s;
			have_native = 1;
		}""", 1)
s = s.replace("enum mldr_fat_result mldr_fat_select(", """// arm64e (2) first, then the plain subtypes (0, 1), then any other
static int mldr_subtype_rank(uint32_t subtype)
{
	subtype &= 0xffffff;
	return subtype == 2 ? 3 : subtype <= 1 ? 2 : 1;
}

enum mldr_fat_result mldr_fat_select(""", 1)
open(p, 'w').write(s)
PY
# mldr: Darling's dyld from Darling's own tree, whatever the root holds at /usr/lib/dyld (Apple's, in an Apple root:
# run natively it would make XNU's system calls to Linux)
grep -q "Darling's dyld, from Darling's own tree" "$D/src/startup/mldr/loader.c" || python3 - "$D/src/startup/mldr/loader.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "				load(path, header.cputype, true, NULL, lr);"
assert s.count(old) == 1
s = s.replace(old, """				// Darling's dyld, from Darling's own tree: the root's /usr/lib/dyld may be Apple's (applehost maps that one)
				path = (char*) INSTALL_PREFIX "/libexec/darling/usr/lib/dyld";
				load(path, CPU_TYPE_ARM64 == header.cputype ? header.cputype : header.cputype, true, NULL, lr);""")
open(p, 'w').write(s)
PY
# mldr: a program of Darling's own, started inside a root of Apple's (by one of Apple's programs, whose system call
# filter it inherits: any svc from below 2^46 is taken for Apple's code) is loaded above 2^46, where Darling's dyld
# then puts its libraries too. Such a program is started with DYLD_ROOT_PATH naming Darling's tree
# (/Volumes/SystemRoot/usr/local/libexec/darling): its libraries are not the root's.
python3 - "$D/src/startup/mldr" <<'PY'
import sys
d = sys.argv[1]
p = d + "/loader.c"
s = open(p).read()
if "mldr_load_high" not in s:
    old = """		if (base == 0) {
			mmap_hint = (void*)next_low_addr;
			managed_slot = 1;
		}
"""
    assert old in s
    s = s.replace(old, old + """		extern int mldr_load_high;
		if (mldr_load_high && header.filetype == MH_EXECUTE) {
			mmap_hint = (void*)0x460000000000ULL;
			managed_slot = 1;
		}
""", 1)
    open(p, "w").write(s)
p = d + "/mldr.c"
s = open(p).read()
s = s.replace('		mldr_load_high = access("/System/Library/dyld/baked/map.txt", R_OK) == 0;', '		mldr_load_high = prctl(PR_GET_SECCOMP, 0, 0, 0, 0) == 2;')
open(p, "w").write(s)
if "mldr_load_high" not in s:
    old = """	else
		load(filename, 0, false, argv, &mldr_load_results);
#else"""
    assert old in s
    s = s.replace(old, """	else
	{
		// (started by one of Apple's programs: its system call filter is on this process already)
		mldr_load_high = prctl(PR_GET_SECCOMP, 0, 0, 0, 0) == 2;
		load(filename, 0, false, argv, &mldr_load_results);
	}
#else""", 1)
    old = "static bool have_inherited_nofile = false;\n"
    assert old in s
    s = s.replace(old, old + "int mldr_load_high;\n", 1)
    open(p, "w").write(s)
PY
# iokitd (Darling's IOKit, a program of Darling's own): under Apple's launchd, which does not speak Darling's
# bootstrap protocol, it makes its ports itself; clients reach it as the host's IO main port
python3 - "$D/src/external/iokitd/src/main.mm" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
if "own_port" not in s:
    old = """	ret = bootstrap_check_in(bootstrap_port, SERVICE_NAME, &g_masterPort);

	if (ret != KERN_SUCCESS)
	{"""
    assert old in s
    s = s.replace(old, """	ret = bootstrap_check_in(bootstrap_port, SERVICE_NAME, &g_masterPort);
	if (ret != KERN_SUCCESS)
		ret = own_port(&g_masterPort);

	if (ret != KERN_SUCCESS)
	{""", 1)
    old = """	ret = bootstrap_check_in(bootstrap_port, kIOPMServerBootstrapName, &g_powerManagementPort);

	if (ret != KERN_SUCCESS)
	{"""
    assert old in s
    s = s.replace(old, """	ret = bootstrap_check_in(bootstrap_port, kIOPMServerBootstrapName, &g_powerManagementPort);
	if (ret != KERN_SUCCESS)
		ret = own_port(&g_powerManagementPort);

	if (ret != KERN_SUCCESS)
	{""", 1)
    old = "int main(int argc, const char** argv)\n{"
    assert old in s
    s = s.replace(old, """// a port of its own, where launchd has none for it (a launchd that is not Darling's)
static kern_return_t own_port(mach_port_t* port)
{
	return mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, port);
}

""" + old, 1)
    open(p, "w").write(s)
PY
# ... with the services Apple's own programs look for (macos/iokitd), and, with IOKITD_TRACE in its environment, what
# it is asked: every matching dictionary with how many services matched, and every IOServiceOpen
cp "$HERE/iokitd/AppleServices.mm" "$HERE/iokitd/MetalHost.h" "$D/src/external/iokitd/src/"
# (the routines iokitd does not have say so where its trace goes, not on a stdout nobody reads)
sed -i 's/printf("STUB called: %s\\n", __FUNCTION__)/fprintf(stderr, "iokitd: stub %s\\n", __FUNCTION__)/' "$D/src/external/iokitd/src/stubs.c" "$D/src/external/iokitd/src/stubs-powermanagement.c"
# (IOConnectSetNotificationPort, IOConnectGetService and IOServiceWaitQuiet are macos/iokitd's)
sed -i -E 's/^kern_return_t is_(io_connect_set_notification_port_64|io_connect_get_service|io_service_wait_quiet)$/kern_return_t unused_is_\1/' "$D/src/external/iokitd/src/stubs.c"
python3 - "$D/src/external/iokitd" <<'PY'
import sys
d = sys.argv[1]
p = d + "/CMakeLists.txt"
s = open(p).read()
if "AppleServices.mm" not in s:
    assert "	src/IOSurfaceRoot.mm\n" in s
    s = s.replace("	src/IOSurfaceRoot.mm\n", "	src/IOSurfaceRoot.mm\n	src/AppleServices.mm\n", 1)
    open(p, "w").write(s)
p = d + "/src/main.mm"
s = open(p).read()
if "registerAppleServices" not in s:
    old = "	IOPMrootDomain::registerSelf(registry);\n"
    assert old in s
    s = s.replace(old, old + "	registerAppleServices(registry);\n", 1)
    old = "static void discoverAllDevices();\n"
    assert old in s
    s = s.replace(old, old + "void registerAppleServices(ServiceRegistry* registry);\n", 1)
    open(p, "w").write(s)
# IORegistryEntryCreateIterator with kIORegistryIterateParents walks up (diskarbitrationd looks for a disk's storage
# device that way); iokitd walked down whatever was asked
p = d + "/src/IORegistryEntry.mm"
s = open(p).read()
old = "ioRegistryCreateIterator(e, plane, options, true, true);"
if old in s:
    s = s.replace(old, "ioRegistryCreateIterator(e, plane, options, true, !(options & kIORegistryIterateParents));")
    open(p, "w").write(s)
p = d + "/src/ServiceRegistry.mm"
s = open(p).read()
if "IOKITD_TRACE" not in s:
    old = """			matching.push_back(*it);
	}

	return matching;"""
    assert old in s
    s = s.replace(old, """			matching.push_back(*it);
	}
	if (getenv("IOKITD_TRACE"))
		fprintf(stderr, "iokitd: %zu match %s\\n", matching.size(), [[[criteria description] stringByReplacingOccurrencesOfString: @"\\n" withString: @" "] UTF8String]);

	return matching;""", 1)
    open(p, "w").write(s)
# Apple's programs get macos/iokitd's IOSurfaceRoot; Darling's own is not registered beside it
p = d + "/src/main.mm"
s = open(p).read()
if "	IOSurfaceRoot::registerSelf(registry);\n" in s:
    s = s.replace("	IOSurfaceRoot::registerSelf(registry);\n", "", 1)
    open(p, "w").write(s)
# ... and every method called on a connection (IOConnectCallMethod), whatever the service
p = d + "/src/IOUserClientApple.mm"
s = open(p).read()
if "IOKITD_TRACE" not in s:
    old = """	return connect_method(connection, MACH_PORT_NULL, NULL, 0, selector,
	    scalar_input, scalar_inputCnt, inband_input, inband_inputCnt, ool_input, ool_input_size,
	    inband_output, inband_outputCnt, scalar_output, scalar_outputCnt, ool_output, ool_output_size);
}
"""
    assert old in s
    s = s.replace(old, """	mach_msg_type_number_t asked_scalars = scalar_outputCnt ? *scalar_outputCnt : 0, asked_bytes = inband_outputCnt ? *inband_outputCnt : 0;
	kern_return_t traced = connect_method(connection, MACH_PORT_NULL, NULL, 0, selector,
	    scalar_input, scalar_inputCnt, inband_input, inband_inputCnt, ool_input, ool_input_size,
	    inband_output, inband_outputCnt, scalar_output, scalar_outputCnt, ool_output, ool_output_size);
	if (getenv("IOKITD_TRACE"))
	{
		IOObject* object = IOObject::lookup(connection);
		fprintf(stderr, "iokitd: call %s %u: in %u scalars (0x%llx 0x%llx), %u bytes, %llu out of line; out %u scalars, %u bytes; = 0x%x\\n",
			object ? object->className() : "?", selector, scalar_inputCnt, scalar_inputCnt > 0 ? (unsigned long long) scalar_input[0] : 0,
			scalar_inputCnt > 1 ? (unsigned long long) scalar_input[1] : 0, inband_inputCnt, (unsigned long long) ool_input_size,
			asked_scalars, asked_bytes, traced);
	}
	return traced;
}
""", 1)
    open(p, "w").write(s)
p = d + "/src/IOService.mm"
s = open(p).read()
if "IOKITD_TRACE" not in s:
    old = "	*result = s->newUserClient(connect_type, &client);\n"
    assert old in s
    s = s.replace(old, old + """	if (getenv("IOKITD_TRACE"))
		fprintf(stderr, "iokitd: open %s type %u = 0x%x\\n", s->className(), connect_type, *result);
""", 1)
    open(p, "w").write(s)
PY
# libkqueue's file watches (EVFILT_VNODE) call inotify directly, and on arm64 never got a watch (EINVAL, which
# libdispatch takes for a bug in its client: the iOS simulator's backboardd watches a file at start and stopped
# there, every ten seconds). Two reasons here, a third in patch-kernel.py (inotify_init): the system call numbers
# were x86-64's; and the call went through __linux_syscall(), declared with "..." and defined with seven fixed
# arguments, which on Darwin's arm64 ABI do not meet (variadic arguments go on the stack, the callee reads
# registers). (One for patches/darling-arm64's libkqueue.patch too.)
python3 - "$D/src/external/libkqueue/src/linux/vnode.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
if "vn_syscall(" not in s:
    if "VN_NR_inotify_add_watch" not in s:
        assert s.count("254 /* __NR_inotify_add_watch, x86-64 */") == 2 and s.count("255 /* __NR_inotify_rm_watch, x86-64 */") == 1
        s = s.replace("254 /* __NR_inotify_add_watch, x86-64 */", "VN_NR_inotify_add_watch")
        s = s.replace("255 /* __NR_inotify_rm_watch, x86-64 */", "VN_NR_inotify_rm_watch")
        at = s.index("\nstatic long\nvn_add_watch(") + 1
        s = s[:at] + """/* Linux's numbers for the two inotify calls made directly (not through Darling's, which would expand the path) */
#if defined(__aarch64__)
#define VN_NR_inotify_add_watch 27
#define VN_NR_inotify_rm_watch 28
#else
#define VN_NR_inotify_add_watch 254
#define VN_NR_inotify_rm_watch 255
#endif

""" + s[at:]
    end = "#define VN_NR_inotify_rm_watch 255\n#endif\n"
    assert s.count(end) == 1
    s = s.replace(end, end + """/* (called as the function it is defined as: its declaration is variadic) */
#define vn_syscall(nr, a, b, c) (((long (*)(int, long, long, long, long, long, long)) __linux_syscall)((nr), (long) (a), (long) (b), (long) (c), 0, 0, 0))
""")
    assert s.count("__linux_syscall(VN_NR_inotify_add_watch") == 2 and s.count("__linux_syscall(VN_NR_inotify_rm_watch, d->ifd, wd)") == 1
    s = s.replace("__linux_syscall(VN_NR_inotify_add_watch", "vn_syscall(VN_NR_inotify_add_watch")
    s = s.replace("__linux_syscall(VN_NR_inotify_rm_watch, d->ifd, wd)", "vn_syscall(VN_NR_inotify_rm_watch, d->ifd, wd, 0)")
    open(p, "w").write(s)
PY
cd "$D/build" && ninja system_loader system_kernel mldr darlingserver darling iokitd 2>&1 | grep -E "error|FAILED|warning: unused" | head -15
# installed by rename: running processes keep the files they mapped
put() { cp "$1" "$2.new" && mv "$2.new" "$2"; }
put "$D/build/src/external/dyld/dyld" /usr/local/libexec/darling/usr/lib/dyld
K=$(find "$D/build/src/external/xnu" -name libsystem_kernel.dylib -type f | head -1)
[ -n "$K" ] && put "$K" /usr/local/libexec/darling/usr/lib/system/libsystem_kernel.dylib
bash "$HERE/build-applehost.sh" "$D"
put "$D/build/src/startup/mldr/mldr" /usr/local/libexec/darling/usr/libexec/darling/mldr
S=$(find "$D/build/src/external/darlingserver" -maxdepth 2 -name darlingserver -type f | head -1)
[ -n "$S" ] && put "$S" /usr/local/bin/darlingserver
L=$(find "$D/build/src/startup" -maxdepth 1 -name darling -type f | head -1)
[ -n "$L" ] && put "$L" /usr/local/bin/darling && chmod 4755 /usr/local/bin/darling
I=$(find "$D/build/src/external/iokitd" -maxdepth 1 -name iokitd -type f | head -1)
[ -n "$I" ] && put "$I" /usr/local/libexec/darling/usr/sbin/iokitd
# mtlvk, the GPU's host (x86Sim's, in the image as it comes): our changes to it (macos/patches/mtlvk-*.patch), once.
# Without the imageblock size's command it answers "unknown command 23" and fails every command buffer that runs a
# blur or a glass kernel: an app icon rendered by actool then has its artwork and none of its shading.
X=${X86SIM:-$HOME/x86sim}
if [ -d "$X/linux/mtlvk/src" ] && ! grep -q C_CS_IMAGEBLOCK "$X/linux/mtlvk/src/proto.rs"; then
	for p in "$HERE"/patches/mtlvk-*.patch; do
		git -C "$X" apply "$p" || { echo "install.sh: $(basename "$p") does not apply to x86Sim's mtlvk" >&2; exit 1; }
	done
	(cd "$X/linux/mtlvk" && PATH="$HOME/.cargo/bin:$PATH" cargo build --release) || { echo "install.sh: mtlvk did not build" >&2; exit 1; }
fi
ls -la /usr/local/libexec/darling/usr/lib/dyld /usr/local/libexec/darling/usr/libexec/darling/mldr
