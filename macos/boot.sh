#!/bin/bash
# Boots a container on Apple's root with a program of the root as its first process (Apple's launchd by default) for
# some seconds, and shows what that process wrote. APPLEHOST_VERBOSE=1: every system call of every Apple process.
#   macos/boot.sh <Apple root> [program, default /sbin/launchd] [seconds, default 30]
ROOT=${1:?usage: boot.sh <root> [program] [seconds]}
INIT=${2:-/sbin/launchd}
WAIT=${3:-30}
export DPREFIX=${DPREFIX:-$HOME/.macos-prefix}
LOG=$(mktemp /tmp/macos-boot.XXXXXX)
stop() { for p in $(ps -eo pid,args | awk -v d="darlingserver $DPREFIX" 'index($0, d) && !/awk/ {print $1}'); do kill -9 "$p"; done; }
stop; sleep 1
# The Mac's UUID (gethostuuid, IOPlatformUUID) is made from Linux's machine ID, which a container's image leaves
# empty. Without one gethostuuid fails, and clang, whose lock on a module being built names its owner by that UUID,
# gives the lock up: compiles that run side by side each build the same modules into the shared cache and read each
# other's half-written ones ("module 'os_object' is defined in both X and X"). One is made here, once.
[ -s /etc/machine-id ] || tr -d - < /proc/sys/kernel/random/uuid > /etc/machine-id 2>/dev/null || echo "boot.sh: no /etc/machine-id, and none could be made" >&2
# The network as Linux has it, for configd (dev.agent-sim.network, made by make-root.sh, runs this at boot): the
# default route's interface, its address and mask, the router, resolv.conf's name servers. Said again until configd
# has taken it (it starts beside this).
NET_IF=$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
NET_ROUTER=$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}')
NET_CIDR=$(ip -4 -o addr show dev "${NET_IF:-none}" 2>/dev/null | awk '{print $4; exit}')
NET_DNS=$(awk '$1 == "nameserver" && $2 !~ /:/ { printf "%s ", $2 }' /etc/resolv.conf 2>/dev/null)
if [ -n "$NET_IF" ] && [ -n "$NET_CIDR" ] && [ -d "$ROOT/private/var/db" ]; then
	NET_ADDR=${NET_CIDR%/*}
	bits=${NET_CIDR#*/}; mask=$(( 0xffffffff << (32 - bits) & 0xffffffff ))
	NET_MASK=$(( mask >> 24 & 255 )).$(( mask >> 16 & 255 )).$(( mask >> 8 & 255 )).$(( mask & 255 ))
	cat > "$ROOT/private/var/db/agent-sim-network.sh" <<NETWORK
for try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
/usr/sbin/scutil <<END
d.init
d.add Active TRUE
set State:/Network/Interface/$NET_IF/Link
d.init
d.add Addresses * $NET_ADDR
d.add SubnetMasks * $NET_MASK
set State:/Network/Interface/$NET_IF/IPv4
d.init
d.add Addresses * $NET_ADDR
d.add SubnetMasks * $NET_MASK
${NET_ROUTER:+d.add Router $NET_ROUTER}
d.add InterfaceName $NET_IF
set State:/Network/Service/AGENT-SIM-0/IPv4
d.init
d.add ServerAddresses * ${NET_DNS:-1.1.1.1}
set State:/Network/Service/AGENT-SIM-0/DNS
END
/usr/sbin/scutil --dns 2>/dev/null | /usr/bin/grep -q "nameserver\\[0\\]" && exit 0
sleep 2
done
NETWORK
fi
# Linux lends a user 128 inotify instances; the emulation makes one for each watched file's kqueue (a vnode event
# source of libdispatch). A logged-in desktop gets by; with an iOS simulator's processes beside it the next watch
# fails ("Too many open files"), which libdispatch takes for a bug in its client and stops the process: the
# simulator's backboardd, every ten seconds.
for limit in max_user_instances:65536 max_user_watches:1048576; do
	f=/proc/sys/fs/inotify/${limit%%:*}
	[ "$(cat $f 2>/dev/null || echo 0)" -ge "${limit##*:}" ] || echo "${limit##*:}" > $f 2>/dev/null || echo "boot.sh: could not raise $f" >&2
done
# The GPU's host for this boot: x86Sim's mtlvk (Metal on Vulkan; Mesa's lavapipe without a GPU), where iokitd sends
# what Metal draws (macos/iokitd/MetalHost.h). setup-arm64.sh builds it; without it nothing is drawn.
MTLVK_BIN=${MTLVK:-$HOME/x86sim/linux/mtlvk/target/release/mtlvk}
MTLVK_SOCKET=/tmp/macos-mtlvk.sock
# (METAL_HOST_READY=1: something else already listens there, macos/metalhost/relay.py for a Mac's own Metal: left alone)
[ -f /tmp/macos-mtlvk.pid ] && kill "$(cat /tmp/macos-mtlvk.pid)" 2>/dev/null
[ -n "$METAL_HOST_READY" ] || rm -f "$MTLVK_SOCKET"
if [ -z "$METAL_HOST_READY" ] && [ -x "$MTLVK_BIN" ]; then
	(setsid "$MTLVK_BIN" "$MTLVK_SOCKET" > /tmp/macos-mtlvk.log 2>&1 < /dev/null & echo $! > /tmp/macos-mtlvk.pid)
	for i in $(seq 1 50); do [ -S "$MTLVK_SOCKET" ] && break; sleep 0.1; done
fi
# (a small environment: process 1 inherits it)
env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$HOME" DPREFIX="$DPREFIX" ${APPLEHOST_VERBOSE:+APPLEHOST_VERBOSE=1} DARLING_LOWER_PATH="$ROOT" DSERVER_INIT_LOG="$LOG" DSERVER_INIT="$INIT" setsid timeout "$WAIT" darling shell true > /dev/null 2>&1 < /dev/null &
sleep "$WAIT"; sleep 1
stop
[ -f /tmp/macos-mtlvk.pid ] && kill "$(cat /tmp/macos-mtlvk.pid)" 2>/dev/null
if [ -n "$APPLEHOST_VERBOSE" ]; then
	echo "the trace is $LOG ($(wc -l < "$LOG") lines); what the processes wrote:"
	grep -o 'write([0-9]*, "[^"]*' "$LOG" | cut -c1-240 | tail -${LINES_SHOWN:-40}
else
	tail -${LINES_SHOWN:-40} "$LOG"; rm -f "$LOG"
fi
