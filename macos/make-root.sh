#!/bin/bash
# Makes the root of a macOS container: Apple's system volume and its dyld cache, out of Apple's own restore image,
# on this machine (they are Apple's: fetched here, never committed or published, like the iOS runtime).
#   macos/make-root.sh <work directory> [build]          (default build 26A434, macOS 27.0.1)
# Needs ~50 GB free while it runs (each part of the restore image is deleted once it is in the root) and leaves <work>/root
# (~30 GB: the system volume, 23 GB, and the baked cache, 6.6 GB). Run as root on arm64 Linux with /dev/fuse.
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

# The restore image (Apple's CDN): its system volume, its two cryptexes and its dyld cache, each taken out of the
# archive where it lies (ipsw reads the zip's parts over HTTP) and deleted once its files are in the root. The whole
# archive is never kept: with it beside its parts this took ~90 GB, and a container's disk of that size is a burden
# on Nimbus. (A mac.ipsw already in the work directory is used instead.)
URL=$(ipsw download ipsw --device $DEVICE --build "$BUILD" --urls | tail -1)
if [ -f mac.ipsw ]; then SRC=(mac.ipsw); else SRC=(--remote "$URL"); fi
part() { # part <fs|sys|app> <directory>: that disk image of the restore image, decrypted, as <directory>.dmg
	ipsw extract --dmg "$1" --device $DEVICE "${SRC[@]}" -o "$2"
	find "$2" -name '*.aea' | while read -r f; do ipsw fw aea "$f" -o "$2" && rm -f "$f"; done
	# (apfs-fuse takes no comma in a path, and the directory is named after the device)
	mv "$(find "$2" -name '*.dmg' | head -1)" "$2.dmg"
	rm -rf "$2"
}
mkdir -p mnt root
part fs fs
apfs-fuse -o allow_other fs.dmg mnt && cp -a mnt/root/. root/ && fusermount3 -u mnt
rm -f fs.dmg
# the cryptexes (the system's: libraries that are in no cache, such as loginwindow's libLaunchServicesSupport; the
# applications': Safari), which a Mac mounts under Preboot
CRYPTEXES=root/System/Volumes/Preboot/Cryptexes
mkdir -p $CRYPTEXES/OS $CRYPTEXES/App
part sys cx-sys
apfs-fuse -o allow_other cx-sys.dmg mnt && cp -a mnt/root/. $CRYPTEXES/OS/ && fusermount3 -u mnt
rm -f cx-sys.dmg
part app cx-app
apfs-fuse -o allow_other cx-app.dmg mnt && cp -a mnt/root/. $CRYPTEXES/App/ && fusermount3 -u mnt
rm -f cx-app.dmg
# (its caches as Apple ships them: the baked one below is the one mapped; the arm64e one stays where a Mac has it,
# as the file dyld and the log tools name when asked which file the cache is; the x86_64 ones go)
find $CRYPTEXES/OS/System/Library/dyld -type f ! -name 'dyld_shared_cache_arm64e*' -delete
# the dyld cache as files of its own, for dscbake (ipsw takes it out of the system cryptex)
ipsw extract --dyld --dyld-arch arm64e --device $DEVICE "${SRC[@]}" -o cache
rm -f mac.ipsw
DYLD=$(pwd)/root/usr/lib/dyld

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

# the first-boot setup is taken as done: loginwindow shows its window instead of starting Language Chooser, which
# waits for a Bluetooth controller's state before anything else
touch root/private/var/db/.AppleSetupDone
# Darling's IOKit server, started by Apple's launchd: a program of Darling's own, with Darling's libraries
# (IOKITD_MTLVK_SOCKET: where the GPU's commands are executed, the socket of the mtlvk that macos/boot.sh starts.
# IOKITD_STAND_INS: services that are only there, with connections that take any call. The TimeSync driver's three:
# clocksyncd waits for them, and WindowServer waits for clocksyncd's answer when it starts.)
cat > root/System/Library/LaunchDaemons/dev.agent-sim.iokitd.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>dev.agent-sim.iokitd</string>
	<key>ProgramArguments</key>
	<array>
		<string>/Volumes/SystemRoot/usr/local/libexec/darling/usr/sbin/iokitd</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>DYLD_ROOT_PATH</key>
		<string>/Volumes/SystemRoot/usr/local/libexec/darling</string>
		<key>IOKITD_TRACE</key>
		<string>1</string>
		<key>IOKITD_MTLVK_SOCKET</key>
		<string>/Volumes/SystemRoot/tmp/macos-mtlvk.sock</string>
		<key>IOKITD_STAND_INS</key>
		<string>IOTimeSyncDaemonService,IOTimeSyncClockManager,IOTimeSyncgPTPManager</string>
	</dict>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>/Volumes/SystemRoot/tmp/iokitd.err</string>
</dict>
</plist>
PLIST

# Without Gatekeeper's daemon: syspolicyd never gets as far as taking requests here (it sets up CloudKit and a
# network lookup first), and whoever asks it waits for ever. One who asks is authd, of every caller: checking a
# caller's signature looks up a notarization ticket there, and loginwindow waited on authd. With no such service the
# lookup fails at once, and the check goes on without a ticket.
rm -f root/System/Library/LaunchDaemons/com.apple.security.syspolicy.plist
# ... nor the biometrics daemon's: with no sensor it leaves at once and launchd starts it again for the message that
# waits, which coreauthd sent and SecurityAgent's main thread waits on (LocalAuthentication's context): the login
# window was made and never put on screen.
rm -f root/System/Library/LaunchDaemons/com.apple.biometrickitd.plist

# A script of one's own at boot, for looking at the running system: whatever is in
# <root>/private/var/db/agent-sim-run.sh runs once as root, its output in /tmp/agent-sim-run.out outside.
cat > root/System/Library/LaunchDaemons/dev.agent-sim.run.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>dev.agent-sim.run</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/sh</string>
		<string>/private/var/db/agent-sim-run.sh</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>StandardOutPath</key>
	<string>/Volumes/SystemRoot/tmp/agent-sim-run.out</string>
	<key>StandardErrorPath</key>
	<string>/Volumes/SystemRoot/tmp/agent-sim-run.out</string>
</dict>
</plist>
PLIST
[ -e root/private/var/db/agent-sim-run.sh ] || echo "echo RUN-DONE" > root/private/var/db/agent-sim-run.sh

# the cache, baked, where applehost looks for it, with Apple's dyld beside it
mkdir -p root/System/Library/dyld
dscbake "$(ls -d cache/*/ | head -1)" root/System/Library/dyld/baked
cp "$DYLD" root/System/Library/dyld/baked/dyld
echo "$W/root is ready: macos/run-init.sh $W/root <script>"
