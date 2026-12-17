#!/usr/bin/env bash
# Apply bootstrap/ and make sure its own state lives in the bucket it creates.
# Usage: scripts/bootstrap.sh [env]      (default: local; reads envs/<env>/bootstrap.{tfvars,s3.tfbackend})
# Terraform: $TERRAFORM if set, else ./.bin/terraform when present, else terraform from PATH.
#
# Bucket missing -> apply with a temporary local backend (bootstrap/_backend_override.tf), then
#                   `init -migrate-state` into the bucket and delete the local state files.
# Bucket present -> `init -reconfigure` against S3 (never a migration) and apply.
# Only a local state file this script wrote (first apply, or an interrupted run) is ever migrated, and
# the migrate step refuses when the bucket already holds the state object, so a real state is never
# overwritten. Whatever backend an earlier run left in the data directory is ignored (-reconfigure).
# "Missing" means head-bucket answered 404/NotFound/NoSuchBucket. Any other failure (network, throttling,
# credentials, 403) aborts without touching anything.
#
# Each env gets its own Terraform data directory: `local` keeps bootstrap/.terraform (the tests and
# `terraform output` read it), every other env uses bootstrap/.terraform-<env>, so a Floci backend and
# a real one never share a backend config. The temporary local state is per env too
# (bootstrap/terraform-<env>.tfstate), so a half-finished real-AWS first apply can never be picked up
# and migrated by a later `local` run.
# Only `local` (Floci) applies with -auto-approve. Any other env shows the plan and asks, unless
# AUTO_APPROVE=1 is set explicitly.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
env_name="${1:-local}"
dir="$root/bootstrap"
vars="$root/envs/$env_name/bootstrap.tfvars"
backend="$root/envs/$env_name/bootstrap.s3.tfbackend"
override="$dir/_backend_override.tf"
local_state="$dir/terraform-$env_name.tfstate"

[ -f "$vars" ] && [ -f "$backend" ] || { echo "bootstrap: missing $vars or $backend" >&2; exit 1; }

if [ "$env_name" != local ]; then export TF_DATA_DIR="$dir/.terraform-$env_name"; fi
if [ "$env_name" = local ] || [ "${AUTO_APPROVE:-}" = 1 ]; then
  apply_args=(-input=false -auto-approve)
else
  apply_args=() # interactive: Terraform prints the plan and asks for "yes"
  echo "bootstrap: env $env_name is not local; the apply will ask for confirmation (AUTO_APPROVE=1 skips it)"
fi

if [ -n "${TERRAFORM:-}" ]; then tf="$TERRAFORM"
elif [ -x "$root/.bin/terraform" ]; then tf="$root/.bin/terraform"
else tf=terraform; fi

endpoint="$(sed -n 's/^aws_endpoint *= *"\(.*\)"/\1/p' "$vars")"
bucket="$(sed -n 's/^bucket_name *= *"\(.*\)"/\1/p' "$vars")"
state_key="$(sed -n 's/^key *= *"\(.*\)"/\1/p' "$backend")"
[ -n "$bucket" ] && [ -n "$state_key" ] || { echo "bootstrap: no bucket_name in $vars or key in $backend" >&2; exit 1; }
if [ -n "$endpoint" ]; then
  export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-$endpoint}" AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-test}" \
    AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-test}" AWS_DEFAULT_REGION=eu-central-1
fi
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true

trap 'rm -f "$override"' EXIT

# probe <aws s3api args...>: sets $found to yes/no on success or a 404-style answer; any other error is
# fatal. Not run in a subshell, so its `exit` really stops the script.
found=""
probe() {
  local err
  if err="$(aws s3api "$@" 2>&1 >/dev/null)"; then found=yes
  elif grep -Eq '\(404\)|NotFound|NoSuchBucket|NoSuchKey|Not Found' <<<"$err"; then found=no
  else
    echo "bootstrap: aws s3api $1 failed with an error other than 404, refusing to guess whether the bucket exists:" >&2
    echo "$err" >&2
    exit 1
  fi
}

# Before per-env local states, the first apply wrote bootstrap/terraform.tfstate for every env. A file
# left there by an interrupted run may be the only record of real resources: never ignore it silently.
if [ -f "$dir/terraform.tfstate" ]; then
  echo "bootstrap: found $dir/terraform.tfstate from an older version of this script; it may hold resources" >&2
  echo "bootstrap: from an interrupted first apply. Rename it to terraform-<env>.tfstate for the env it belongs to, then re-run." >&2
  exit 1
fi

probe head-bucket --bucket "$bucket"
if [ "$found" = yes ]; then
  echo "bootstrap: bucket $bucket exists, applying against the S3 backend"
else
  echo "bootstrap: bucket $bucket missing, first apply with a local backend"
  cat >"$override" <<TF
terraform {
  backend "local" {
    path = "terraform-$env_name.tfstate"
  }
}
TF
  "$tf" -chdir="$dir" init -input=false -reconfigure >/dev/null
  umask 077 # the local state holds every resource attribute until it is migrated
  "$tf" -chdir="$dir" apply "${apply_args[@]}" -var-file="$vars"
  rm -f "$override"
fi

found=no
[ ! -f "$local_state" ] || probe head-object --bucket "$bucket" --key "$state_key"
if [ "$found" = yes ]; then
  echo "bootstrap: refusing to migrate: a local state exists ($local_state) AND s3://$bucket/$state_key already exists." >&2
  echo "bootstrap: -force-copy would overwrite the real state in S3. Compare both, remove the stale local file, and re-run." >&2
  exit 1
fi

if [ -f "$local_state" ]; then
  echo "bootstrap: init against S3, migrating the local state this script wrote"
  "$tf" -chdir="$dir" init -input=false -migrate-state -force-copy -backend-config="$backend"
  rm -f "$local_state" "$local_state.backup"
else
  echo "bootstrap: init against S3 (-reconfigure, no state migration)"
  "$tf" -chdir="$dir" init -input=false -reconfigure -backend-config="$backend"
fi
"$tf" -chdir="$dir" apply "${apply_args[@]}" -var-file="$vars"
