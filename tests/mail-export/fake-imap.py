#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""A tiny IMAP4rev1 server over TLS for the mail-export tests: enough of the protocol for isync to pull one mailbox.
usage: fake-imap.py PORT CERT KEY PLAN LOG [MESSAGES]
PLAN is a comma list, one word per accepted connection (the last word repeats):
  ok      serve normally
  drop    close the TCP connection at once (the TLS handshake dies: "unexpected eof")
  mid     serve until the first message body is fetched, then cut the connection
  nologin answer LOGIN with NO
Every accepted connection appends one line (its number and plan word) to LOG."""
import socket, ssl, sys, threading

port, cert, key, plan, log = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4].split(","), sys.argv[5]
count = int(sys.argv[6]) if len(sys.argv) > 6 else 3
MSG = lambda i: ("From: a@example.org\r\nTo: b@example.org\r\nSubject: m%d\r\nMessage-ID: <m%d@example.org>\r\n"
                 "Date: Mon, 1 Dec 2026 10:00:00 +0000\r\n\r\nbody %d\r\n" % (i, i, i)).encode()

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(cert, key)
listener = socket.socket(); listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind(("127.0.0.1", port)); listener.listen(8)
open(log, "a").close()

def serve(raw, word):
    try:
        c = ctx.wrap_socket(raw, server_side=True)
    except Exception:
        return
    f = c.makefile("rwb", buffering=0)
    send = lambda b: f.write(b)
    send(b"* OK IMAP4rev1 ready\r\n")
    while True:
        line = f.readline()
        if not line:
            return
        parts = line.decode().rstrip("\r\n").split(" ", 2)
        tag, cmd = parts[0], parts[1].upper() if len(parts) > 1 else ""
        rest = parts[2] if len(parts) > 2 else ""
        if cmd == "UID" and rest:
            sub = rest.split(" ", 1); cmd, rest = "UID " + sub[0].upper(), sub[1] if len(sub) > 1 else ""
        if cmd == "CAPABILITY":
            send(b"* CAPABILITY IMAP4rev1 LITERAL+ UIDPLUS\r\n")
        elif cmd == "LOGIN":
            if word == "nologin":
                send(tag.encode() + b" NO [AUTHENTICATIONFAILED] bad credentials\r\n"); continue
        elif cmd in ("LIST", "LSUB"):
            if rest.startswith('""') and ('"*"' in rest or "*" in rest):
                send(b'* ' + cmd.encode() + b' (\\HasNoChildren) "/" "INBOX"\r\n')
        elif cmd in ("SELECT", "EXAMINE"):
            send(("* %d EXISTS\r\n* 0 RECENT\r\n* OK [UIDVALIDITY 1] ok\r\n* OK [UIDNEXT %d] ok\r\n"
                  "* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)\r\n* OK [PERMANENTFLAGS (\\Seen \\Flagged \\Deleted \\*)] ok\r\n"
                  % (count, count + 1)).encode())
            send(tag.encode() + b" OK [READ-ONLY] done\r\n"); continue
        elif cmd == "UID FETCH":
            sel = rest.split(" ", 1)[0]
            want = range(1, count + 1) if sel.startswith("1:") else [int(x) for x in sel.split(",") if x.isdigit()]
            body = "BODY[" in rest or "BODY.PEEK[" in rest
            for i in want:
                if body:
                    m = MSG(i)
                    if word == "mid":
                        send(b"* %d FETCH (UID %d BODY[] {%d}\r\n" % (i, i, len(m)) + m[:10]); return
                    send(b"* %d FETCH (UID %d FLAGS () INTERNALDATE \"01-Dec-2026 10:00:00 +0000\" BODY[] {%d}\r\n" % (i, i, len(m)) + m + b")\r\n")
                else:
                    send(b"* %d FETCH (UID %d FLAGS ())\r\n" % (i, i))
        elif cmd == "LOGOUT":
            send(b"* BYE bye\r\n" + tag.encode() + b" OK done\r\n"); return
        send(tag.encode() + b" OK " + cmd.encode() + b" done\r\n")

n = 0
while True:
    raw, _ = listener.accept(); n += 1
    word = plan[min(n, len(plan)) - 1]
    with open(log, "a") as l: l.write("%d %s\n" % (n, word))
    if word == "drop":
        raw.close(); continue
    threading.Thread(target=serve, args=(raw, word), daemon=True).start()
