#!/usr/bin/env bash
# buzz-agents task coordinator: durable task graph in SQLite with race-free
# claims via flock. Stock Buzz relay; task state lives here, and the
# coordinator agent mirrors summaries into channels itself.
# Usage: TASK_DB=<path> TASK_ACTOR=<name> task.sh <command> ...
# Run: bash test-task.sh
set -euo pipefail

TASK_DB="${TASK_DB:-$HOME/.buzz/tasks.db}"
LEASE_SECONDS="${LEASE_SECONDS:-3600}"
LOCK="${TASK_DB}.lock"
ACTOR="${TASK_ACTOR:-$(id -un)}"

die() { echo "error: $*" >&2; exit 1; }

init() {
  mkdir -p "$(dirname "$TASK_DB")"
  sqlite3 "$TASK_DB" '
    CREATE TABLE IF NOT EXISTS tasks(
      id TEXT PRIMARY KEY, title TEXT NOT NULL, status TEXT NOT NULL,
      assignee TEXT, parent TEXT, lease_until INTEGER, result TEXT,
      created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS deps(
      task_id TEXT NOT NULL REFERENCES tasks(id),
      needs_id TEXT NOT NULL REFERENCES tasks(id),
      PRIMARY KEY(task_id, needs_id));'
}

# Every mutation runs under flock so concurrent claims on one machine serialize.
sql() { flock "$LOCK" sqlite3 "$TASK_DB" "$1"; }

# q <string>: single-quoted SQL literal
q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }  # sqlite string literal: double embedded quotes

now() { date +%s; }

get() { sql "SELECT $1 FROM tasks WHERE id=$(q "$2");"; }

cmd_create() {
  local title="$1"; shift
  local needs="" parent=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --needs) needs="$2"; shift 2 ;;
      --parent) parent="$2"; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done
  local id ts
  id="t$(date +%s)-$RANDOM$RANDOM"
  ts="$(now)"
  sql "INSERT INTO tasks VALUES($(q "$id"),$(q "$title"),'ready',NULL,$( [ -n "$parent" ] && q "$parent" || echo NULL),NULL,NULL,$ts,$ts);"
  local n
  for n in ${needs//,/ }; do sql "INSERT INTO deps VALUES($(q "$id"),$(q "$n"));"; done
  echo "$id"
}

# <id> [assignee]: atomic claim. Fails if held by a live lease; an expired
# lease is taken over (lazy expiry).
cmd_claim() {
  local id="$1" assignee="${2:-$ACTOR}"
  flock "$LOCK" bash -c '
    db="$1"; id="$2"; assignee="$3"; lease="$4"
    status=$(sqlite3 "$db" "SELECT status FROM tasks WHERE id='"'"'"$id"'"'"'")
    [ -n "$status" ] || { echo "error: no such task $id" >&2; exit 1; }
    if [ "$status" = claimed ]; then
      [ "$(date +%s)" -lt "$(sqlite3 "$db" "SELECT COALESCE(lease_until,0) FROM tasks WHERE id='"'"'"$id"'"'"'")" ] \
        && { echo "error: task already claimed (lease live)" >&2; exit 1; }
    elif [ "$status" != ready ]; then
      echo "error: task is $status, not claimable" >&2; exit 1
    fi
    open=$(sqlite3 "$db" "SELECT COUNT(*) FROM deps d JOIN tasks t ON t.id=d.needs_id WHERE d.task_id='"'"'"$id"'"'"' AND t.status NOT IN ('"'"'completed'"'"','"'"'canceled'"'"')")
    [ "$open" -eq 0 ] || { echo "error: blocked by $open incomplete prerequisite(s)" >&2; exit 1; }
    sqlite3 "$db" "UPDATE tasks SET status='"'"'claimed'"'"', assignee='"'"'"$assignee"'"'"', lease_until=$(( $(date +%s) + lease )) WHERE id='"'"'"$id"'"'"'"
    echo "claimed $id by $assignee"
  ' _ "$TASK_DB" "$id" "$assignee" "$LEASE_SECONDS"
}

# <id> [assignee]: extend the lease; holder only.
cmd_renew() {
  local id="$1" assignee="${2:-$ACTOR}"
  flock "$LOCK" bash -c '
    db="$1"; id="$2"; assignee="$3"; lease="$4"
    row=$(sqlite3 "$db" "SELECT status||\"|\"||COALESCE(assignee,\"NULL\") FROM tasks WHERE id='"'"'"$id"'"'"'")
    [ -n "$row" ] || { echo "error: no such task $id" >&2; exit 1; }
    [ "${row%%|*}" = claimed ] || { echo "error: task not claimed" >&2; exit 1; }
    [ "${row#*|}" = "$assignee" ] || { echo "error: claimed by ${row#*|}, not $assignee" >&2; exit 1; }
    sqlite3 "$db" "UPDATE tasks SET lease_until=$(( $(date +%s) + lease )) WHERE id='"'"'"$id"'"'"'"
    echo "renewed $id for $assignee"
  ' _ "$TASK_DB" "$id" "$assignee" "$LEASE_SECONDS"
}

# <id> <to> [result]: shared transition. Claimed tasks require the holder.
cmd_set() {
  local id="$1" to="$2" result="${3:-}"
  local update="UPDATE tasks SET status=$(q "$to"), lease_until=NULL, result=COALESCE(NULLIF($(q "$result"),''), result) WHERE id=$(q "$id");"  # built with q: safe for spaces/quotes
  flock "$LOCK" bash -c '
    db="$1"; update="$2"; actor="$3"; id="$4"; to="$5"
    status=$(sqlite3 "$db" "SELECT status FROM tasks WHERE id='"'"'"$id"'"'"'")
    [ -n "$status" ] || { echo "error: no such task $id" >&2; exit 1; }
    if [ "$status" = claimed ]; then
      holder=$(sqlite3 "$db" "SELECT COALESCE(assignee,\"\") FROM tasks WHERE id='"'"'"$id"'"'"'")
      [ "$holder" = "$actor" ] || { echo "error: claimed by ${holder:-<none>}, not $actor" >&2; exit 1; }
    fi
    sqlite3 "$db" "$update"
    echo "$id -> $to"
  ' _ "$TASK_DB" "$update" "$ACTOR" "$id" "$to"
}

cmd_list() {
  local scope="${1:-open}"
  case "$scope" in
    all) sql "SELECT id,status,COALESCE(assignee,'-'),COALESCE(lease_until,'-'),substr(title,1,60) FROM tasks ORDER BY created_at;" ;;
    get) sql "SELECT id,status,assignee,parent,result,substr(title,1,60) FROM tasks WHERE id=$(q "${2:?id required}");" ;;
    *) sql "SELECT id,status,COALESCE(assignee,'-'),substr(title,1,60) FROM tasks WHERE status NOT IN ('completed','canceled','failed') ORDER BY created_at;" ;;
  esac
}

init
case "${1:-}" in
  create) shift; cmd_create "$@" ;;
  claim) shift; cmd_claim "$@" ;;
  renew) shift; cmd_renew "$@" ;;
  complete) shift; cmd_set "$1" completed "${2:-}" ;;
  fail) shift; cmd_set "$1" failed "${2:-}" ;;
  block) shift; cmd_set "$1" blocked "${2:-}" ;;
  ready) shift; cmd_set "$1" ready ;;
  list) shift; cmd_list "$@" ;;
  get) shift; cmd_list get "$@" ;;
  *) echo "usage: task.sh create|claim|renew|complete|fail|block|ready|list|get" >&2; exit 1 ;;
esac
