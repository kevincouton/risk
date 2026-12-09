#!/usr/bin/env bash
# Generic local CI battery — CI of record, runs natively (no containers, no
# GitHub Actions). Derived from handbook/scripts/ci/local-ci.sh (2026-12-09)
# and generalized to auto-detect repo shape:
#   rust dirs    service/ collectors/ collectors-rs/ api-rs/ crates/ or root Cargo.toml
#   web          web/ with package.json (npm ci cached, check/test/build scripts)
#   contract     contract/verify.py + service release binary (handbook-style)
#   security     cargo deny (hard: bans/licenses/sources; warn: advisories),
#                cargo audit (warn), npm audit (warn)
#   secrets      gitleaks (git history + working tree)
#   zizmor       GitHub Actions static audit (SKIP when no workflows)
#
# Usage (from anywhere):
#   scripts/ci/local-ci.sh                 # all detected jobs except e2e
#   scripts/ci/local-ci.sh --job rust-service --job web   # selected jobs
# Env:
#   FORCE_NPM_CI=1    run `npm ci` even when the lockfile is unchanged
#   CI_STATUS_FILE    where the jobs JSON is written (default <repo>/.local-ci/jobs.json)
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

WANTED=""
while [ $# -gt 0 ]; do
  case "$1" in
    --job)  WANTED="${WANTED:+$WANTED,}$2"; shift ;;
    --jobs) WANTED="${WANTED:+$WANTED,}$2"; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
  shift
done

# Repo-local overrides: env (DATABASE_URL, SQLX_OFFLINE, CONTRACT_BIN, ...) and
# service dependencies. services-start.sh is SOURCED so its exports apply to
# all jobs; services-stop.sh runs on exit.
[ -f "$ROOT/scripts/ci/local-ci.env" ] && . "$ROOT/scripts/ci/local-ci.env"
CI_SERVICES_STARTED=0
if [ -x "$ROOT/scripts/ci/services-start.sh" ]; then
  . "$ROOT/scripts/ci/services-start.sh" && CI_SERVICES_STARTED=1
fi
ci_cleanup() {
  [ "$CI_SERVICES_STARTED" = 1 ] && [ -x "$ROOT/scripts/ci/services-stop.sh" ] && \
    "$ROOT/scripts/ci/services-stop.sh" || true
}
trap ci_cleanup EXIT

STATE_DIR="$ROOT/.local-ci"
mkdir -p "$STATE_DIR"
STATUS_FILE="${CI_STATUS_FILE:-$STATE_DIR/jobs.json}"
RUN_TS="$(date -u +%Y%m%dT%H%M%SZ)"

# ---------------------------------------------------------------- results ----
declare -A RESULT REASON DURATION
JOB_ORDER=()

record() { RESULT[$1]="$2"; REASON[$1]="${3:-}"; DURATION[$1]="$SECONDS"; }

run_step() { # label cmd...
  local label="$1"; shift
  echo "── $label"
  if "$@"; then echo "   ok"; return 0
  else echo "   FAILED (exit $?)"; return 1; fi
}

run_job() { # name hard|warn fn
  local name="$1" severity="$2" fn="$3"
  echo
  echo "═══════════════════════════════════════════════════════════════════"
  echo "job: $name ($severity)"
  echo "═══════════════════════════════════════════════════════════════════"
  SECONDS=0
  if "$fn"; then record "$name" "PASS" ""
  else
    local rc=$?
    if [ "$rc" = 2 ]; then
      record "$name" "SKIP" "tool or component missing"
    elif [ "$severity" = warn ]; then
      record "$name" "WARN" "exit $rc (continue-on-error)"
    else
      record "$name" "FAIL" "exit $rc"
    fi
  fi
  echo "job $name: ${RESULT[$name]} in ${DURATION[$name]}s"
}

# ---------------------------------------------------------------- helpers ----
free_port() {
  local p
  for p in $(seq "$1" $(( "$1" + 40 ))); do
    if ! ss -tln 2>/dev/null | grep -qE "[.:]$p[[:space:]]"; then echo "$p"; return 0; fi
  done
  echo ""
}

sync_dist() {
  if [ -L "$ROOT/web/dist" ]; then return 0; fi
  if [ ! -e "$ROOT/web/dist" ]; then ln -sfn .output/public "$ROOT/web/dist"; return 0; fi
  rsync -a --delete "$ROOT/web/.output/public/" "$ROOT/web/dist/"
}

has_script() { # package.json-dir script-name
  python3 -c "import json,sys; d=json.load(open('$1/package.json')); sys.exit(0 if '$2' in d.get('scripts',{}) else 1)" 2>/dev/null
}

# ------------------------------------------------------------- shape detect --
RUST_DIRS=()
for d in service collectors collectors-rs api-rs; do
  [ -f "$ROOT/$d/Cargo.toml" ] && RUST_DIRS+=("$d")
