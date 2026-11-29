#!/bin/bash
# Boots a container whose root is Apple's system volume and runs a shell script in it as its first process.
#   macos/run-init.sh <Apple root (a directory)> <script> [seconds]
# The script's output comes back on stdout. The prefix (the root's writable layer) is ~/.macos-prefix.
ROOT=${1:?usage: run-init.sh <root> <script> [seconds]}
SCRIPT=${2:?usage: run-init.sh <root> <script> [seconds]}
WAIT=${3:-60}
export DPREFIX=${DPREFIX:-$HOME/.macos-prefix}
OUT=$(mktemp /tmp/macos-init.XXXXXX)
{
	echo '#!/bin/sh'
	echo "exec > /Volumes/SystemRoot$OUT 2>&1"
	cat "$SCRIPT"
	echo 'echo "INIT-DONE $?"'
} > "$OUT.sh"
chmod 755 "$OUT.sh"
DARLING_LOWER_PATH=$ROOT DSERVER_INIT_LOG=$OUT.log DSERVER_INIT=/Volumes/SystemRoot$OUT.sh APPLEHOST_VERBOSE=${APPLEHOST_VERBOSE:-} timeout "$WAIT" darling shell true > "$OUT.launcher" 2>&1 &
for i in $(seq "$WAIT"); do
	grep -q INIT-DONE "$OUT" 2>/dev/null && break
	sleep 1
done
cat "$OUT"
[ -s "$OUT.log" ] && { echo "--- the first process's own output:"; tail -${LOG_LINES:-60} "$OUT.log"; }
grep -q INIT-DONE "$OUT" || { echo "run-init: the script did not finish in $WAIT s; the launcher said:"; tail -5 "$OUT.launcher"; }
pkill -f "darlingserver $DPREFIX" 2>/dev/null
rm -f "$OUT" "$OUT.launcher" "$OUT.sh" "$OUT.log"
