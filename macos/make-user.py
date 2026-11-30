#!/usr/bin/env python3
# A local user in a root made by make-root.sh, without the system running: the user's record in the local
# directory node (as opendirectoryd keeps it: a property list a user), a home, and, with --autologin, what
# loginwindow reads to log the user in at boot (there is no keyboard to type a password with yet).
#   make-user.py <root> <name> <password> [--uid 501] [--admin] [--autologin]
# The password is kept as macOS keeps one: a PBKDF2 (HMAC-SHA512) of it with a salt, in ShadowHashData.
import argparse, hashlib, os, plistlib, uuid

parser = argparse.ArgumentParser()
parser.add_argument("root"); parser.add_argument("name"); parser.add_argument("password")
parser.add_argument("--uid", type=int, default=501)
parser.add_argument("--admin", action="store_true")
parser.add_argument("--autologin", action="store_true")
a = parser.parse_args()

node = os.path.join(a.root, "private/var/db/dslocal/nodes/Default")
os.makedirs(os.path.join(node, "users"), exist_ok=True)
salt, iterations = os.urandom(32), 45000
entropy = hashlib.pbkdf2_hmac("sha512", a.password.encode(), salt, iterations, 128)
shadow = plistlib.dumps({"SALTED-SHA512-PBKDF2": {"entropy": entropy, "iterations": iterations, "salt": salt}}, fmt=plistlib.FMT_BINARY)
generated = str(uuid.uuid4()).upper()
user = {
    "name": [a.name], "realname": [a.name.capitalize()], "uid": [str(a.uid)], "gid": ["20"],
    "home": ["/Users/" + a.name], "shell": ["/bin/zsh"], "generateduid": [generated], "passwd": ["********"],
    "authentication_authority": [";ShadowHash;HASHLIST:<SALTED-SHA512-PBKDF2>"],
    "ShadowHashData": [shadow],
}
path = os.path.join(node, "users", a.name + ".plist")
with open(path, "wb") as f:
    plistlib.dump(user, f, fmt=plistlib.FMT_BINARY)
os.chmod(path, 0o600)

if a.admin:
    # (the admin group's record gains the user, by name and by UUID)
    group = os.path.join(node, "groups/admin.plist")
    if os.path.exists(group):
        with open(group, "rb") as f:
            g = plistlib.load(f)
        if a.name not in g.setdefault("users", []):
            g["users"].append(a.name)
        if generated not in g.setdefault("groupmembers", []):
            g["groupmembers"].append(generated)
        with open(group, "wb") as f:
            plistlib.dump(g, f, fmt=plistlib.FMT_BINARY)

home = os.path.join(a.root, "Users", a.name)
for d in ("", "Library", "Library/Preferences", "Desktop", "Documents", "Downloads"):
    os.makedirs(os.path.join(home, d), exist_ok=True)
for top, dirs, files in os.walk(home):
    os.chown(top, a.uid, 20)
os.chmod(home, 0o755)

if a.autologin:
    # loginwindow logs in the user named in its preferences with the password in /etc/kcpassword, which is the
    # password XORed with a fixed key and padded to a multiple of 12 bytes
    key = bytes([0x7d, 0x89, 0x52, 0x23, 0xd2, 0xbc, 0xdd, 0xea, 0xa3, 0xb9, 0x1f])
    data = bytearray(a.password.encode() + b"\0")
    while len(data) % 12:
        data.append(0)
    kc = bytes(b ^ key[i % len(key)] for i, b in enumerate(data))
    etc = os.path.join(a.root, "private/etc/kcpassword")
    with open(etc, "wb") as f:
        f.write(kc)
    os.chmod(etc, 0o600)
    prefs = os.path.join(a.root, "Library/Preferences/com.apple.loginwindow.plist")
    p = {}
    if os.path.exists(prefs):
        with open(prefs, "rb") as f:
            p = plistlib.load(f)
    p.update({"autoLoginUser": a.name, "autoLoginUserUID": a.uid, "lastUserName": a.name, "GuestEnabled": False})
    os.makedirs(os.path.dirname(prefs), exist_ok=True)
    with open(prefs, "wb") as f:
        plistlib.dump(p, f, fmt=plistlib.FMT_BINARY)
print("user %s (%d) in %s%s" % (a.name, a.uid, a.root, ", logged in at boot" if a.autologin else ""))
