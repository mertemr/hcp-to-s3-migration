#!/usr/bin/env bash
# Run Terraform for one stack and environment.
#
#   scripts/tf.sh <stack> <env> <terraform args...>      e.g. scripts/tf.sh network dev plan
#
# TARGET=local (default) talks to Floci with dummy credentials; TARGET=aws uses the caller's real
# AWS credentials (on AWS the apply role hcps3-apply-<stack> is assumed outside this script).
# Terraform: $TERRAFORM if set, else ./.bin/terraform when present, else terraform from PATH.
#
# Why the state key is passed here and not in the env file: envs/<target>/<env>.s3.tfbackend is one
# file per environment shared by every stack, and a backend file cannot vary its key per stack. So
# `init` gets the file for bucket, region and lock settings plus -backend-config=key=<stack>/<env>/...,
# giving every stack its own object, <stack>/<env>/terraform.tfstate.
#
# plan, apply, destroy and import also get -var-file=envs/<target>/<stack>.<env>.tfvars when it exists.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -ge 3 ] || { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
stack="$1" env_name="$2" cmd="$3"
shift 3

target="${TARGET:-local}"
case "$target" in local | aws) ;; *) echo "tf.sh: TARGET must be local or aws, got '$target'" >&2; exit 2 ;; esac
dir="$root/stacks/$stack"
[ -d "$dir" ] || { echo "tf.sh: no such stack: $stack" >&2; exit 2; }
backend="$root/envs/$target/$env_name.s3.tfbackend"
varfile="$root/envs/$target/$stack.$env_name.tfvars"

if [ -n "${TERRAFORM:-}" ]; then tf="$TERRAFORM"
elif [ -x "$root/.bin/terraform" ]; then tf="$root/.bin/terraform"
else tf=terraform; fi

if [ "$target" = local ]; then
  # Floci only: dummy credentials, never a real profile.
  unset AWS_PROFILE AWS_SESSION_TOKEN
  export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
fi
export TF_IN_AUTOMATION=1

args=()
case "$cmd" in
  init)
    [ -f "$backend" ] || { echo "tf.sh: missing $backend" >&2; exit 1; }
    args=(-input=false "-backend-config=$backend" "-backend-config=key=$stack/$env_name/terraform.tfstate") ;;
  plan | apply | destroy | import)
    args=(-input=false)
    [ -f "$varfile" ] && args+=("-var-file=$varfile") ;;
esac

exec "$tf" -chdir="$dir" "$cmd" "${args[@]}" "$@"
