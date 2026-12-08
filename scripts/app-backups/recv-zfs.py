#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
# recv-zfs.py <sender> <prefix> <arrived-dir> — the forced command of one sender of the ZVOL-STREAM case (nixosModules.appReceiver).
# The sender's znapzend speaks `zfs ...` over ssh (list, get, recv, destroy of old snapshots, create -p). This wrapper runs exactly
# those, never through a shell, and only on datasets at or below <prefix> (the sender's own subtree). It runs as an unprivileged
# user; ZFS delegation (`zfs allow`, set by the layout unit on <prefix>) is the second wall. A receive that succeeded writes
# <arrived-dir>/stream-<resource>@<sender> (the verification's event).
import os
import re
import shlex
import subprocess
import sys
import time

sender, prefix, arrived = sys.argv[1:4]
zfs = os.environ.get("ZFS", "zfs")
cmd = os.environ.get("SSH_ORIGINAL_COMMAND", "")


def refuse(why):
    print(f"zvol-stream receiver {sender}: refused ({why}): {cmd}", file=sys.stderr)
    sys.exit(1)


try:
    args = shlex.split(cmd)
except ValueError:
    refuse("unparsable")
if len(args) < 2 or args[0] != "zfs":
    refuse("not a zfs command")
sub, rest = args[1], args[2:]
if sub == "receive":
    sub = "recv"
if sub not in ("list", "get", "recv", "destroy", "create"):
    refuse(f"zfs {sub} is not allowed")
token = re.compile(r"[-A-Za-z0-9_.,:@/=%+]+")
for a in rest:
    if not token.fullmatch(a):
        refuse(f"argument {a!r}")
pool = prefix.split("/")[0]


def inside(name):
    base = name.split("@")[0]
    return base == prefix or base.startswith(prefix + "/")


names = [a for a in rest if not a.startswith("-") and ("/" in a or "@" in a or a == pool)]
for n in names:
    if sub == "list" and n == pool:
        continue  # the sender's reachability check of the destination pool
    if not inside(n):
        refuse(f"{n} is outside {prefix}")
if sub in ("recv", "destroy", "create") and not names:
    refuse("no dataset named")
if sub == "destroy" and any("@" not in n for n in names):
    refuse("only snapshots may be destroyed")
if sub == "recv" and "-u" not in rest:
    rest = ["-u"] + rest  # never mount what is received
rc = subprocess.call([zfs, sub] + rest)
if rc == 0 and sub == "recv":
    resource = names[-1][len(prefix) + 1:].split("/")[0].split("@")[0]
    if resource:
        tmp = os.path.join(arrived, f".stream-{resource}@{sender}.tmp")
        with open(tmp, "w") as f:
            f.write(f"{int(time.time())}\n")
        os.replace(tmp, os.path.join(arrived, f"stream-{resource}@{sender}"))
sys.exit(rc)
