#!/usr/bin/env python3
"""Claim an agent as yours, so Buzz treats it as an owned agent.

  claim-agent.py <name | path/to/agent.env>          sign, publish, write the config line
  claim-agent.py --check <tag> <bot-pubkey> <owner>  exit 0 if the tag is valid (no key needed)

Asks for your private key on the terminal. The key stays in this process: it is never
written, printed, or passed to another command. It signs two things:
  1. a NIP-OA owner tag for the bot's public key, saved as AGENT_AUTH_TAG in its config
  2. a kind:30177 agent record on the relay, unless you already have one for this bot
Standard library only.
"""
import base64, getpass, hashlib, json, os, re, secrets, subprocess, sys, tempfile, time
import urllib.error, urllib.request

# --- BIP-340 over secp256k1 -------------------------------------------------
# ponytail: not constant-time. Fine for signing a few times by hand on your own machine,
# not for a service that signs on request.
P = 2**256 - 2**32 - 977
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
     0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)


def add(a, b):
    if a is None: return b
    if b is None: return a
    if a[0] == b[0]:
        if a[1] != b[1]: return None
        m = 3 * a[0] * a[0] * pow(2 * a[1], -1, P) % P
    else:
        m = (b[1] - a[1]) * pow(b[0] - a[0], -1, P) % P
    x = (m * m - a[0] - b[0]) % P
    return x, (m * (a[0] - x) - a[1]) % P


def mul(pt, k):
    out = None
    while k:
        if k & 1: out = add(out, pt)
        pt = add(pt, pt)
        k >>= 1
    return out


def tagged(name, data):
    t = hashlib.sha256(name.encode()).digest()
    return hashlib.sha256(t + t + data).digest()


def b32(n): return n.to_bytes(32, "big")


def pubkey(sk): return b32(mul(G, sk)[0]).hex()


def sign(sk, msg):
    pt = mul(G, sk)
    d = sk if pt[1] % 2 == 0 else N - sk
    mask = int.from_bytes(tagged("BIP0340/aux", secrets.token_bytes(32)), "big")
    k = int.from_bytes(tagged("BIP0340/nonce", b32(d ^ mask) + b32(pt[0]) + msg), "big") % N
    r = mul(G, k)
    if r[1] % 2: k = N - k
    e = int.from_bytes(tagged("BIP0340/challenge", b32(r[0]) + b32(pt[0]) + msg), "big") % N
    sig = (b32(r[0]) + b32((k + e * d) % N)).hex()
    if not verify(b32(pt[0]).hex(), msg, sig):
        raise RuntimeError("signature self-check failed")
    return sig


