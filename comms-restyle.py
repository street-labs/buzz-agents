#!/usr/bin/env python3
"""Comms layer: optional restyle of an agent's final message draft.

Pipeline: factual driver draft (+ bounded recent thread) -> decision gate
(trivial ack? skip) -> restyler (per-agent persona, facts preserved). The
watcher posts the returned text instead of the raw draft. Fail-open contract:
ANY problem (flag off, no key/endpoint, timeout, malformed output, low
confidence, missing facts in the rewrite) prints a JSON verdict with
"restyled": null and the watcher posts the raw draft exactly once, unchanged.
This script never sends anything and never drops a reply.

Usage:
    comms-restyle.py <draft> [thread-json | -]

    <thread-json>  optional JSON array of recent thread messages (as returned
                   by `buzz messages get`); "-" reads it from stdin (large
                   payloads exceed the argv limit). Bounded internally.

    <thread-json>  optional JSON array of recent thread messages (as returned
                   by `buzz messages get`); bounded internally, oldest kept
                   out first.

Config via env:
    COMMS_MODE              "local" | "hosted" (off is decided by the watcher)
    COMMS_GATE_URL          gate endpoint. local -> default: the TypeSafe
                            SystemOne endpoint. hosted -> required
                            (OpenAI-compatible chat/completions).
    COMMS_GATE_MODEL        model name for the gate (local: default jev-latest)
    COMMS_RESTYLE_URL       required. OpenAI-compatible .../chat/completions.
    COMMS_RESTYLE_MODEL     required. model name for the restyler.
    COMMS_PERSONA_FILE      optional persona/prompt text for the restyler.
    COMMS_CONF_MIN          min gate confidence to restyle (default 0.7)
    COMMS_TIMEOUT           seconds per HTTP call (default 20)
    COMMS_THREAD_MAX        max chars of thread context (default 4000)
    COMMS_API_KEY           gate key; falls back to TYPESAFE_API_KEY or
                            ~/.typesafe/key for the local SystemOne gate.
    COMMS_RESTYLE_KEY       restyler key (default: COMMS_API_KEY)

Output (single JSON line on stdout, always, exit 0 unless truly broken):
    {"restyled": "<text>" | null, "skip": bool, "reason": str,
     "latency_ms": int, "model": str}

skip=true means the gate judged a trivial ack: post the raw draft as-is.
restyled=null with skip=false means fail-open: post the raw draft as-is.
"""
import json
import os
import re
import sys
import time
import urllib.request

SYSTEMONE_ENDPOINT = os.environ.get("TYPESAFE_API_URL", "https://api.typesafe.ai/v1/systemone")
CONF_MIN = float(os.environ.get("COMMS_CONF_MIN", "0.7"))
TIMEOUT = float(os.environ.get("COMMS_TIMEOUT", "20"))
THREAD_MAX = int(os.environ.get("COMMS_THREAD_MAX", "4000"))

GATE_PROMPT = (
    "You are the send gate for an AI agent's drafted chat reply in a work "
    "channel. Classify the draft: a TRIVIAL ack is a bare acknowledgement with "
    "no information (\"on it\", \"done\", \"thanks\", a single reaction-grade "
    "line). Everything else - status, findings, questions, plans, code, "
    "numbers - is SUBSTANTIVE and should be restyled. When unsure, choose "
    "substantive."
)

PRESERVE_PROMPT = (
    "Restyle the draft reply below for its persona. Hard rules: keep the "
    "channel language plain and direct; preserve EVERY fact, number, URL, "
    "identifier, file path, and requested action exactly as written; invent "
    "nothing - no new status, claims, or commitments; do not add or remove "
    "meaning; keep @mentions and markdown structure. If the draft is already "
    "fine, return it unchanged."
)


def out(restyled, skip, reason, latency_ms=0, model=""):
    print(json.dumps({"restyled": restyled, "skip": skip, "reason": reason,
                      "latency_ms": latency_ms, "model": model}))
    sys.exit(0)


def key_for(env_name, fallback_file):
    key = os.environ.get(env_name, "")
    if not key and fallback_file:
        kf = os.path.expanduser(fallback_file)
        if os.path.exists(kf):
            key = open(kf).read().strip()
    return key


