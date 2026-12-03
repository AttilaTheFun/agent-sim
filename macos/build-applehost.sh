#!/bin/bash
# Builds applehost.c as an arm64 macOS program for Darling, with the Darling build's own SDK and ld64 (as
# scripts/build-simhost-arm64.sh builds x86Sim's simhost), linked above 2^46: the kernel side's code is there. Its
# libraries are Darling's, from Darling's own tree, whatever root the process is in (LC_DYLD_ENVIRONMENT; dyld takes no DYLD_ROOT_PATH from a load command).
#   macos/build-applehost.sh [darling checkout] [output]
set -e
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
D=${1:-$HOME/darling}
OUT=${2:-/usr/local/libexec/darling/usr/libexec/darling/applehost}
SDK=$D/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
SDKB=$D/build/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
LD=$D/build/src/external/cctools-port/cctools/ld64/src/aarch64-apple-darwin20-ld
clang -target arm64-apple-macos11 -nostdinc -isystem "$(clang -print-resource-dir)/include" -isystem "$SDKB/usr/include" -isystem "$SDK/usr/include" \
	-O1 -Wall -Wno-deprecated-declarations -fno-stack-protector --ld-path="$LD" -nostdlib -o "$OUT.new" "$HERE/applehost.c" \
	-L/usr/local/libexec/darling/usr/lib -lSystem -Wl,-syslibroot,/usr/local/libexec/darling -Wl,-image_base,0x470000000000 \
	-Wl,-dyld_env,DYLD_LIBRARY_PATH=/Volumes/SystemRoot/usr/local/libexec/darling/usr/lib:/Volumes/SystemRoot/usr/local/libexec/darling/usr/lib/system
mv "$OUT.new" "$OUT"
file "$OUT" | cut -c1-120
