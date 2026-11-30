#!/usr/bin/env bash
# Render *.template files in the repo by envsubst-ing values from .env (or $1).
# Usage:  bin/render-configs.sh [path/to/.env]
set -euo pipefail

# Force umask 022 so rendered files are 644 (world-readable). Without this,
# hardened distros with umask 0027 (e.g. CIS-benchmarked Ubuntu/RHEL) produce
# mode-640 files that container processes — running as `nobody` (uid 65534) or
# similar non-host-group users — cannot read.
umask 022

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${1:-${REPO_ROOT}/.env}"

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "ERROR: env file not found: ${ENV_FILE}" >&2
  echo "Copy .env.example to .env and fill in values." >&2
  exit 1
fi

if ! command -v envsubst >/dev/null 2>&1; then
  echo "ERROR: envsubst not installed (package: gettext)" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "${ENV_FILE}"
set +a

# Optional vars with a documented fallback. Unset ones must still be expanded,
# or envsubst leaves the literal '${VAR}' in the output and the config is invalid.
: "${SLACK_WEBHOOK_URL_PROD:=${SLACK_WEBHOOK_URL:-}}"
: "${SLACK_CHANNEL_PROD:=${SLACK_CHANNEL:-}}"
: "${SLACK_WEBHOOK_URL_UAT:=${SLACK_WEBHOOK_URL:-}}"
: "${SLACK_CHANNEL_UAT:=${SLACK_CHANNEL:-}}"
: "${SLACK_WEBHOOK_URL_STAGING:=${SLACK_WEBHOOK_URL:-}}"
: "${SLACK_CHANNEL_STAGING:=${SLACK_CHANNEL:-}}"
: "${SLACK_WEBHOOK_URL_META:=${SLACK_WEBHOOK_URL:-}}"
: "${SLACK_CHANNEL_META:=${SLACK_CHANNEL:-}}"
# Dead man's switch is inert until HEARTBEAT_URL points at a real endpoint:
# the Watchdog route defaults to a receiver that discards. See
# docs/dead-man-switch.md.
: "${WATCHDOG_RECEIVER:=heartbeat-disabled}"
: "${HEARTBEAT_URL:=https://heartbeat.invalid/not-configured}"
export SLACK_WEBHOOK_URL_PROD SLACK_CHANNEL_PROD SLACK_WEBHOOK_URL_UAT SLACK_CHANNEL_UAT \
  SLACK_WEBHOOK_URL_STAGING SLACK_CHANNEL_STAGING SLACK_WEBHOOK_URL_META SLACK_CHANNEL_META \
  WATCHDOG_RECEIVER HEARTBEAT_URL

