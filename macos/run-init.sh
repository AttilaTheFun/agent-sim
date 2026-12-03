#!/bin/bash
# Boots a container whose root is Apple's system volume and runs a shell script in it as its first process.
#   macos/run-init.sh <Apple root (a directory)> <script> [seconds]
# The script's output comes back on stdout. The prefix (the root's writable layer) is ~/.macos-prefix.
ROOT=${1:?usage: run-init.sh <root> <script> [seconds]}
SCRIPT=${2:?usage: run-init.sh <root> <script> [seconds]}
WAIT=${3:-60}
export DPREFIX=${DPREFIX:-$HOME/.macos-prefix}
OUT=$(mktemp /tmp/macos-init.XXXXXX)
# the script is a file of the root itself (darlingserver looks for the first process there before anything is mapped in)
INIT=$ROOT/private/tmp/init-$$.sh
{
	echo '#!/bin/sh'
	echo "exec > /Volumes/SystemRoot$OUT 2>&1"
	cat "$SCRIPT"
	echo 'echo "INIT-DONE $?"'
} > "$INIT"
chmod 755 "$INIT"
# (APPLEHOST_VERBOSE=1: every system call of every Apple process, into the first process's output)
env ${APPLEHOST_VERBOSE:+APPLEHOST_VERBOSE=1} DARLING_LOWER_PATH=$ROOT DSERVER_INIT_LOG=$OUT.log DSERVER_INIT=/private/tmp/init-$$.sh timeout "$WAIT" darling shell true > "$OUT.launcher" 2>&1 &
for i in $(seq "$WAIT"); do
	grep -q INIT-DONE "$OUT" 2>/dev/null && break
	sleep 1
done
cat "$OUT"
[ -s "$OUT.log" ] && { echo "--- the first process's own output:"; tail -${LOG_LINES:-60} "$OUT.log"; }
grep -q INIT-DONE "$OUT" || { echo "run-init: the script did not finish in $WAIT s; the launcher said:"; tail -5 "$OUT.launcher"; }
pkill -f "darlingserver $DPREFIX" 2>/dev/null
rm -f "$OUT" "$OUT.launcher" "$INIT" "$OUT.log"
