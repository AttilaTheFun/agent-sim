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
cd "$D/build" && ninja system_loader 2>&1 | tail -15
find "$D/build" -name dyld -path '*external/dyld*' -type f | head -3