done
ROOT_RUST=0
if [ -f "$ROOT/Cargo.toml" ] || [ -d "$ROOT/crates" ]; then ROOT_RUST=1; fi
HAS_WEB=0; [ -f "$ROOT/web/package.json" ] && HAS_WEB=1
GO_DIRS=()
for d in api; do
  [ -f "$ROOT/$d/go.mod" ] && GO_DIRS+=("$d")
done
HAS_CONTRACT=0; [ -f "$ROOT/contract/verify.py" ] && HAS_CONTRACT=1

# ------------------------------------------------------------------ jobs ----
rust_job_for() { # dir — echoes a function body via eval
  local d="$1"
  eval "job_rust_${d//-/_}() {
    ( cd '$d' && \
      run_step 'cargo fmt --all -- --check' cargo fmt --all -- --check && \
      run_step 'cargo clippy --workspace --all-targets -- -D warnings' cargo clippy --workspace --all-targets -- -D warnings && \
      run_step 'cargo test --workspace' cargo test --workspace \
    )
  }"
}

job_rust_root() {
  ( run_step 'cargo fmt --all -- --check' cargo fmt --all -- --check && \
    run_step 'cargo clippy --workspace --all-targets -- -D warnings' cargo clippy --workspace --all-targets -- -D warnings && \
    run_step 'cargo test --workspace' cargo test --workspace \
  )
}

job_go_api() {
  ( cd api && \
    run_step "go build ./..." go build ./... && \
    run_step "go vet ./..." go vet ./... && \
    run_step "go test -race ./..." go test -race ./... && \
    run_step "go test -tags=integration ./..." go test -tags=integration ./... \
  )
}

job_web() {
  ( cd web && \
    { if [ "${FORCE_NPM_CI:-0}" != 1 ] && [ -f node_modules/.package-lock.json ] \
         && [ ! package-lock.json -nt node_modules/.package-lock.json ]; then
        echo "── npm ci (skipped: node_modules matches package-lock; FORCE_NPM_CI=1 to force)"
      else
        run_step "npm ci" npm ci
      fi; } && \
    { if has_script . check; then run_step "npm run check" npm run check
      elif has_script . lint; then run_step "npm run lint" npm run lint
      elif npx --no-install vp --version >/dev/null 2>&1; then run_step "npx vp check" npx vp check
      else echo "── no check/lint script (skip)"; fi; } && \
    { if has_script . test; then run_step "npm test" npm test
      else echo "── no test script (skip)"; fi; } && \
    { if has_script . build; then
        run_step "npm run build" npm run build && \
        { [ -d .output/public ] && run_step "sync .output/public → dist" sync_dist || true; }
      else echo "── no build script (skip)"; fi; } \
  )
}

job_security() {
  local ok=0 ran=1
  for d in "${RUST_DIRS[@]:-}" .; do
    [ "$d" = "." ] && [ "$ROOT_RUST" = 0 ] && continue
    [ -n "$d" ] || continue
    [ -f "$ROOT/$d/deny.toml" ] || continue
    ran=0
    ( cd "$d" && run_step "cargo deny check bans licenses sources" \
        cargo deny check bans licenses sources ) || ok=1
    ( cd "$d" && run_step "cargo deny check advisories (warn-only)" \
        cargo deny check advisories ) || echo "   WARN (continue-on-error)"
  done
  for d in "${RUST_DIRS[@]:-}" .; do
    [ "$d" = "." ] && [ "$ROOT_RUST" = 0 ] && continue
    [ -n "$d" ] || continue
    [ -f "$ROOT/$d/Cargo.toml" ] || continue
    ran=0
    ( cd "$d" && { [ -f Cargo.lock ] || cargo generate-lockfile >/dev/null 2>&1; } && \
      run_step "cargo audit (warn-only)" cargo audit ) || echo "   WARN (continue-on-error)"
  done
  if [ "$HAS_WEB" = 1 ]; then
    ran=0
    ( cd web && run_step "npm audit --audit-level=high (warn-only)" \
        npm audit --audit-level=high ) || echo "   WARN (continue-on-error)"
  fi
  [ "$ran" = 1 ] && { echo "no rust/web components — SKIP"; return 2; }
  return $ok
}

job_secrets() {
  if command -v gitleaks >/dev/null 2>&1; then
    # dir scan uses a shared allowlist for build/dependency trees (target/,
    # node_modules, ...) whose fixture keys are false positives; history
    # scan stays unfiltered. A repo-local .gitleaks.toml wins if present.
    local cfg="/root/templates/local-ci/gitleaks.toml"
    [ -f "$ROOT/.gitleaks.toml" ] && cfg="$ROOT/.gitleaks.toml"
    run_step "gitleaks git (committed history)" gitleaks git --no-banner . && \
    run_step "gitleaks dir (working tree, allowlisted build trees)" \
      gitleaks dir --no-banner --config "$cfg" .
  else
    echo "gitleaks not installed — SKIP"; return 2
  fi
}