def verify(pub, msg, sig):
    x, r, s = int(pub, 16), int(sig[:64], 16), int(sig[64:], 16)
    if x >= P or r >= P or s >= N: return False
    y2 = (pow(x, 3, P) + 7) % P
    y = pow(y2, (P + 1) // 4, P)
    if y * y % P != y2: return False
    if y % 2: y = P - y
    e = int.from_bytes(tagged("BIP0340/challenge", b32(r) + b32(x) + msg), "big") % N
    pt = add(mul(G, s), mul((x, y), N - e))
    return pt is not None and pt[1] % 2 == 0 and pt[0] == r


# --- keys, tags, events -----------------------------------------------------
def parse_secret(text):
    """Hex or nsec -> int. The error never repeats the input."""
    text = text.strip()
    if re.fullmatch(r"[0-9a-fA-F]{64}", text):
        raw = bytes.fromhex(text)
    else:
        raw = nsec_bytes(text.lower())
    sk = int.from_bytes(raw, "big") if raw else 0
    if not 0 < sk < N:
        raise ValueError("not a valid private key (expected nsec1... or 64 hex characters)")
    return sk


def nsec_bytes(text):
    chars = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
    if not re.fullmatch("nsec1[%s]{58}" % chars, text): return None
    vals = [chars.index(c) for c in text[5:]]
    chk = 1
    for v in [ord(c) >> 5 for c in "nsec"] + [0] + [ord(c) & 31 for c in "nsec"] + vals:
        top = chk >> 25
        chk = (chk & 0x1FFFFFF) << 5 ^ v
        for i, g in enumerate((0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3)):
            if top >> i & 1: chk ^= g
    if chk != 1: return None
    n = 0
    for v in vals[:-6]: n = n << 5 | v
    return None if n & 15 else (n >> 4).to_bytes(32, "big")


def tag_digest(bot, conditions=""):
    return hashlib.sha256(("nostr:agent-auth:%s:%s" % (bot, conditions)).encode()).digest()


def make_tag(sk, bot):
    return json.dumps(["auth", pubkey(sk), "", sign(sk, tag_digest(bot))], separators=(",", ":"))


def check_tag(tag, bot, owner):
    """None when valid, else the reason. Accepts only what make_tag writes: no conditions,
    because a tag limited to some kinds would fail on every other event the bot sends."""
    try: t = json.loads(tag)
    except ValueError: return "not valid JSON"
    if not (isinstance(t, list) and len(t) == 4 and all(isinstance(v, str) for v in t) and t[0] == "auth"):
        return 'expected ["auth", owner, "", signature]'
    if not re.fullmatch("[0-9a-f]{64}", t[1]) or not re.fullmatch("[0-9a-f]{128}", t[3]):
        return "owner or signature is not lowercase hex"
    if t[1] != owner: return "signed by a different owner than OWNER"
    if t[1] == bot: return "a bot cannot own itself"
    if t[2]: return "conditions are not supported"
    if not verify(t[1], tag_digest(bot), t[3]): return "signature does not match this bot's key"
    return None


def event(sk, kind, tags, content=""):
    pub, now = pubkey(sk), int(time.time())
    body = json.dumps([0, pub, now, kind, tags, content], separators=(",", ":"), ensure_ascii=False)
    digest = hashlib.sha256(body.encode()).digest()
    return {"id": digest.hex(), "pubkey": pub, "created_at": now, "kind": kind,
            "tags": tags, "content": content, "sig": sign(sk, digest)}


def post(sk, relay, path, payload):
    url, body = relay.rstrip("/") + path, json.dumps(payload).encode()
    proof = event(sk, 27235, [["u", url], ["method", "POST"], ["nonce", secrets.token_hex(16)],
                              ["payload", hashlib.sha256(body).hexdigest()]])
    auth = "Nostr " + base64.b64encode(json.dumps(proof).encode()).decode()
    req = urllib.request.Request(url, body, {"Content-Type": "application/json", "Authorization": auth})
    try:
        with urllib.request.urlopen(req, timeout=20) as r: return json.load(r)
    except urllib.error.HTTPError as e:
        raise RuntimeError("relay said %s: %s" % (e.code, e.read(300).decode(errors="replace")))
    except (OSError, ValueError) as e:
        raise RuntimeError("relay request failed: %s" % e)


def find_record(sk, relay, owner, bot):
    found = post(sk, relay, "/query", [{"kinds": [30177], "authors": [owner], "#d": [bot], "limit": 1}])
    return found[0] if found else None


# --- config -----------------------------------------------------------------
def read_config(path):
    names = ("AGENT_NAME", "AGENT_KEY_FILE", "OWNER", "BUZZ_RELAY_URL")
    script = '. "$1" >/dev/null || exit 1; printf "\\0"; printf "%s\\0" ' + " ".join('"${%s:-}"' % n for n in names)
    out = subprocess.run(["bash", "-c", script, "claim", path], stdout=subprocess.PIPE, check=True).stdout
    return dict(zip(names, out.decode().split("\0")[1:]))


def write_config(path, tag):
    path = os.path.realpath(path)
    with open(path) as f: lines = f.read().splitlines()
    lines = [l for l in lines if not re.match(r"\s*(export\s+)?AGENT_AUTH_TAG=", l)]
    at = next((i + 1 for i, l in enumerate(lines) if re.match(r"\s*(export\s+)?OWNER=", l)), len(lines))
    lines.insert(at, "AGENT_AUTH_TAG='%s'" % tag)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "w") as f: f.write("\n".join(lines) + "\n")
        os.chmod(tmp, os.stat(path).st_mode & 0o777)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def claim(target):
    path = os.path.expanduser(target)
    if not os.path.isfile(path):
        path = os.path.expanduser("~/.buzz/agents/%s.env" % target)
    if not os.path.isfile(path):
        sys.exit("no config at %s - pass the path to the agent's .env file" % path)
    cfg = read_config(path)
    for k in ("AGENT_NAME", "AGENT_KEY_FILE", "OWNER"):
        if not cfg[k]: sys.exit("%s is not set in %s" % (k, path))
    name, owner = cfg["AGENT_NAME"], cfg["OWNER"].lower()
    relay = cfg["BUZZ_RELAY_URL"] or "http://localhost:3000"
    with open(os.path.expanduser(cfg["AGENT_KEY_FILE"])) as f: bot = pubkey(parse_secret(f.read()))

    print("Agent:  %s (%s)\nOwner:  %s\nRelay:  %s\nConfig: %s" % (name, bot, owner, relay, path))
    print("The relay records a bot's owner once and does not let it change.\n")
    if not sys.stdin.isatty(): sys.exit("run this in a terminal: it asks for your private key")
    sk = parse_secret(getpass.getpass("Your private key (nsec or hex, not shown; Ctrl-C to stop): "))
    if pubkey(sk) != owner: sys.exit("that key is not OWNER's key. Nothing was changed.")

    tag = make_tag(sk, bot)
    if find_record(sk, relay, owner, bot):
        print("ok  agent record already on the relay, left as it is")
    else:
        # owner-only matches the watcher: it answers OWNER and listed peers, nobody else.
        content = json.dumps({"name": name, "parallelism": 1, "respond_to": "owner-only"})
        post(sk, relay, "/events", event(sk, 30177, [["d", bot]], content))
        if not find_record(sk, relay, owner, bot):
            sys.exit("the relay took the agent record but does not return it. Config not changed.")
        print("ok  agent record published")
    write_config(path, tag)
    why = check_tag(tag, bot, owner)
    if why: sys.exit("tag check failed: " + why)
    print("ok  AGENT_AUTH_TAG written\n\nRestart %s's watcher to finish. It publishes the tag on the bot's profile." % name)


def main(argv):
    if len(argv) == 4 and argv[0] == "--check":
        sys.exit(check_tag(*argv[1:]))
    if len(argv) != 1 or argv[0].startswith("-"):
        sys.exit(__doc__)
    try: claim(argv[0])
    except KeyboardInterrupt: sys.exit("\nstopped")
    except (RuntimeError, ValueError, OSError, subprocess.CalledProcessError) as e: sys.exit("failed: %s" % e)


if __name__ == "__main__":
    main(sys.argv[1:])
