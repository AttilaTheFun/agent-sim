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
# (a small environment: process 1 inherits it)
env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$HOME" DPREFIX="$DPREFIX" ${APPLEHOST_VERBOSE:+APPLEHOST_VERBOSE=1} DARLING_LOWER_PATH="$ROOT" DSERVER_INIT_LOG="$LOG" DSERVER_INIT="$INIT" setsid timeout "$WAIT" darling shell true > /dev/null 2>&1 < /dev/null &
sleep "$WAIT"; sleep 1
stop
if [ -n "$APPLEHOST_VERBOSE" ]; then
	echo "the trace is $LOG ($(wc -l < "$LOG") lines); what the processes wrote:"
	grep -o 'write([0-9]*, "[^"]*' "$LOG" | cut -c1-240 | tail -${LINES_SHOWN:-40}
else
	tail -${LINES_SHOWN:-40} "$LOG"; rm -f "$LOG"
fi
