#!/usr/bin/env bash
# Always-on local CI daemon: watches the repo and re-runs scripts/ci/local-ci.sh
# whenever source changes settle. CI of record — GitHub Actions retired
# (owner decision 2026-12-09: all CI runs locally on the server).
# Genericized from handbook/scripts/ci/watch.sh.
#
# Usage:
#   scripts/ci/watch.sh start    # detach a daemon (survives this shell)
#   scripts/ci/watch.sh stop     # stop it
#   scripts/ci/watch.sh status   # daemon state + last run summary
#   scripts/ci/watch.sh logs     # tail the run log
#   scripts/ci/watch.sh run      # foreground loop (what start detaches)
#   scripts/ci/watch.sh once     # single run, then exit
set -u

# systemd services get a minimal environment — HOME may be unset (set -u safe)
# and PATH lacks the user tool dirs; normalize both so cargo/npm/gitleaks/
# zizmor resolve the same way they do in a login shell.
HOME="${HOME:-$(getent passwd "$(id -un)" | cut -d: -f6)}"
export HOME
export PATH="$HOME/.cargo/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
STATE="$ROOT/.local-ci"
mkdir -p "$STATE"
PIDFILE="$STATE/daemon.pid"
DAEMON_LOG="$STATE/daemon.log"
LATEST_LOG="$STATE/latest.log"
DAEMON_JSON="$STATE/daemon.json"
LOCAL_CI="$ROOT/scripts/ci/local-ci.sh"
DEBOUNCE_S=20
PERIODIC_S=86400   # daily re-verification even with no changes

# Watch only source trees that exist; generated output pruned so a run's own
# artifacts never re-trigger it.
WATCH_PATHS=()
for d in service collectors collectors-rs api-rs api crates src migrations \
         contract scripts web site content e2e .github/workflows; do
  [ -e "$ROOT/$d" ] && WATCH_PATHS+=("$d")
done
# always include top-level manifests
for f in Cargo.toml Cargo.lock package.json; do
  [ -f "$ROOT/$f" ] && WATCH_PATHS+=("$f")
done

prune_args() {
  echo \( -name target -o -name node_modules -o -name .nuxt -o -name .output \
    -o -name 'dist*' -o -name lcov.info -o -name 'crap_baseline.json' \
    -o -name '.nuxtrc' -o -name '.tmp-*' -o -name playwright-report -o -name test-results \
    -o -name '.local-ci' -o -name '.git' \
    -o -name '*.tsbuildinfo' \) -prune -o -type f -print
}

fingerprint() {
  {
    git rev-parse HEAD 2>/dev/null
    git status --porcelain 2>/dev/null | head -200
    find "${WATCH_PATHS[@]}" $(prune_args) -printf '%T@ %p\n' 2>/dev/null | sort
  } | md5sum | cut -d' ' -f1
}

is_running() {
  [ -f "$PIDFILE" ] || return 1
  local pid; pid="$(cat "$PIDFILE")"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && grep -q "watch.sh" "/proc/$pid/cmdline" 2>/dev/null
}

write_daemon_json() {
  local state="$1"; shift
  python3 - "$DAEMON_JSON" "$state" "$PIDFILE" "$LATEST_LOG" "$@" <<'PY'
import json, sys, os, time
path, state, pidfile, logfile = sys.argv[1:5]
extra = sys.argv[5:]
pid = None
try: pid = int(open(pidfile).read().strip())
except Exception: pass
data = {}
if os.path.exists(path):
    try: data = json.load(open(path))
    except Exception: data = {}
data.update({"state": state, "pid": pid, "log": logfile, "updated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())})
for kv in extra:
    k, _, v = kv.partition("=")
    data[k] = v
json.dump(data, open(path, "w"), indent=2)
PY
}

run_once() {
  local why="$1"
  # Serialize runs across daemon/manual invocations: a second trigger while
  # a run is in flight skips (the holder's run already covers the tree state;
  # the next fingerprint change re-triggers).
  exec 9>"$STATE/run.lock"
  if ! flock -n 9; then
    echo "[$(date -u +%FT%TZ)] run skipped (another run holds the lock): $why"
    return 0
  fi
  echo "[$(date -u +%FT%TZ)] run triggered: $why"
  write_daemon_json running "reason=$why"
  if "$LOCAL_CI" >"$LATEST_LOG" 2>&1; then
    write_daemon_json idle "last=PASS" "reason=$why"
    echo "[$(date -u +%FT%TZ)] PASS"
  else
    write_daemon_json idle "last=FAIL" "reason=$why"
    echo "[$(date -u +%FT%TZ)] FAIL — see $LATEST_LOG"
  fi
}

cmd_run() {
  echo $$ > "$PIDFILE"
  write_daemon_json idle "reason=daemon-start"
  run_once "daemon-start"
  local last_fp; last_fp="$(fingerprint)"
  local last_run=$SECONDS
  while true; do
    sleep "$DEBOUNCE_S"
    local fp; fp="$(fingerprint)"
    if [ "$fp" != "$last_fp" ]; then
      sleep "$DEBOUNCE_S"   # let changes settle
      fp="$(fingerprint)"
      if [ "$fp" != "$last_fp" ]; then
        last_fp="$fp"
        run_once "source-change"
        last_run=$SECONDS
      fi
    elif [ $(( SECONDS - last_run )) -ge "$PERIODIC_S" ]; then
      run_once "periodic-daily"
      last_run=$SECONDS
      last_fp="$(fingerprint)"
    fi
  done
}

cmd_start() {
  if is_running; then
    echo "local-ci daemon already running (pid $(cat "$PIDFILE"))"
    return 0
  fi
  setsid nohup "$0" run >>"$DAEMON_LOG" 2>&1 < /dev/null &
  echo $! > "$PIDFILE"
  echo "local-ci daemon started (pid $(cat "$PIDFILE"))"
  echo "  logs:    $DAEMON_LOG (daemon) / $LATEST_LOG (last run)"
  echo "  status:  scripts/ci/watch.sh status"
}

cmd_stop() {
  if is_running; then
    kill "$(cat "$PIDFILE")" && echo "stopped (pid $(cat "$PIDFILE"))"
    rm -f "$PIDFILE"
    write_daemon_json stopped
  else
    echo "not running"
  fi
}

cmd_status() {
  if is_running; then echo "daemon: running (pid $(cat "$PIDFILE"))"
  else echo "daemon: not running"; fi
  [ -f "$DAEMON_JSON" ] && cat "$DAEMON_JSON"
  if [ -f "$STATE/jobs.json" ]; then
    python3 - "$STATE/jobs.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(f"last run: {d.get('run')} @ {d.get('head')}")
for name, j in d.get("jobs", {}).items():
    r = f" — {j['reason']}" if j.get("reason") else ""
    print(f"  {name:16} {j['status']}{r}")
PY
  fi
}

cmd_logs() { tail -n "${1:-80}" "$LATEST_LOG" 2>/dev/null || echo "no run log yet"; }

case "${1:-}" in
  start)  cmd_start ;;
  stop)   cmd_stop ;;
  status) cmd_status ;;
  logs)   shift; cmd_logs "$@" ;;
  run)    cmd_run ;;
  once)   run_once "manual" ;;
  *) sed -n '2,16p' "$0"; exit 64 ;;
esac
