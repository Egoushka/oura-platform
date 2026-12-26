#!/usr/bin/env bash
# Tests for scripts/doctor.sh with a stub `docker` on PATH (no Docker needed).
#   bash tests/doctor/test-doctor.sh
# 1. planted secrets (environment, .env, and leaky command output) must not reach the report
# 2. a failing check gives exit 1; a clean run gives exit 0
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fails=0
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }

# A throwaway tree shaped like the repo, so the real .env is never read.
mk_tree() { # mk_tree DIR
  mkdir -p "$1/scripts" "$1/bin"
  cp "$REPO/scripts/doctor.sh" "$1/scripts/doctor.sh"
  cp "$REPO/.env.example" "$1/.env.example"
  printf '<Project><PropertyGroup><Version>1.2.3</Version></PropertyGroup></Project>\n' > "$1/Directory.Build.props"
  : > "$1/docker-compose.yml"
  cat > "$1/bin/docker" <<'STUB'
#!/usr/bin/env bash
# Stub: STUB_FAIL=config makes `compose config` fail. Output deliberately leaks sensitive-looking text.
case "$*" in
  "compose version"*) echo "2.99.0" ;;
  info) exit 0 ;;
  "version "*) echo "99.0.0" ;;
  "compose config --services") printf 'timescaledb\ningest\napi\n' ;;
  "compose config -q")
    if [[ "${STUB_FAIL:-}" == config ]]; then
      echo "invalid compose file at $HOME/stack for postgres://admin:LEAKEDPASS@db.internal.lab:5432/oura via 100.101.102.103 and 10.1.2.3 and 192.168.1.9 token=$PLANTED_TOKEN"
      exit 1
    fi ;;
  "compose ps -a"*) printf 'timescaledb|running|healthy\ningest|running|\napi|running|healthy\n' ;;
  "compose images -q"*) echo abc123 ;;
  "compose images"*) echo "ghcr.io/egoushka/oura-api 0.5.0 host-box.ts.net $HOME/x" ;;
  "compose exec"*) echo 0 ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$1/bin/docker"
  printf 'Oura__ClientId=client-id-planted-AAA111\nOura__ClientSecret=secret-planted-BBB222\nPOSTGRES_PASSWORD=pgpass-planted-CCC333\n' > "$1/.env"
}

# Built from two parts, so this file holds no token-shaped text for a secret scan to stop on.
export PLANTED_TOKEN="ghp_""abcdefghijklmnopqrstuvwxyz0123456789"

run_doctor() { # run_doctor DIR [VAR=value ...]; sets OUT and RC
  local dir="$1"; shift
  OUT="$(env HOME="$TMP/home" PATH="$dir/bin:/usr/bin:/bin" "$@" bash "$dir/scripts/doctor.sh" 2>&1)"
  RC=$?
}

# --- clean run -----------------------------------------------------------------------------------
T1="$TMP/ok"; mk_tree "$T1"
run_doctor "$T1"
[[ $RC -eq 0 ]] || { fail "clean run exited $RC"; echo "$OUT" >&2; }
for s in "## Tool" "## Platform" "## Configuration" "## Checks" "version: 1.2.3"; do
  grep -qF -- "$s" <<<"$OUT" || fail "report lacks: $s"
done
grep -q '| Oura__ClientSecret | yes |' <<<"$OUT" || fail "set setting not reported as set"
grep -q '| Oura__RedirectUri | no |' <<<"$OUT" || fail "unset setting not reported as unset"

# --- planted secrets: in .env, in the environment, and in command output ----------------------------
run_doctor "$T1" \
  Oura__ClientSecret=env-planted-DDD444 \
  GRAFANA_ADMIN_PASSWORD=grafana-planted-EEE555 \
  OURA_VERSION=ver-planted-FFF666
for secret in client-id-planted-AAA111 secret-planted-BBB222 pgpass-planted-CCC333 \
              env-planted-DDD444 grafana-planted-EEE555; do
  grep -qF -- "$secret" <<<"$OUT" && fail "secret leaked into the report: $secret"
done

# --- failing check: exit 1, and the command output is redacted ----------------------------------------
run_doctor "$T1" STUB_FAIL=config
[[ $RC -eq 1 ]] || fail "failing check exited $RC, want 1"
grep -q '| compose file | fail |' <<<"$OUT" || fail "failing check not marked fail"
for leak in LEAKEDPASS "$TMP/home" 100.101.102.103 10.1.2.3 192.168.1.9 "$PLANTED_TOKEN" \
            db.internal.lab host-box.ts.net; do
  grep -qF -- "$leak" <<<"$OUT" && fail "unredacted in output: $leak"
done
grep -qF '~' <<<"$OUT" || fail "home path was not shortened to ~"

# --- missing .env: exit 1 ------------------------------------------------------------------------------
T2="$TMP/noenv"; mk_tree "$T2"; rm "$T2/.env"
run_doctor "$T2"
[[ $RC -eq 1 ]] || fail "missing .env exited $RC, want 1"
grep -q '| .env file | fail |' <<<"$OUT" || fail "missing .env not marked fail"

# --- no docker at all: exit 1, still prints a report --------------------------------------------------
T3="$TMP/nodocker"; mk_tree "$T3"; rm "$T3/bin/docker"
run_doctor "$T3"
[[ $RC -eq 1 ]] || fail "no docker exited $RC, want 1"
grep -qF "## Checks" <<<"$OUT" || fail "no report without docker"

if ((fails)); then echo "$fails failure(s)" >&2; exit 1; fi
echo "doctor tests passed"
