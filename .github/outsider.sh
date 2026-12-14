#!/usr/bin/env bash
# Clean-install check: does a stranger get a working oura-platform from what is published?
#
# Runs as a stranger would: nothing from a checkout, an empty working directory, only curl, tar,
# sed, grep and Docker with the Compose plugin. It
#   1. asks GitHub for the latest release (no login; GH_TOKEN is used only if set, to lift rate limits),
#   2. downloads that release's source archive, which carries docker-compose.yml, setup.sh and doctor.sh,
#   3. runs ./setup.sh with placeholder Oura credentials, then starts the stack from the published
#      container images of that release,
#   4. waits until the services are healthy, checks the API answers, and runs ./scripts/doctor.sh.
# It exits 0 only if every step worked. No release, no images or no Docker is a failure, never a skip.
#
# Optional environment: OUTSIDER_REPO (default Egoushka/oura-platform), OUTSIDER_WAIT_TIMEOUT
# (seconds to wait for healthy services; unset waits for as long as Docker's own health checks take).
set -euo pipefail

REPO="${OUTSIDER_REPO:-Egoushka/oura-platform}"

die() { echo "OUTSIDER-FAIL: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required on the machine (a stranger needs it too)"; }

need curl; need tar; need sed; need docker
docker compose version >/dev/null 2>&1 || die "the Docker Compose plugin is required"
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon"

auth=()
[[ -n "${GH_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer ${GH_TOKEN}")
fetch() { curl --fail --silent --show-error --location ${auth[@]+"${auth[@]}"} "$@"; }

work="$(mktemp -d)"
cleanup() {
  if [[ -f "$work/stack/docker-compose.yml" ]]; then
    (cd "$work/stack" && docker compose down --volumes --remove-orphans >/dev/null 2>&1) || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

echo "== latest release of ${REPO}"
# The latest tag comes from the public release page redirect, not the REST API: the API answers 403 once the shared runner
# IP's small hourly limit is gone (outsider run 48170220220, 2026-12-08), and a stranger has no token.
final="$(curl -sSL -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")" \
  || die "could not reach github.com"
case "$final" in
  */releases/tag/*) tag="${final##*/releases/tag/}" ;;
  *) die "no published release found for ${REPO} (https://github.com/${REPO}/releases/latest ended at ${final}). The first release must be cut before a stranger can install." ;;
esac
[[ -n "$tag" ]] || die "the latest release has no tag"
version="${tag#v}"
echo "release ${tag}"

echo "== download the release archive"
mkdir "$work/stack"
fetch "https://github.com/${REPO}/archive/refs/tags/${tag}.tar.gz" -o "$work/release.tar.gz" \
  || die "could not download the source archive of ${tag}"
tar -xzf "$work/release.tar.gz" -C "$work/stack" --strip-components=1 \
  || die "the release archive is not a valid tarball"
cd "$work/stack"
for f in docker-compose.yml setup.sh scripts/doctor.sh .env.example; do
  [[ -f "$f" ]] || die "release ${tag} lacks ${f}"
done

echo "== first run: setup"
# Placeholder credentials: enough to start the stack and prove it comes up; no Oura call is made
# until someone authorizes in a browser, which a stranger does by hand.
OURA_CLIENT_ID=outsider-check OURA_CLIENT_SECRET=outsider-check bash ./setup.sh --yes --no-start
printf 'OURA_VERSION=%s\n' "$version" >> .env

echo "== pull and start the published images (${version})"
up=(up -d --wait)
[[ -n "${OUTSIDER_WAIT_TIMEOUT:-}" ]] && up+=(--wait-timeout "$OUTSIDER_WAIT_TIMEOUT")
docker compose "${up[@]}" || { docker compose ps -a >&2 || true; docker compose logs --no-color >&2 || true; die "the stack did not come up healthy from the published images"; }

port="$(sed -n 's/^API_PORT=//p' .env | tail -n1)"
echo "== the API answers on port ${port:-8080}"
fetch "http://127.0.0.1:${port:-8080}/healthz" >/dev/null || die "the API health endpoint did not answer"

echo "== doctor"
bash ./scripts/doctor.sh || die "doctor reported a failing check"

echo "OUTSIDER-OK: oura-platform ${tag} installs and starts from the published release"
