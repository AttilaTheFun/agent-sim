#!/bin/sh
# Lets the tools of this directory post events and look at the screen: rows in TCC's system database, which tccd
# makes at the first boot. Run inside the running system, as root (from the boot-time script, say), before click.js.
db="/Library/Application Support/com.apple.TCC/TCC.db"
for service in kTCCServicePostEvent kTCCServiceAccessibility kTCCServiceListenEvent kTCCServiceScreenCapture; do
	for client in /usr/bin/osascript /bin/sh /bin/bash /usr/sbin/screencapture; do
		/usr/bin/sqlite3 "$db" "insert or replace into access (service, client, client_type, auth_value, auth_reason, auth_version, flags) values ('$service', '$client', 1, 2, 4, 1, 0)"
	done
done
