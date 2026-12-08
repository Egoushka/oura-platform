#!/usr/bin/env bash
# Prints one paste-able markdown report for a bug report: tool, platform, which settings are set
# (names only, never values) and a handful of checks. Exit 0 when every check passes, 1 otherwise.
#
#   ./scripts/doctor.sh
#
# Sends nothing anywhere: it reads local files and asks the local Docker daemon, nothing else.
# Everything is passed through redact() before it is printed: home directory, credentials in URLs,
# token-shaped strings, private and tailnet addresses and non-public host names.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

# --- redaction -------------------------------------------------------------------------------

# Replace a literal string (no regex, no escapes) with another in stdin.
literal_sub() { # literal_sub FROM TO
  [[ -n "$1" ]] || { cat; return; }
  FROM="$1" TO="$2" awk '{
    out = ""; line = $0; n = length(ENVIRON["FROM"])
    while ((i = index(line, ENVIRON["FROM"])) > 0) {
      out = out substr(line, 1, i - 1) ENVIRON["TO"]; line = substr(line, i + n)
    }
    print out line
  }'
}

redact() {
  local host
  host="$(hostname 2>/dev/null || true)"
  literal_sub "${HOME:-}" "~" | literal_sub "$host" "<host>" | sed -E \
    -e 's#([A-Za-z][A-Za-z0-9+.-]*://)[^/@[:space:]]+@#\1<redacted>@#g' \
    -e 's#([Pp]assword|[Pp]wd|[Ss]ecret|[Tt]oken|[Aa]pi[_-]?[Kk]ey)=[^[:space:];,"'"'"']+#\1=<redacted>#g' \
    -e 's#([Bb]earer|[Bb]asic) [A-Za-z0-9._~+/=-]{8,}#\1 <redacted>#g' \
    -e 's#eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}(\.[A-Za-z0-9_-]*)?#<token>#g' \
    -e 's#(^|[^A-Za-z0-9_])(gh[pousr]_|github_pat_|glpat-|sk-|xox[abprs]-|AKIA|ASIA)[A-Za-z0-9_-]{8,}#\1<token>#g' \
    -e 's#[A-Fa-f0-9]{32,}#<token>#g' \
    -e 's#[A-Za-z0-9_+=]{32,}#<token>#g' \
    -e 's#(^|[^0-9.])100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]+\.[0-9]+#\1<private-ip>#g' \
    -e 's#(^|[^0-9.])10\.[0-9]+\.[0-9]+\.[0-9]+#\1<private-ip>#g' \
    -e 's#(^|[^0-9.])192\.168\.[0-9]+\.[0-9]+#\1<private-ip>#g' \
    -e 's#(^|[^0-9.])172\.(1[6-9]|2[0-9]|3[01])\.[0-9]+\.[0-9]+#\1<private-ip>#g' \
    -e 's#(^|[^0-9.])169\.254\.[0-9]+\.[0-9]+#\1<private-ip>#g' \
    -e 's#(^|[^0-9A-Fa-f:])f[cd][0-9A-Fa-f]{2}(:[0-9A-Fa-f]{0,4}){2,7}#\1<private-ip>#g' \
    -e 's#[A-Za-z0-9._-]+\.(lab|ts\.net|local|internal|lan|home\.arpa|corp|intranet)([^A-Za-z0-9-]|$)#<private-host>\2#g'
}

oneline() { tr '\r\n\t' '   ' | sed -E 's/  +/ /g; s/^ //; s/ $//; s/\|/\//g'; }

# --- configuration (names only) ----------------------------------------------------------------

ENV_FILE="$ROOT/.env"

# Value of KEY from the process environment, else from .env. Never printed; only tested for emptiness.
setting() {
  local v
  v="$(printenv "$1" 2>/dev/null || true)"
  if [[ -z "$v" && -f "$ENV_FILE" ]]; then
    v="$(grep -E "^${1}=" "$ENV_FILE" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
  fi
  printf '%s' "$v"
}