def post_json(url, body, key):
    req = urllib.request.Request(
        url, data=json.dumps(body).encode(), method="POST",
        headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
        return json.load(r)


def openai_chat(url, model, system, user, key):
    """OpenAI-compatible chat completion -> content string."""
    data = post_json(url, {
        "model": model,
        "messages": [{"role": "system", "content": system},
                     {"role": "user", "content": user}],
    }, key)
    content = data["choices"][0]["message"]["content"]
    if not isinstance(content, str) or not content.strip():
        raise ValueError("empty completion")
    return content.strip()


def thread_text(raw):
    """Bounded plain-text rendering of the recent thread (newest last)."""
    if not raw:
        return ""
    try:
        msgs = json.loads(raw)
        lines = []
        for m in msgs[-20:]:
            who = m.get("author_name") or m.get("pubkey", "?")
            body = (m.get("content") or "").strip()
            if body:
                lines.append(f"{who}: {body}")
        text = "\n".join(lines)
    except Exception:
        text = raw if isinstance(raw, str) else ""
    return text[-THREAD_MAX:]


def gate_local(draft, thread):
    """TypeSafe SystemOne gate (the clef-flash endpoint). Returns (skip, conf)."""
    key = key_for("COMMS_API_KEY", "~/.typesafe/key")
    if not key:
        raise RuntimeError("no SystemOne key")
    state = f"draft reply:\n{draft}"
    if thread:
        state += f"\n\nrecent thread (newest last):\n{thread}"
    questions = {"trivial": {
        "type": "choice",
        "instructions": GATE_PROMPT,
        "criteria": {
            "trivial": "bare acknowledgement or thanks with no information",
            "substantive": "carries status, findings, questions, plans, code, or numbers",
        },
    }}
    data = post_json(SYSTEMONE_ENDPOINT, {"state": state, "model": "jev-latest",
                                          "questions": questions}, key)
    a = data["answers"]["trivial"]
    return a["choice"] == "trivial", float(a["confidence"])


def gate_hosted(draft, thread, url, model, key):
    """OpenAI-compatible gate. Returns (skip, conf) parsed from strict JSON."""
    user = f"{GATE_PROMPT}\n\nReply with ONLY a JSON object: " \
           f'{{"verdict":"trivial"|"substantive","confidence":0.0-1.0}}\n\ndraft:\n{draft}'
    if thread:
        user += f"\n\nrecent thread (newest last):\n{thread}"
    content = openai_chat(url, model, "You are a strict classifier.", user, key)
    m = re.search(r"\{.*\}", content, re.S)
    v = json.loads(m.group(0))
    verdict = v["verdict"]
    conf = float(v["confidence"])
    if verdict not in ("trivial", "substantive"):
        raise ValueError(f"bad gate verdict {verdict!r}")
    return verdict == "trivial", conf


def main():
    t0 = time.time()
    draft = sys.argv[1] if len(sys.argv) > 1 else ""
    raw = sys.argv[2] if len(sys.argv) > 2 else ""
    if raw == "-":
        raw = sys.stdin.read()
    thread = thread_text(raw)
    mode = os.environ.get("COMMS_MODE", "")
    restyle_url = os.environ.get("COMMS_RESTYLE_URL", "")
    restyle_model = os.environ.get("COMMS_RESTYLE_MODEL", "")
    if not draft.strip():
        out(None, True, "empty draft")
    if mode not in ("local", "hosted"):
        out(None, False, f"bad mode {mode!r}")
    if not restyle_url or not restyle_model:
        out(None, False, "restyle endpoint/model not configured")

    # Gate: skip only high-confidence trivial acks.
    try:
        if mode == "local":
            skip, conf = gate_local(draft, thread)
            model = "jev-latest"
        else:
            g_url = os.environ.get("COMMS_GATE_URL", "")
            g_model = os.environ.get("COMMS_GATE_MODEL", "")
            if not g_url or not g_model:
                out(None, False, "hosted gate endpoint/model not configured")
            g_key = key_for("COMMS_API_KEY", "")
            skip, conf = gate_hosted(draft, thread, g_url, g_model, g_key)
            model = g_model
        if skip and conf >= CONF_MIN:
            out(None, True, f"trivial ack (conf {conf:.2f})",
                int((time.time() - t0) * 1000), model)
        if conf < CONF_MIN:
            out(None, False, f"gate confidence {conf:.2f} < {CONF_MIN}",
                int((time.time() - t0) * 1000), model)
    except Exception as e:
        out(None, False, f"gate failed: {e}", int((time.time() - t0) * 1000))

    # Restyle.
    persona = ""
    pf = os.environ.get("COMMS_PERSONA_FILE", "")
    if pf and os.path.exists(pf):
        persona = open(pf).read().strip() + "\n\n"
    r_key = key_for("COMMS_RESTYLE_KEY", "") or key_for("COMMS_API_KEY", "")
    try:
        restyled = openai_chat(restyle_url, restyle_model,
                               persona + PRESERVE_PROMPT,
                               f"recent thread (newest last):\n{thread or '(none)'}"
                               f"\n\ndraft reply:\n{draft}", r_key)
    except Exception as e:
        out(None, False, f"restyle failed: {e}", int((time.time() - t0) * 1000),
            restyle_model)

    # Fact preservation: every URL and @mention in the draft must survive.
    tokens = set(re.findall(r"https?://\S+|@[A-Za-z0-9_\-.]+", draft))
    missing = [t for t in tokens if t not in restyled]
    if missing:
        out(None, False, f"restyle dropped facts: {missing[:3]}",
            int((time.time() - t0) * 1000), restyle_model)
    if restyled == draft:
        out(None, False, "restyle was a no-op", int((time.time() - t0) * 1000),
            restyle_model)
    out(restyled, False, "ok", int((time.time() - t0) * 1000), restyle_model)


if __name__ == "__main__":
    main()
