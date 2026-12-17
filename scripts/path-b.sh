#!/usr/bin/env bash
# Path B: rebuild a stack's state by importing its existing resources, when the old state is lost.
#
#   scripts/path-b.sh <stack> <env>
#
# Steps, each stopping the script on failure:
#   1. recovery/discover (data sources only, local throwaway state) looks the resources up by their
#      migration-demo:stack / migration-demo:env tags and outputs their import IDs
#   2. the IDs go to stacks/<stack>/recovery.auto.tfvars.json and recovery/<stack>/imports.tf is
#      copied to stacks/<stack>/imports_recovery.tf
#   3. scripts/tf.sh <stack> <env> init -reconfigure, then a saved plan, shown in full
#   4. the plan must be import-only: every managed resource change is a no-op, either an import or a
#      resource already in state. Any create, update, replace or destroy stops the script, nothing is
#      applied. With nothing to import, the apply is skipped (a re-run changes nothing)
#   5. apply of that saved plan (imports only)
#   6. both copied files are removed (also on failure), and plan -detailed-exitcode must exit 0
# The S3 key may be empty or hold a state already: imports of resources that are already in state
# are no-ops, so re-running is safe. An empty key gets a new lineage on the first write; a rebuilt
# state is a new history anyway.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -eq 2 ] || { sed -n '4p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
stack="$1" env_name="$2"
log() { echo "path-b: $*"; }
die() { echo "path-b: $*" >&2; exit 1; }
tf() { bash "$root/scripts/tf.sh" "$stack" "$env_name" "$@"; }

dir="$root/stacks/$stack"
imports="$root/recovery/$stack/imports.tf"
discover="$root/recovery/discover"
[ -d "$dir" ] || die "no such stack: $stack"
[ -f "$imports" ] || die "no import blocks for $stack ($imports missing)"

if [ -n "${TERRAFORM:-}" ]; then tfbin="$TERRAFORM"
elif [ -x "$root/.bin/terraform" ]; then tfbin="$root/.bin/terraform"
else tfbin=terraform; fi

target="${TARGET:-local}"
# shellcheck source=lib/backend.sh
. "$root/scripts/lib/backend.sh"
backend_load "$root" "$target" "$env_name" || die "backend settings unreadable (see above)"
endpoint_args=()
if [ "$target" = local ]; then
  # Floci only: dummy credentials, as in tf.sh.
  unset AWS_PROFILE AWS_SESSION_TOKEN
  export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
  [ -n "$endpoint" ] || die "envs/local/$env_name.s3.tfbackend has no endpoints.s3"
  endpoint_args=("-var=aws_endpoint=$endpoint")
fi
export TF_IN_AUTOMATION=1

ids_file="$dir/recovery.auto.tfvars.json"
imports_copy="$dir/imports_recovery.tf"
work="$(mktemp -d)"
cleanup() { rm -f "$ids_file" "$imports_copy" "$discover/terraform.tfstate" "$discover/terraform.tfstate.backup"; rm -rf "$work"; }
trap cleanup EXIT

# 1. Discover the IDs with Terraform data sources (no AWS CLI). Its local state holds only outputs.
"$tfbin" -chdir="$discover" init -input=false >/dev/null || die "terraform init of recovery/discover failed"
out="$("$tfbin" -chdir="$discover" apply -auto-approve -input=false -no-color \
  "-var=stack=$stack" "-var=env=$env_name" ${region:+"-var=region=$region"} "${endpoint_args[@]}" 2>&1)" \
  || { echo "$out" >&2; die "discovery failed for $stack/$env_name (see above); nothing was imported"; }
ids="$("$tfbin" -chdir="$discover" output -json ids)" || die "recovery/discover has no ids output"
log "discovered IDs for $stack/$env_name:"
jq . <<<"$ids"

# 2. Stage the IDs and the import blocks inside the stack.
jq '{recovery_ids: .}' <<<"$ids" >"$ids_file"
cp "$imports" "$imports_copy"

# 3. Plan against the stack's S3 state (empty or not).
tf init -reconfigure >/dev/null || die "terraform init against S3 failed"
n_state="$(tf state list 2>/dev/null | wc -l)" || n_state=0
log "S3 state of $stack/$env_name holds $n_state resource(s) before the import"
plan="$work/import.tfplan"
tf plan -no-color -out="$plan" || die "plan failed (wrong or missing import ID?); nothing was imported"

# 4. Strict guard: imports only. Managed resources must be no-ops (importing or already managed);
#    data sources may be read. Everything else would change real infrastructure.
"$tfbin" -chdir="$dir" show -json "$plan" >"$work/plan.json" || die "terraform show -json of the plan failed"
bad="$(jq -r '.resource_changes[]?
  | select(if .mode == "data" then (.change.actions != ["read"] and .change.actions != ["no-op"])
           else .change.actions != ["no-op"] end)
  | "\(.change.actions | join("+")) \(.address)"' "$work/plan.json")"
if [ -n "$bad" ]; then
  echo "$bad" | sed 's/^/  /' >&2
  die "the plan is not import-only (the changes above); nothing was applied. Fix the configuration or the IDs so that it matches the real resources, then re-run."
fi
n_import="$(jq '[.resource_changes[]? | select(.change.importing != null)] | length' "$work/plan.json")"

# 5. Apply the imports.
if [ "$n_import" -eq 0 ]; then
  log "nothing to import: every resource is already in state"
else
  log "applying $n_import import(s), no other changes"
  "$tfbin" -chdir="$dir" apply -input=false -no-color "$plan" || die "apply of the import plan failed"
fi

# 6. Without the import blocks, configuration and state must agree.
cleanup
trap - EXIT
rc=0
out="$(tf plan -detailed-exitcode -no-color 2>&1)" || rc=$?
case "$rc" in
  0) log "plan: no changes. $stack/$env_name state holds $(tf state list | wc -l) resources and matches the configuration." ;;
  2) echo "$out"; die "plan wants changes after the import; the state and the configuration disagree" ;;
  *) echo "$out" >&2; die "plan failed (exit $rc)" ;;
esac