setting_names() {
  { [[ -f .env.example ]] && grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' .env.example | tr -d '='; echo OURA_VERSION; } | sort -u
}

# --- checks ------------------------------------------------------------------------------------

compose() { docker compose "$@"; }
have_docker() { command -v docker >/dev/null 2>&1; }
daemon_up() { have_docker && docker info >/dev/null 2>&1; }

check_docker() { have_docker && echo "docker CLI found" || { echo "docker not found: install Docker with the Compose plugin"; return 1; }; }
check_compose() {
  have_docker || { echo "needs docker"; return 1; }
  docker compose version --short >/dev/null 2>&1 && echo "compose plugin found" \
    || { echo "'docker compose' is not available: install the Compose plugin"; return 1; }
}
check_daemon() { daemon_up && echo "docker daemon reachable" || { echo "cannot reach the docker daemon: is it running, and may you use it?"; return 1; }; }
check_env_file() { [[ -f "$ENV_FILE" ]] && echo ".env present" || { echo ".env missing: run ./setup.sh or copy .env.example to .env"; return 1; }; }
check_required() {
  local missing=() n
  for n in Oura__ClientId Oura__ClientSecret POSTGRES_PASSWORD; do
    [[ -n "$(setting "$n")" ]] || missing+=("$n")
  done
  if ((${#missing[@]})); then echo "not set: ${missing[*]}"; return 1; fi
  echo "required settings are set"
}
check_compose_file() {
  have_docker || { echo "needs docker"; return 1; }
  local out
  if out="$(compose config -q 2>&1)"; then echo "docker-compose.yml resolves with the current settings"; else echo "$out"; return 1; fi
}
check_services() {
  daemon_up || { echo "needs the docker daemon"; return 1; }
  local expected rows svc line state health bad="" summary=""
  expected="$(compose config --services 2>/dev/null)" || { echo "cannot list services (see the compose file check)"; return 1; }
  [[ -n "$expected" ]] || { echo "the compose file defines no services"; return 1; }
  rows="$(compose ps -a --format '{{.Service}}|{{.State}}|{{.Health}}' 2>&1)" || { echo "$rows"; return 1; }
  for svc in $expected; do
    line="$(grep -F -- "${svc}|" <<<"$rows" | head -n1)"
    if [[ -z "$line" ]]; then bad+="$svc not created; "; continue; fi
    IFS='|' read -r _ state health <<<"$line"
    summary+="$svc=$state${health:+/$health} "
    [[ "$state" == running ]] || bad+="$svc is $state; "
    [[ "$health" == unhealthy ]] && bad+="$svc is unhealthy; "
  done
  if [[ -n "$bad" ]]; then echo "${bad}(start the stack: docker compose up -d)"; return 1; fi
  echo "$summary"
}
check_authorized() {
  daemon_up || { echo "needs the docker daemon"; return 1; }
  local user db n
  user="$(setting POSTGRES_USER)"; db="$(setting POSTGRES_DB)"
  n="$(compose exec -T timescaledb psql -U "${user:-oura}" -d "${db:-oura}" -Atc 'select count(*) from oauth_tokens' 2>/dev/null)" \
    || { echo "info only: could not query the database"; return 0; }
  n="${n//[[:space:]]/}"
  if [[ "$n" == 0 ]]; then echo "info only: no Oura token stored yet; open /oauth/start to authorize"
  elif [[ "$n" =~ ^[0-9]+$ ]]; then echo "an Oura token is stored"
  else echo "info only: could not read the token count"; fi
}

FAILED=0
ROWS=""
run_check() { # run_check NAME FUNCTION
  local out rc=0 status=ok
  out="$("$2" 2>&1)" || rc=$?
  if ((rc != 0)); then status=fail; FAILED=1; fi
  ROWS+="| $1 | $status | $(printf '%s' "$out" | oneline) |"$'\n'
}

run_check "docker" check_docker
run_check "compose plugin" check_compose
run_check "docker daemon" check_daemon
run_check ".env file" check_env_file
run_check "required settings" check_required
run_check "compose file" check_compose_file
run_check "services" check_services
run_check "authorization" check_authorized

# --- report ------------------------------------------------------------------------------------

version="$(sed -n 's#.*<Version>\(.*\)</Version>.*#\1#p' Directory.Build.props 2>/dev/null | head -n1)"
commit="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || true)"
if [[ -z "$commit" ]] && daemon_up; then
  id="$(compose images -q ingest 2>/dev/null | head -n1)"
  [[ -n "$id" ]] && commit="$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$id" 2>/dev/null | cut -c1-7)"
fi
os="$( (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") || true)"
[[ -n "$os" ]] || os="$(uname -s)"
dver="$(docker version --format '{{.Server.Version}}' 2>/dev/null || true)"
cver="$(docker compose version --short 2>/dev/null || true)"

report() {
  echo "## Tool"
  echo
  echo "- name: oura-platform"
  echo "- version: ${version:-unknown}${OURA_VERSION:+ (OURA_VERSION is set)}"
  echo "- commit: ${commit:-unknown}"
  if daemon_up; then
    echo "- images:"
    echo '```'
    compose images 2>&1
    echo '```'
  fi
  echo
  echo "## Platform"
  echo
  echo "- os: $os ($(uname -r))"
  echo "- arch: $(uname -m)"
  echo "- runtime: docker ${dver:-unavailable}, compose ${cver:-unavailable}, bash ${BASH_VERSION}"
  echo
  echo "## Configuration"
  echo
  echo "Names only; values are never printed."
  echo
  echo "| Setting | Set |"
  echo "|---|---|"
  local n
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    if [[ -n "$(setting "$n")" ]]; then echo "| $n | yes |"; else echo "| $n | no |"; fi
  done < <(setting_names)
  echo
  echo "## Checks"
  echo
  echo "| Check | Result | Detail |"
  echo "|---|---|---|"
  printf '%s' "$ROWS"
}

report | redact
exit "$FAILED"