# Caddy site address. A plain-http MONITORING_SITE is served as a bare `:port`
# so any Host header reaches the site (a named site answers a foreign Host with
# an empty 200 and the push is silently dropped). TLS forms keep the hostname —
# it is what the certificate is issued for. Agent-only .env files have no
# MONITORING_SITE; the Caddyfile they render is unused.
if [[ "${MONITORING_SITE:-}" == http://* ]]; then
  hostport="${MONITORING_SITE#http://}"; hostport="${hostport%%/*}"
  port="${hostport##*:}"
  [[ "${port}" == "${hostport}" ]] && port=80
  CADDY_SITE=":${port}"
else
  CADDY_SITE="${MONITORING_SITE:-}"
fi
export CADDY_SITE

# Ingest tokens: INGEST_TOKEN plus any INGEST_TOKEN_<NAME> (one per deployment,
# revocable on its own). One `not header` line each; lines in a matcher are
# AND-ed, so Caddy rejects only a request matching none. Agent-only .env files
# have no MONITORING_SITE and need none.
INGEST_AUTH_MATCHERS=""
for v in $(grep -oE '^INGEST_TOKEN(_[A-Z0-9_]+)?=' "${ENV_FILE}" | tr -d = | sort -u); do
  t="${!v}"
  [[ -z "${t}" ]] && continue
  if [[ ! "${t}" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
    echo "ERROR: ${v} has characters outside [A-Za-z0-9._~+/=-]" >&2; exit 1
  fi
  if [[ "${t}" == changeme* ]]; then
    # Warn only: validate.sh renders .env.example on purpose.
    echo "WARNING: ${v} is the placeholder — Caddy will accept the public default as the bearer token (openssl rand -hex 32)" >&2
  fi
  INGEST_AUTH_MATCHERS+="            not header Authorization \"Bearer ${t}\""$'\n'
done
if [[ -z "${INGEST_AUTH_MATCHERS}" && -n "${MONITORING_SITE:-}" ]]; then
  echo "ERROR: no INGEST_TOKEN or INGEST_TOKEN_<NAME> set" >&2; exit 1
fi
INGEST_AUTH_MATCHERS="${INGEST_AUTH_MATCHERS%$'\n'}"
export INGEST_AUTH_MATCHERS
if [[ "${GRAFANA_ADMIN_PASSWORD:-}" == "changeme" ]]; then
  echo "WARNING: GRAFANA_ADMIN_PASSWORD is the placeholder 'changeme'" >&2
fi

# Restrict envsubst to only vars defined in .env — avoids accidentally
# expanding $PATH, $HOME etc. that appear inside templates.
var_list=$(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "${ENV_FILE}" \
  | sed -E 's/=.*//' \
  | sed 's/^/$/' \
  | tr '\n' ' ')
var_list+=' $SLACK_WEBHOOK_URL_PROD $SLACK_CHANNEL_PROD $SLACK_WEBHOOK_URL_UAT $SLACK_CHANNEL_UAT'
var_list+=' $SLACK_WEBHOOK_URL_STAGING $SLACK_CHANNEL_STAGING $SLACK_WEBHOOK_URL_META $SLACK_CHANNEL_META'
var_list+=' $WATCHDOG_RECEIVER $HEARTBEAT_URL $CADDY_SITE $INGEST_AUTH_MATCHERS'

# Splice alertmanager/overlay/{routes,receivers}.yml in at their `# @overlay-*`
# marker, indented to the marker. Missing fragments leave the marker a comment.
splice_overlay() { # <template>
  local dir; dir="$(dirname "$1")/overlay"
  awk -v dir="${dir}" '
    match($0, /^ *# @overlay-[a-z]+$/) {
      print
      ind = substr($0, 1, index($0, "#") - 1)
      f = dir "/" substr($0, index($0, "@overlay-") + 9) ".yml"
      while ((getline line < f) > 0) print (line == "" ? "" : ind line)
      close(f); next
    }
    { print }' "$1"
}

found_any=0
while IFS= read -r -d '' template; do
  output="${template%.template}"
  splice_overlay "${template}" | envsubst "${var_list}" > "${output}"
  echo "rendered: ${output#${REPO_ROOT}/}"
  found_any=1
done < <(find "${REPO_ROOT}" -type f -name '*.template' -print0)

if [[ "${found_any}" -eq 0 ]]; then
  echo "no *.template files found under ${REPO_ROOT}"
fi

# Per-deployment copies of the Service availability dashboard for external
# (no-login) sharing, which does not support template variables.
shared_dir="${REPO_ROOT}/grafana/dashboards-shared"
mkdir -p "${shared_dir}"
rm -f "${shared_dir}"/*.json
IFS=',' read -r -a stakeholder_entries <<<"${STAKEHOLDER_DEPLOYMENTS:-}"
for entry in "${stakeholder_entries[@]}"; do
  dep="${entry%%:*}"; dep="${dep// /}"
  [[ -z "${dep}" ]] && continue
  if [[ ! "${dep}" =~ ^[a-z0-9_-]+$ ]]; then
    echo "ERROR: STAKEHOLDER_DEPLOYMENTS: bad deployment '${dep}'" >&2; exit 1
  fi
  command -v jq >/dev/null 2>&1 || { echo "ERROR: jq not installed (needed by STAKEHOLDER_DEPLOYMENTS)" >&2; exit 1; }
  name="${dep}"; [[ "${entry}" == *:* ]] && name="${entry#*:}"
  sed -e "s/\\\$deployment/${dep}/g" -e 's/\$environment/.*/g' \
    "${REPO_ROOT}/grafana/dashboards/stakeholder.json" \
    | jq --arg uid "sdm-stakeholder-${dep}" --arg title "Service availability — ${name}" \
      '.uid = $uid | .title = $title | .templating.list = [] | .tags += ["shared"]' \
    > "${shared_dir}/stakeholder-${dep}.json"
  echo "rendered: grafana/dashboards-shared/stakeholder-${dep}.json"
done

# Ensure config directories that get bind-mounted into containers are
# traversable and readable by container processes. Idempotent; fixes the
# common case where git clone under a restrictive umask leaves dirs at 750
# and files at 640, which containers running as non-host-group users
# (nobody / 65534, grafana / 472, etc.) cannot read.
config_dirs=(
  "${REPO_ROOT}/prometheus"
  "${REPO_ROOT}/loki"
  "${REPO_ROOT}/alertmanager"
  "${REPO_ROOT}/blackbox"
  "${REPO_ROOT}/grafana"
  "${REPO_ROOT}/caddy"
  "${REPO_ROOT}/agents-alloy"
)
for d in "${config_dirs[@]}"; do
  if [[ -d "${d}" ]]; then chmod -R a+rX "${d}"; fi
done
