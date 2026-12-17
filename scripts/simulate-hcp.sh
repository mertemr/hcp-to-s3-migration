#!/usr/bin/env bash
# Stand in for an HCP Terraform workspace so Path A can be run without HCP.
#
#   scripts/simulate-hcp.sh <stack> <env>            apply the stack with a local state file
#   scripts/simulate-hcp.sh <stack> <env> destroy    destroy what that local state holds
#
# The stack is applied through a temporary stacks/<stack>/_backend_override.tf that swaps the S3
# backend for `backend "local"`, with the state at .hcp-sim/<stack>-<env>.tfstate and a separate
# TF_DATA_DIR, so the stack's own .terraform/ (and its S3 backend settings) are left alone. The
# state's lineage is written to .hcp-sim/<stack>-<env>.lineage: that is the "lineage recorded for the
# workspace" which scripts/path-a.sh checks the pulled state against. .hcp-sim/ is gitignored.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -ge 2 ] && [ $# -le 3 ] || { sed -n '4,5p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
stack="$1" env_name="$2" action="${3:-apply}"
case "$action" in apply | destroy) ;; *) echo "simulate-hcp: third argument must be 'destroy' or empty" >&2; exit 2 ;; esac

dir="$root/stacks/$stack"
[ -d "$dir" ] || { echo "simulate-hcp: no such stack: $stack" >&2; exit 2; }
sim="$root/.hcp-sim"
state="$sim/$stack-$env_name.tfstate"
lineage_file="$sim/$stack-$env_name.lineage"
override="$dir/_backend_override.tf"

if [ -n "${TERRAFORM:-}" ]; then tf="$TERRAFORM"
elif [ -x "$root/.bin/terraform" ]; then tf="$root/.bin/terraform"
else tf=terraform; fi
export TERRAFORM="$tf"

[ ! -e "$override" ] || { echo "simulate-hcp: $override already exists (another run in progress?), refusing" >&2; exit 1; }
mkdir -p "$sim"
export TF_DATA_DIR="$sim/$stack-$env_name.tfdata"
trap 'rm -f "$override"' EXIT
cat >"$override" <<TF
# Written by scripts/simulate-hcp.sh and removed when it exits. Plays the HCP workspace.
terraform {
  backend "local" {
    path = "$state"
  }
}
TF

"$tf" -chdir="$dir" init -input=false -reconfigure >/dev/null
# tf.sh adds the env's -var-file and the Floci credentials; TF_DATA_DIR keeps the local backend.
bash "$root/scripts/tf.sh" "$stack" "$env_name" "$action" -auto-approve
# A long-lived workspace has been refreshed by later runs. A state fresh from its first apply has not:
# computed attributes filled in afterwards (the security group's `egress`, once the separate egress
# rule exists) would show up as drift in Path A's refresh-only plan. One refresh-only apply settles it.
[ "$action" = destroy ] || bash "$root/scripts/tf.sh" "$stack" "$env_name" apply -refresh-only -auto-approve >/dev/null

if [ "$action" = destroy ]; then
  rm -rf "$state" "$state.backup" "$lineage_file" "$TF_DATA_DIR"
  echo "simulate-hcp: destroyed $stack/$env_name and removed its simulated workspace"
  exit 0
fi

jq -r .lineage "$state" >"$lineage_file"
echo "simulate-hcp: workspace $stack/$env_name state at ${state#"$root"/}" \
  "(lineage $(cat "$lineage_file"), serial $(jq -r .serial "$state"))"
