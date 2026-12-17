#!/usr/bin/env bash
# Path A against a real HCP Terraform workspace: download its current state, then run scripts/path-a.sh.
#
#   TF_TOKEN_app_terraform_io=... HCP_ORG=<org> HCP_WORKSPACE=<workspace> EXPECTED_LINEAGE=<uuid> \
#     scripts/path-a-hcp.sh <stack> <env>
#
# Opt-in: refuses to start (exit 1, no network call) unless the token, HCP_ORG and HCP_WORKSPACE are
# all set. HCP_HOSTNAME (default app.terraform.io) selects another HCP Terraform / Terraform Enterprise
# host; the token variable is then TF_TOKEN_<hostname with dots replaced by underscores>, as in Terraform.
#
# Read-only against HCP: three GET requests (workspace, current state version, state download).
# Nothing is locked, changed or deleted there. The state is downloaded into a mode 600 temporary file
# that is removed on exit, because state can hold secrets. The token is passed to curl through a
# config file descriptor, never on the command line, and never printed.
#
# The lineage in the downloaded file is NOT trusted: scripts/path-a.sh compares it with an expectation
# that must come from somewhere independent (EXPECTED_LINEAGE, noted from the HCP UI or from an
# earlier `terraform state pull`, or typed back interactively). Trusting the file's own lineage
# would make the check compare the file with itself.
#
# HCP_API_BASE is for tests only: it replaces https://<hostname> and permits plain http, so a mock on
# 127.0.0.1 can stand in for HCP. Do not set it against a real host.
set -euo pipefail
set +x # never trace: the token is in this process's environment

root="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -eq 2 ] || { sed -n '4,5p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
stack="$1" env_name="$2"
log() { echo "path-a-hcp: $*"; }
die() { echo "path-a-hcp: $*" >&2; exit 1; }

host="${HCP_HOSTNAME:-app.terraform.io}"
token_var="TF_TOKEN_${host//./_}"
token="${!token_var:-}"
org="${HCP_ORG:-}" ws_name="${HCP_WORKSPACE:-}"

# Validate everything before the first network call.
missing=()
[ -n "$token" ] || missing+=("$token_var")
[ -n "$org" ] || missing+=("HCP_ORG")
[ -n "$ws_name" ] || missing+=("HCP_WORKSPACE")
if [ "${#missing[@]}" -gt 0 ]; then
  die "refusing to run against HCP Terraform: missing ${missing[*]}. No API call was made."
fi

unset "$token_var" # the children (path-a.sh, terraform) never talk to HCP

base="${HCP_API_BASE:-https://$host}"
protos='=https'
if [ -n "${HCP_API_BASE:-}" ]; then
  protos='=http,https'
  log "HCP_API_BASE is set (test only): $base"
fi

api() { # <url> [output file]; token sent only to the API host itself
  local url="$1" out="${2:-}" args=(-fsS --proto "$protos" --proto-redir "$protos" -H 'Content-Type: application/vnd.api+json')
  [ -z "$out" ] || args+=(-o "$out")
  if [[ "$url" == "$base"/* ]]; then
    curl "${args[@]}" -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") "$url"
  else
    curl "${args[@]}" "$url" # pre-signed download URL on another host: no token
  fi
}

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
chmod 600 "$tmp"

ws_json="$(api "$base/api/v2/organizations/$org/workspaces/$ws_name")" || die "could not read workspace $org/$ws_name"
ws_id="$(jq -er '.data.id' <<<"$ws_json")" || die "workspace response has no id"
sv_json="$(api "$base/api/v2/workspaces/$ws_id/current-state-version")" || die "could not read the current state version of $ws_id"
dl_url="$(jq -er '.data.attributes["hosted-state-download-url"]' <<<"$sv_json")" || die "no hosted-state-download-url (workspace without state?)"
api_serial="$(jq -er '.data.attributes.serial' <<<"$sv_json")" || die "state version response has no serial"
api "$dl_url" "$tmp" || die "state download failed"

file_lineage="$(jq -er '.lineage' "$tmp" 2>/dev/null)" || die "downloaded file is not a Terraform state (no lineage)"
file_serial="$(jq -er '.serial' "$tmp" 2>/dev/null)" || die "downloaded file is not a Terraform state (no serial)"
[ "$file_serial" = "$api_serial" ] || die "serial mismatch: API says $api_serial, downloaded file has $file_serial (a new run may have written meanwhile); try again"
log "workspace $org/$ws_name ($ws_id): downloaded state lineage $file_lineage, serial $file_serial"

rc=0
bash "$root/scripts/path-a.sh" "$stack" "$env_name" "$tmp" || rc=$?
if [ "$rc" -eq 0 ]; then
  cat <<MSG
path-a-hcp: done. Nothing was changed in HCP. Before anyone applies from S3, stop HCP from accepting
path-a-hcp: runs on the old workspace. This script does not do it because it is a write; in the UI
path-a-hcp: (Settings > Locking > Lock workspace) or with:
  curl --proto '=https' -X POST -H "Authorization: Bearer \$$token_var" -H 'Content-Type: application/vnd.api+json' \\
    -d '{"reason":"migrated to S3"}' $base/api/v2/workspaces/$ws_id/actions/lock
MSG
fi
exit "$rc"