job_zizmor() {
  if ! ls .github/workflows/*.yml .github/workflows/*.yaml >/dev/null 2>&1; then
    echo "no GitHub workflows — SKIP"; return 2
  fi
  if command -v zizmor >/dev/null 2>&1; then
    run_step "zizmor ." zizmor .
  else
    echo "zizmor not installed — SKIP"; return 2
  fi
}

job_contract() {
  local port b bin=""
  port="$(free_port 18113)"
  [ -n "$port" ] || { echo "no free port in 18113.. — FAILED"; return 1; }
  # binary name differs per repo (server, api, ...) — override with
  # CONTRACT_BIN=<name>; otherwise auto-detect common names.
  for b in "${CONTRACT_BIN:-}" server api; do
    [ -n "$b" ] && [ -x "service/target/release/$b" ] && { bin="$b"; break; }
  done
  if [ -z "$bin" ]; then
    ( cd service && run_step "cargo build --release" cargo build --release ) || return 1
    for b in "${CONTRACT_BIN:-}" server api; do
      [ -n "$b" ] && [ -x "service/target/release/$b" ] && { bin="$b"; break; }
    done
  fi
  [ -n "$bin" ] || { echo "no release binary (server/api) — FAILED"; return 1; }
  run_step "contract/verify.py --binary $bin --port $port" \
    python3 contract/verify.py --binary "$ROOT/service/target/release/$bin" \
      --port "$port" --target rust
}

# ------------------------------------------------------------------ main ----
JOBS=""
for d in "${RUST_DIRS[@]:-}"; do
  [ -n "$d" ] || continue
  rust_job_for "$d"
  JOBS="$JOBS rust-${d//-/_}"
done
[ "$ROOT_RUST" = 1 ] && JOBS="$JOBS rust-root"
[ "${#GO_DIRS[@]}" -gt 0 ] && JOBS="$JOBS go-api"
[ "$HAS_WEB" = 1 ] && JOBS="$JOBS web"
JOBS="$JOBS security secrets zizmor"
[ "$HAS_CONTRACT" = 1 ] && JOBS="$JOBS contract"
JOBS="$(echo $JOBS)"  # normalize whitespace

# CI_SKIP_JOBS (space-separated, via scripts/ci/local-ci.env) drops jobs —
# e.g. a contract suite the rust target cannot run yet.
for sj in ${CI_SKIP_JOBS:-}; do
  JOBS=$(echo " $JOBS " | sed "s/ $sj / /g")
done
JOBS=$(echo $JOBS)

if [ -n "$WANTED" ]; then
  JOBS=""
  IFS=',' read -ra _w <<< "$WANTED"
  for j in "${_w[@]}"; do JOBS="$JOBS $j"; done
fi

echo "local-ci: detected jobs →$JOBS"

for j in $JOBS; do
  fn="job_${j//-/_}"
  if ! declare -F "$fn" >/dev/null; then echo "unknown job: $j" >&2; exit 64; fi
  sev=hard
  case "$j" in secrets|zizmor) sev=warn ;; esac
  run_job "$j" "$sev" "$fn"
done

# ------------------------------------------------------------ status file ----
# Written from bash directly (portable, no jq dependency); FAIL → overall 1.
overall=0
tmp="$STATUS_FILE.tmp"
{
  echo "{"
  echo "  \"run\": \"$RUN_TS\","
  echo "  \"head\": \"$(git rev-parse --short HEAD 2>/dev/null || echo '?')\","
  echo "  \"jobs\": {"
  first=1
  for j in $JOBS; do
    st="${RESULT[$j]:-SKIP}"; rs="${REASON[$j]:-}"; du="${DURATION[$j]:-0}"
    case "$st" in FAIL) overall=1 ;; SKIP|"") st="SKIP"; rs="tool or component missing" ;; esac
    [ $first = 0 ] && echo ","
    first=0
    printf '    "%s": {"status": "%s", "duration_s": %s, "reason": "%s"}' \
      "$j" "$st" "$du" "$(echo "$rs" | tr -d '"')"
  done
  echo
  echo "  }"
  echo "}"
} > "$tmp"
mv "$tmp" "$STATUS_FILE"

echo
echo "═══════════════════════════════════════════════════════════════════"
for j in $JOBS; do printf '%-16s %s\n' "$j" "${RESULT[$j]:-SKIP}"; done
if [ $overall = 0 ]; then echo "OVERALL: PASS"; else echo "OVERALL: FAIL"; fi
exit $overall
