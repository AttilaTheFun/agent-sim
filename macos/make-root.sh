#!/bin/bash
# Makes the root of a macOS container: Apple's system volume and its dyld cache, out of Apple's own restore image,
# on this machine (they are Apple's: fetched here, never committed or published, like the iOS runtime).
#   macos/make-root.sh <work directory> [build]          (default build 26A434, macOS 27.0.1)
# Needs ~90 GB free while it runs (the restore image is deleted when its parts are out) and leaves <work>/root
# (~30 GB: the system volume, 23 GB, and the baked cache, 6.6 GB). Run as root on arm64 Linux with /dev/fuse.
# The steps are the ones run by hand on 2026-11-29/30; as one script they have not been run end to end yet.
set -e
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
W=${1:?usage: make-root.sh <work directory> [build]}
BUILD=${2:-26A434}
DEVICE=Mac14,8
mkdir -p "$W" && cd "$W"

command -v ipsw > /dev/null || {
	curl -fsSL -o ipsw.tgz https://github.com/blacktop/ipsw/releases/download/v3.1.752/ipsw_3.1.752_linux_arm64.tar.gz
	echo "306c20b31d7478b7154cd27209603fbd4fb0bab28025226fa946f66ac1a3376d  ipsw.tgz" | sha256sum -c
	mkdir -p ipswd && tar xzf ipsw.tgz -C ipswd && install -m755 ipswd/ipsw /usr/local/bin/ipsw
}
command -v apfs-fuse > /dev/null || {
	apt-get update -q > /dev/null && apt-get install -y -q libfuse3-dev libbz2-dev zlib1g-dev libattr1-dev fuse3 > /dev/null
	[ -d apfs-fuse ] || git clone -q --recursive https://github.com/sgan81/apfs-fuse.git
	(mkdir -p apfs-fuse/build && cd apfs-fuse/build && cmake .. -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ > /dev/null && ninja > /dev/null && install -m755 apfs-fuse /usr/local/bin/)
}
command -v dscbake > /dev/null || clang -O2 -Wall -o /usr/local/bin/dscbake "$HERE/dscbake.c"

# the restore image (Apple's CDN), its dyld cache (the system cryptex) and its system volume
URL=$(ipsw download ipsw --device $DEVICE --build "$BUILD" --urls | tail -1)
[ -f mac.ipsw ] || curl -fL -C - -o mac.ipsw "$URL"
ipsw extract --dyld --dyld-arch arm64e --device $DEVICE mac.ipsw -o cache
ipsw extract --dmg fs mac.ipsw -o fs
find fs -name '*.aea' | while read -r f; do ipsw fw aea "$f" -o fs && rm -f "$f"; done
rm -f mac.ipsw
mkdir -p mnt && apfs-fuse -o allow_other "$(ls fs/*.dmg | head -1)" mnt
mkdir -p root && cp -a mnt/root/. root/
DYLD=$(pwd)/mnt/root/usr/lib/dyld

# /private/etc and /private/var are the Data volume's, from its template
cp -a root/System/Library/Templates/Data/. root/
# what Darling's own tree has at its top, which the emulation counts on
rmdir root/dev 2> /dev/null || true
ln -sfn /Volumes/SystemRoot/dev root/dev
mkdir -p root/Volumes/SystemRoot root/proc

# launchd's boot tasks mount the boot container's volumes (mount -P <n>): they are here already, and Apple's mount
# stops for want of an APFS container
mv root/sbin/mount root/sbin/mount.apple
printf '%s\n' '#!/bin/sh' "# In a container the boot volumes are already there: the mount phases launchd runs at boot (mount -P <n>) have" "# nothing to do. Anything else is Apple's mount." '[ "$1" = "-P" ] && exit 0' 'exec /sbin/mount.apple "$@"' > root/sbin/mount
chmod 755 root/sbin/mount

# the cache, baked, where applehost looks for it, with Apple's dyld beside it
mkdir -p root/System/Library/dyld
dscbake "$(ls -d cache/*/ | head -1)" root/System/Library/dyld/baked
cp "$DYLD" root/System/Library/dyld/baked/dyld
fusermount3 -u mnt 2> /dev/null || umount mnt || true
echo "$W/root is ready: macos/run-init.sh $W/root <script>"
