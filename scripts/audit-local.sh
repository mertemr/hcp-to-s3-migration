#!/usr/bin/env bash
# Audit this repository's state keys on Floci (make audit).
#
# Declared keys: scripts/tf.sh builds <stack>/<env>/terraform.tfstate for every
# envs/local/<stack>.<env>.tfvars; the bootstrap key is the one in envs/local/bootstrap.s3.tfbackend.
# Only the envs in AUDIT_ENVS (default: dev) are declared; the test-only envs (hcpsim, rbtest,
# pbtest) are created and torn down by their tests. Leftovers of them show up as "state, no root";
# that is the audit working.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
unset AWS_PROFILE AWS_SESSION_TOKEN

backend=envs/local/bootstrap.s3.tfbackend
bucket="$(sed -n 's/^bucket *= *"\(.*\)"/\1/p' "$backend")"
bootstrap_key="$(sed -n 's/^key *= *"\(.*\)"/\1/p' "$backend")"
[ -n "$bucket" ] && [ -n "$bootstrap_key" ] || { echo "audit: no bucket or key in $backend" >&2; exit 2; }

declared="$(mktemp)"
trap 'rm -f "$declared"' EXIT
echo "$bootstrap_key" >"$declared"
for v in envs/local/*.*.tfvars; do
  [ -f "$v" ] || continue
  b="$(basename "$v" .tfvars)"
  case " ${AUDIT_ENVS:-dev} " in *" ${b#*.} "*) ;; *) continue ;; esac
  echo "${b%%.*}/${b#*.}/terraform.tfstate" >>"$declared"
done

bash scripts/audit-state-keys.sh --bucket "$bucket" --declared "$declared" bootstrap stacks
