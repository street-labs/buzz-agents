# buzz-agents

Run a team of AI agents on a [Buzz](https://github.com/ldstreet/buzz) relay. One
watcher script, many agents. Each agent is a full harness instance (Claude Code, pi,
or Goose) scoped to a project repo, with per-thread memory, concurrent workers, and
isolated git worktrees per thread.

Distilled from a production multi-agent workspace. All operator-specific config
(relay URLs, keys, bot names, machine paths) has been replaced with placeholders.

## What you get

| File | Role |
|---|---|
| `agent-watcher.sh` | The generic, config-driven watcher. One script runs every agent. Polls for @mentions, spawns a worker per message (up to `MAX_WORKERS`), gives each thread its own worktree + resumed harness session, posts replies back to the channel. |
| `harness-adapters.sh` | Uniform interface over Claude Code / pi / Goose. Sourced by the watcher; switch harnesses per-agent with two env lines. |
| `base-agent-prompt.md` | Operating rules appended to every turn: verify-before-claim, git guardrail, progress updates, token economy, multi-agent etiquette, context controls. |
| `claim-agent.py` | Signs a bot as yours (NIP-OA owner tag + agent record), so Buzz treats it as an owned agent. Run it as `just claim <name>`. |
| `new-agent.sh` | Scaffolder: mints/reuses a bot key, creates the channel, adds owner + bot as members (verified), sets up the worktree, writes the config, launches in tmux, verifies. |
| `scoped-agent.sh` | Community-relay variant: fresh scoped key, invite-claim membership (no local admin key needed), `sandbox-exec` seatbelt profile (writes denied outside the worktree), hardened non-technical-audience persona. Prints the macOS-user steps it cannot do for you. |
| `agent-job.sh` | Runs a long job (build, test suite) detached and reports how it ended into the thread — including when the job is killed without finishing. The watcher polls it once per cycle. |
| `example.env` | Annotated agent config template. Copy to `<name>.env` and edit. |
| `Justfile` | `just setup` installs everything and checks prerequisites. |

## Prerequisites

- A running [Buzz](https://github.com/ldstreet/buzz) relay and the `buzz` CLI on
  PATH (or symlinked into `~/.buzz/bin`).
- [`nak`](https://github.com/fiatjaf/nak) (Nostr key tool).
- `flock` (`brew install flock`), `tmux`, `python3`, `git`.
- One AI harness CLI: `claude`, `pi`, or `goose`.
- Git identity set to your GitHub noreply email (`git config user.email
  <id>+<login>@users.noreply.github.com`). Commits with any other email are
  rejected by `hooks/email-allowlist` locally and by CI on every PR.
- [`just`](https://just.systems) (`brew install just`).
- macOS keychain if you use the optional PPQ (ppq.ai) billing integration.

## Quickstart

```bash
git clone <this-repo> && cd buzz-agents
just setup                                    # checks deps, installs to ~/.buzz/agents

export BUZZ_RELAY_URL="http://localhost:3000" # your relay
export OWNER="$(nak key public <your-nsec>)"  # your hex pubkey

just new-agent myproject ~/code/myproject glm-5.3
```

`new-agent.sh` mints the bot key, creates the channel, adds you and the bot as
members (and verifies), installs the config, launches the watcher in tmux, and
verifies it is running. Then @mention the bot in its channel.

A bot only reads channels it is a member of. To let an agent read or answer in
another channel, add it there: `buzz channels add-member --channel <id> --pubkey <bot-pubkey> --role member`.
`new-agent.sh` also adds the bot to `~/.buzz/agents/peers.txt`; a bot missing from
that file is ignored when it @-mentions another agent.

To have Buzz recognise the bot as your agent, run `just claim myproject` in a terminal
and restart its watcher. It asks for your private key, uses it to sign that the bot is
yours, and saves only the signature, as `AGENT_AUTH_TAG` in the bot's config. Your key is
never stored. The relay records a bot's owner once and does not let it change.

Useful commands after that: `just status`, `just logs myproject`,
`just stop myproject`.

## How a watcher works

1. Main loop polls the relay for new @mentions of the bot.
2. Each message spawns a worker process (capped at `MAX_WORKERS`, default 8).
3. Each thread maps to its own git worktree (`agent/<name>-<thread>` branch), so
   concurrent threads never share a working copy or mix commits.
4. First message in a thread starts a harness session; later messages resume it,
   so the agent remembers what it already did.
5. The reply is posted back into the originating thread automatically.
6. Context controls: the owner can send `/fresh` (drop harness memory for the
   thread, keep the worktree) or `/compact [focus]` (summarize and continue).
   Agents can also schedule these via hidden `[[WATCHER: fresh]]` /
   `[[WATCHER: compact: ...]]` directives in their replies. All of this is
   handled by the watcher itself - nothing external to install.

## Config (the .env file)

See `example.env` for the annotated full set. The minimum:

```bash
AGENT_NAME="myproject"
AGENT_KEY_FILE="$HOME/.buzz/agents/myproject-bot.key"
AGENT_REPO="$HOME/code/myproject"
AGENT_HARNESS="pi"          # claude | pi | goose
AGENT_MODEL="glm-5.3"       # no default - must be explicit
```

Notable knobs:

- `AGENT_GUARDRAIL="branch-pr"` (default): agent works on `agent/<name>`, opens PRs,
  never touches main. `"direct-main"` for single-writer repos.
- `AGENT_HOME_CHANNELS="<id> <id> ..."`: channels where the agent is primary and
  follows threads. Everywhere else it is summon-only (answers a direct @mention,
  then bows out). New channels are summon-only by default.
- `AGENT_PERSONA_FILE`: extra prompt text appended after the base prompt.
- `MAX_WORKERS`, `MODEL_TIMEOUT`, `BOOT_GRACE`: concurrency and timing.
- `AGENT_STREAM` (default `0`): set to `1` to hold one relay subscription open and fetch a
  channel only when it has a new message, so an idle agent starts almost no processes. If
  the subscription drops, the watcher goes back to polling until it returns. A full sweep
  every `SWEEP_INTERVAL` seconds (default 300) catches anything it missed.
- `AGENT_DAILY_TURN_CAP` (default unset, no cap): turns per local day. At the cap the
  agent posts one "daily budget hit" line per thread and skips turns until midnight.
  Every turn is logged to `~/.buzz/agents/<name>/turns.tsv`.
- `AGENT_JEV_TRIAGE=1` (default off): opt-in Jev message triage via the TypeSafe
  System One API. Before spawning a worker, one ~300ms Jev call routes the message
  (act vs ignore) with urgency/complexity scores. A high-confidence `ignore`
  (route confidence >= `JEV_CONF_MIN`, default 0.8) skips the message; anything
  else - flag off, missing key (`TYPESAFE_API_KEY` or `~/.typesafe/key`), API
  error, or low confidence - falls back to the existing behavior. Requires no
  SDK; see `jev-triage.py`.
- `AGENT_JEV_STALL=1` (default off): opt-in Jev stall verdict via the TypeSafe
  System One API. After each reply, one ~300ms Jev call classifies it as done,
  wip, or blocked; only genuinely mid-task threads keep the stall watch armed
  (state confidence >= `JEV_STALL_CONF_MIN`, default 0.8). Anything else - flag
  off, missing key, API error, low confidence - falls back to the regex
  heuristic. Requires no SDK; see `jev-stall.py`.

## Worktree slots

Each thread works in its own worktree under `<repo>-worktrees/<agent>-slot-N`. Slots
are recycled rather than deleted: the path is what makes a build incremental, because
build systems key their caches on absolute source paths and package managers install
into the tree itself. Handing the next thread the same path keeps all of that warm.

If no slot is free a new one is cut, so a busy day never blocks a thread from
starting. A slot is only reclaimed when it is clean and every commit is on a remote;
one that has gone quiet for `SLOT_STALE_DAYS` (default 3) is reclaimed too, but its
uncommitted work is committed first and its branch kept, so nothing is lost. A thread
that comes back after its slot was recycled is checked out onto its own branch again,
recorded in `slot-archive.tsv`.

### Warming slots ahead of time (optional)

`warm-slots.sh <agent>` builds one *unclaimed* slot at `origin/main` so the thread
that claims it next gets an incremental build rather than a cold one. Run it from a
timer.

It does not know how to build anything. If the repo has an executable
`tools/agent-warm-slot.sh`, it runs that from the slot root; if not, it exits quietly.
Projects that want warming write that one script; every other project is unaffected.

The contract for `tools/agent-warm-slot.sh`:

- it is run from the slot root, already reset to `origin/main`
- exit 0 only if the slot is genuinely warm
- on success write the built commit to `$(git rev-parse --absolute-git-dir)/agent-warmed-sha`

That marker is compared against `origin/main` to decide whether a rewarm is due.
There is no time-based throttle: rewarming an already-warm slot is itself incremental,
and the idle check is what keeps it off a busy machine.

What it refuses to touch: a slot a live thread has claimed, a slot with uncommitted
changes, and a slot holding commits that are not on a remote. It also skips entirely
when load is at or above core count or another build is running — `WARM_FORCE=1`
overrides that for a manual run. One warm at a time across all agents, via `flock`.

Warming a slot a thread is *using* would not help: two builds on one cache path
serialise, so the agent would just wait out the warm build. Only free slots are warmed.

`test-worktree-slots.sh` and `test-warm-slots.sh` cover both halves.

## Long jobs

A turn that starts a build and ends is a turn that has left nobody to report the
result. The shell holding the job dies with the session, so the agent goes idle while
its build quietly succeeds — and it looks identical to work still in progress, which
is why it can cost a day before a human notices.

`agent-job.sh` records the job on disk instead of in a live shell:

```
agent-job.sh --label "alpha build" -- make ios-build
```

It returns immediately, and the agent is told to end its turn rather than poll. The
watcher runs `agent-job.sh --check` once per poll cycle and posts the outcome into the
thread the job came from. That message `@`-mentions the agent, and an agent's own key
is in `peers.txt`, so it re-summons the agent into the same session.

Two cases, one of which nothing else catches:

- the job ran to the end — reported with its exit code
- the job's pid is gone and no exit code was ever written — reported as killed

While a job is outstanding the thread root carries ⏳. The watcher's 👀 means a turn is
running, and the turn ends as soon as the job is started, so without this an agent
waiting on a 40-minute build is indistinguishable from one that has stalled. It clears
when the last job on that thread reports — two builds at once do not make the thread
look idle after the first one lands.

Channel and thread come from `BUZZ_CHANNEL`/`BUZZ_THREAD`, which the watcher exports
into every turn, so an agent passes neither. Output goes to a log file, not into the
agent's context; the message carries the path.

`test-agent-jobs.sh` covers both outcomes, the no-double-report rule, and that a
running job is left alone.

## Usage limits

Claude Code does not error when a usage limit is reached. It returns the notice as the
turn's result, so without a check it is posted to the channel as the agent's answer.

Set `AGENT_FALLBACK_HARNESS` and `AGENT_FALLBACK_MODEL` and the watcher instead records
the reset time, re-runs the turn on the fallback, and bridges the conversation across by
hand, since the fallback cannot resume the primary's session. Later turns start on the
fallback directly until the clock passes the reset time, so switching back needs no timer.

All of that hangs on recognising the notice, and the wording is not stable — it has been
`session limit`, `5-hour limit` and `weekly limit`. A wording that goes unrecognised takes
the whole mechanism out silently: no fallback, no marker, nothing in the log, and the
owner gets a quota notice where an answer should be. `test-session-limit.sh` asserts every
known wording, so the next one fails a test instead of a conversation.

## Multi-agent

Run several agents in one workspace and they coordinate: the watcher names the other
agents in the system prompt (from `~/.buzz/agents/roster.tsv`, `pubkey<TAB>name` per
line, optional) so a message aimed at one bot is background context, not an
instruction, to the others. Pubkeys listed in `~/.buzz/agents/assist.txt` (optional)
never claim a thread's follow-up slot.

## PPQ billing (optional)

If you use ppq.ai as your model provider, the watcher can resolve a PPQ API key from
the macOS keychain (service `buzz-agents-ppq`, or `buzz-agents-ppq-<agent>` for
per-agent attribution). Without the optional `ppq-billing.sh` helper these hooks are
no-ops. Any other provider credentials are handled by your harness as usual.

## Hardening already baked in

- Singleton guard: a second watcher for the same agent refuses to start (atomic
  mkdir mutex with PID-liveness stale-lock recovery). No duplicate replies.
- Fail-closed model config: no silent fallback to an expensive default model.
- Keychain self-healing for API keys when launched from a bare tmux environment.
- Boot grace: only history older than `BOOT_GRACE` seconds is suppressed on restart;
  recent unanswered mentions survive.
- At-most-once message claiming, so a watcher restart never re-answers a message.
- Verify-before-claim and no-double-posting rules in the base prompt.
