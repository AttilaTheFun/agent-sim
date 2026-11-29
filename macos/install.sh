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
cd "$D/build" && ninja system_loader mldr 2>&1 | grep -E "error|FAILED|warning: unused" | head -15
# installed by rename: running processes keep the files they mapped
for f in src/external/dyld/dyld:usr/lib/dyld src/startup/mldr/mldr:usr/libexec/darling/mldr; do
	cp "$D/build/${f%%:*}" "/usr/local/libexec/darling/${f##*:}.new" && mv "/usr/local/libexec/darling/${f##*:}.new" "/usr/local/libexec/darling/${f##*:}"
done
ls -la /usr/local/libexec/darling/usr/lib/dyld /usr/local/libexec/darling/usr/libexec/darling/mldr
