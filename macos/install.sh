#!/bin/bash
# Puts applehost into a patched Darling checkout (setup-arm64.sh's ~/darling) and rebuilds its dyld.
#   macos/install.sh [darling checkout]
set -e
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
D=${1:-$HOME/darling}
DYLD=$D/src/external/dyld
EMU=$D/src/external/xnu/darling/src/libsystem_kernel/emulation
cp "$HERE/applehost.c" "$DYLD/darling/src/applehost.c"
grep -q applehost.c "$DYLD/CMakeLists.txt" || sed -i 's|^\tdarling/src/hell.c$|\tdarling/src/hell.c\n\tdarling/src/applehost.c|' "$DYLD/CMakeLists.txt"
grep -q darling_apple_host "$DYLD/src/dyldInitialization.cpp" || python3 - "$DYLD/src/dyldInitialization.cpp" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('extern "C" void sigexc_setup(void);\n', 'extern "C" void sigexc_setup(void);\nextern "C" void darling_apple_host(const void* program, const char** argv);\n', 1)
old = '#ifdef DARLING\n\tsigexc_setup();\n#endif\n'
assert old in s
s = s.replace(old, '#ifdef DARLING\n\tsigexc_setup();\n\t// a program of Apple\'s macOS itself, in a root with a baked dyld cache: Apple\'s dyld loads it (never returns)\n\tdarling_apple_host(appsMachHeader, argv);\n#endif\n', 1)
open(p, 'w').write(s)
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
# the emulation's signal handlers and applehost's thread register
python3 "$HERE/patch-signals.py" "$EMU/src"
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
cd "$D/build" && ninja system_loader mldr darlingserver darling 2>&1 | grep -E "error|FAILED|warning: unused" | head -15
# installed by rename: running processes keep the files they mapped
put() { cp "$1" "$2.new" && mv "$2.new" "$2"; }
put "$D/build/src/external/dyld/dyld" /usr/local/libexec/darling/usr/lib/dyld
put "$D/build/src/startup/mldr/mldr" /usr/local/libexec/darling/usr/libexec/darling/mldr
S=$(find "$D/build/src/external/darlingserver" -maxdepth 2 -name darlingserver -type f | head -1)
[ -n "$S" ] && put "$S" /usr/local/bin/darlingserver
L=$(find "$D/build/src/startup" -maxdepth 1 -name darling -type f | head -1)
[ -n "$L" ] && put "$L" /usr/local/bin/darling && chmod 4755 /usr/local/bin/darling
ls -la /usr/local/libexec/darling/usr/lib/dyld /usr/local/libexec/darling/usr/libexec/darling/mldr
