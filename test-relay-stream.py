#!/usr/bin/env python3
"""relay-stream.py must say `ready` only after the relay confirms, report new messages, and
exit (never reconnect) on a drop, a refusal, or silence. Run: python3 test-relay-stream.py"""
import base64, hashlib, json, os, socket, struct, subprocess, sys, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))


def frame(o, op=1, fin=128):
    d = o if isinstance(o, bytes) else json.dumps(o).encode()
    n = len(d)
    return bytes([fin | op]) + (bytes([n]) if n < 126 else b"\x7e" + struct.pack(">H", n)) + d


def serve(s, mode):
    c, _ = s.accept()
    f = c.makefile("rb")
    key = ""
    while l := f.readline().strip().decode():
        if l.lower().startswith("sec-websocket-key"):
            key = l.split(":")[1].strip()
    acc = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()

    def recv():
        h = f.read(2); n = h[1] & 127
        if n == 126: n = struct.unpack(">H", f.read(2))[0]
        m = f.read(4); return h[0] & 15, bytes(b ^ m[i % 4] for i, b in enumerate(f.read(n)))
    # the AUTH frame rides in the same packet as the upgrade, as a fast relay may send it
    c.sendall(f"HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: {acc}\r\n\r\n".encode() + frame(["AUTH", "chal"]))
    login = json.loads(recv()[1])[1]
    c.sendall(frame(["OK", login["id"], mode != "badlogin", ""]))
    if mode == "badlogin": time.sleep(5); return
    req = json.loads(recv()[1]); assert req[2]["#h"] == ["c1", "c2"], req
    if mode == "refused": c.sendall(frame(["CLOSED", "w", "restricted: no"])); time.sleep(5); return
    ev = lambda i, k, h, text="": ["EVENT", "w", {"id": i, "kind": k, "content": text, "tags": [["h", h]]}]
    c.sendall(frame(ev("old", 9, "c1")) + frame(["EOSE", "w"]) + frame(ev("e1", 9, "c2", "x" * 900)) + frame(ev("e2", 44100, "c9")))
    big = json.dumps(ev("e3", 9, "c1")).encode()
    c.sendall(frame(big[:20], fin=0)); time.sleep(.1); c.sendall(frame(big[20:], op=0))
    if mode == "pong":  # quiet but healthy: answers pings
        for _ in range(3): assert recv()[0] == 9; c.sendall(frame(b"", op=10))
    if mode == "silent": time.sleep(6)
    f.close(); c.close()


def case(mode, want, secs=(0, 5)):
    s = socket.create_server(("127.0.0.1", 0))
    threading.Thread(target=serve, args=(s, mode), daemon=True).start()
    with tempfile.TemporaryDirectory() as d:
        nak = os.path.join(d, "nak")
        open(nak, "w").write('#!/bin/sh\n[ "$NOSTR_SECRET_KEY" = k ] || exit 1\ncase "$*" in *" k "*) ;; esac\necho \'{"id":"L","pubkey":"P"}\'\n')
        os.chmod(nak, 0o755)
        t = time.time()
        r = subprocess.run([sys.executable, os.path.join(HERE, "relay-stream.py"), "c1", "c2"], capture_output=True, text=True, timeout=20,
                           env=dict(os.environ, PATH=d + ":" + os.environ["PATH"], BUZZ_PRIVATE_KEY="k", RELAY_STREAM_PING="0.5",
                                    BUZZ_RELAY_URL=f"http://127.0.0.1:{s.getsockname()[1]}"))
        took = time.time() - t
    got = r.stdout.split("\n")[:-1]
    assert got == want and r.returncode == 1 and secs[0] <= took <= secs[1], (mode, got, r.returncode, took, r.stderr)
    print("ok:", mode)


NEWS = ["ready", "c2 e1", "member", "c1 e3", "down"]
case("drop", NEWS)
case("silent", NEWS)
case("pong", NEWS, (1.4, 5))
case("badlogin", ["down"])
case("refused", ["down"])
