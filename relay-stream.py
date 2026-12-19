#!/usr/bin/env python3
"""Hold one relay subscription open and print a line when a watcher has something to check.

    relay-stream.py <channel-id>...      env: BUZZ_RELAY_URL, BUZZ_PRIVATE_KEY

Prints `ready` once the relay confirms the subscription, `<channel> <event-id>` for a new
message in one of the channels, `member` when the bot is added to or removed from a
channel, and `down` on the way out. It never reconnects: any drop, refusal or silence
ends the process, so a live process that printed `ready` really is subscribed. (nak
reconnects by itself without logging in again, which leaves it alive but deaf.)

A subscription without channel ids is accepted by the relay but gets no live channel
messages, so the caller has to pass the list and restart this when the list changes.
Stdlib only; nak signs the login. The key is passed to it by environment, not argv.
"""
import base64, hashlib, json, os, socket, ssl, struct, subprocess, sys
from urllib.parse import urlsplit

QUIET = float(os.environ.get("RELAY_STREAM_PING", "30"))  # idle seconds before a ping; twice that = dead
KINDS = [9, 40002, 40003, 40008, 45001, 45003]  # what `buzz messages get` reads, plus edits
MEMBER_KINDS = [44100, 44101]


class Conn:
    def __init__(self, url):
        u = urlsplit(url)
        tls = u.scheme in ("https", "wss")
        port = u.port or (443 if tls else 80)
        self.sock = socket.create_connection((u.hostname, port), timeout=10)
        if tls:
            self.sock = ssl.create_default_context().wrap_socket(self.sock, server_hostname=u.hostname)
        self.buf, self.pinged = b"", False
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f"GET {u.path or '/'} HTTP/1.1\r\nHost: {u.netloc}\r\nUpgrade: websocket\r\n"
                           f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        while b"\r\n\r\n" not in self.buf:
            self.fill()
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        want = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
        if b" 101 " not in head.split(b"\r\n")[0] or want not in head:
            raise ConnectionError("no websocket upgrade")

    def fill(self):
        d = self.sock.recv(65536)
        if not d:
            raise ConnectionError("relay closed the connection")
        self.buf += d
        self.pinged = False

    def take(self, n):
        while len(self.buf) < n:
            try:
                self.fill()
            except TimeoutError:
                if self.pinged or os.getppid() == 1:  # no answer, or the watcher is gone
                    raise
                self.frame(9, b"")
                self.pinged = True
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def frame(self, op, data):
        n = len(data)
        size = bytes([128 | n]) if n < 126 else (b"\xfe" + struct.pack(">H", n) if n < 65536 else b"\xff" + struct.pack(">Q", n))
        mask = os.urandom(4)
        self.sock.sendall(bytes([128 | op]) + size + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def send(self, obj):
        self.frame(1, json.dumps(obj).encode())

    def recv(self):
        msg = b""
        while True:
            a, n = self.take(2)
            if n == 126:
                n = struct.unpack(">H", self.take(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self.take(8))[0]
            data, op = self.take(n), a & 15
            if op == 8:
                raise ConnectionError("relay closed the subscription")
            if op == 9:
                self.frame(10, data)
            elif op < 3:
                msg += data
                if a & 128:
                    return json.loads(msg)


def sign_login(url, challenge):
    out = subprocess.run(["nak", "event", "-k", "22242", "-c", "", "-t", f"relay={url}", "-t", f"challenge={challenge}"],
                         env=dict(os.environ, NOSTR_SECRET_KEY=os.environ["BUZZ_PRIVATE_KEY"]),
                         stdin=subprocess.DEVNULL, capture_output=True, text=True, check=True, timeout=10).stdout
    return json.loads(out)


def main(channels):
    url = "ws" + os.environ["BUZZ_RELAY_URL"].removeprefix("http").removeprefix("ws")
    c, login, ready = Conn(url), None, False
    while True:
        m = c.recv()
        if m[0] == "AUTH":
            login = sign_login(url, m[1])
            c.send(["AUTH", login])
        elif m[0] == "OK" and login and m[1] == login["id"]:
            if not m[2]:
                raise ConnectionError("login refused")
            c.sock.settimeout(QUIET)
            c.send(["REQ", "w", {"kinds": KINDS, "#h": channels, "limit": 1},
                    {"kinds": MEMBER_KINDS, "#p": [login["pubkey"]], "limit": 1}])
        elif m[0] == "EOSE":
            print("ready", flush=True)
            ready = True
        elif m[0] == "EVENT" and ready:  # replayed ones are not news: `ready` triggers a full sweep
            e = m[2]
            h = next((t[1] for t in e["tags"] if len(t) > 1 and t[0] == "h"), "")
            print("member" if e["kind"] in MEMBER_KINDS else f"{h} {e['id']}", flush=True)
        elif m[0] == "CLOSED":
            raise ConnectionError("subscription refused: " + str(m[2:]))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except KeyboardInterrupt:
        pass
    except Exception as e:
        print(f"relay-stream: {type(e).__name__}: {e}", file=sys.stderr, flush=True)
        try:
            print("down", flush=True)
        except OSError:
            os._exit(1)
        sys.exit(1)
