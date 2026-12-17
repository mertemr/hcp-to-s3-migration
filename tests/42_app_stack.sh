#!/usr/bin/env bash
# state-backend: "Concurrent apply is blocked", on the real app stack (the lock probe in
# tests/10_state_lock.sh covers the network key on a throwaway bucket).
#
# 1. init + apply stacks/app; state must sit at app/dev/terraform.tfstate with SSE-KMS.
# 2. The vpc_id SSM parameter must equal the network stack's vpc_id output (terraform_remote_state).
# 3. One apply holds the lock (test hook var demo_slow_apply = a 20 s local-exec sleep); once the
#    .tflock object exists a second apply on the same key must fail with "Error acquiring the state
#    lock", the state ETag must be unchanged by it and the first apply's lock must still be there.
# 4. After the first apply finishes, a normal apply (hook off) removes the hook resource and a
#    final plan -detailed-exitcode must be 0.
#
# HCPS3_LOCK_OFF=1 re-inits the backend with use_lockfile=false: the scratch run that shows the
# concurrency assertion going red without the lock. Needs Floci and `make bootstrap`; applies the
# network stack when its state is missing. Leaves the app stack applied (with the lock on).
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE

fail() { echo "FAIL: $*" >&2; exit 1; }
tf() { bash scripts/tf.sh app dev "$@"; }

bucket="$(sed -n 's/^bucket *= *"\(.*\)"/\1/p' envs/local/dev.s3.tfbackend)"
key="app/dev/terraform.tfstate"
log_dir="$(mktemp -d)"
bg_pid=""
cleanup() {
  [ -n "$bg_pid" ] && kill -0 "$bg_pid" 2>/dev/null && { wait "$bg_pid" 2>/dev/null || true; }
  rm -rf "$log_dir"
}
trap cleanup EXIT

aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 || fail "bucket $bucket missing (run 'make up' and 'make bootstrap')"

# The network state must exist: the app stack reads it.
if ! aws s3api head-object --bucket "$bucket" --key network/dev/terraform.tfstate >/dev/null 2>&1; then
  bash scripts/tf.sh network dev init -reconfigure >/dev/null || fail "network init failed"
  bash scripts/tf.sh network dev apply -auto-approve >/dev/null || fail "network apply failed"
fi

# make bootstrap (tests/30) recreates the state bucket and so drops app/dev/terraform.tfstate, while
# the app resources stay in Floci. Without state, remove those leftovers so the apply starts clean.
if ! aws s3api head-object --bucket "$bucket" --key "$key" >/dev/null 2>&1; then
  app_bucket=hcps3-dev-app-artifacts-000000000000
  if aws s3api head-bucket --bucket "$app_bucket" >/dev/null 2>&1 \
    || aws iam get-role --role-name hcps3-dev-app-task >/dev/null 2>&1 \
    || aws ssm get-parameter --name /hcps3-dev/app/log_level >/dev/null 2>&1; then
    echo "WARN: app state missing but resources exist — emulator was reset?" >&2
  fi
  if aws s3api head-bucket --bucket "$app_bucket" >/dev/null 2>&1; then
    aws s3 rb "s3://$app_bucket" --force >/dev/null 2>&1 || fail "could not remove leftover bucket $app_bucket"
  fi
  for p in log_level feature_flag region vpc_id api_token; do
    aws ssm delete-parameter --name "/hcps3-dev/app/$p" >/dev/null 2>&1 || true
  done
  aws iam delete-role-policy --role-name hcps3-dev-app-task --policy-name app-access >/dev/null 2>&1 || true
  aws iam delete-role --role-name hcps3-dev-app-task >/dev/null 2>&1 || true
fi

rm -rf stacks/app/.terraform
init_extra=()
[ "${HCPS3_LOCK_OFF:-0}" = 1 ] && init_extra=(-backend-config=use_lockfile=false)
tf init -reconfigure "${init_extra[@]}" >/dev/null || fail "terraform init failed"
tf apply -auto-approve >/dev/null || fail "terraform apply failed"

# 1. State object at the app key, SSE-KMS.
head="$(aws s3api head-object --bucket "$bucket" --key "$key" 2>&1)" || fail "no state object at s3://$bucket/$key: $head"
sse="$(jq -r .ServerSideEncryption <<<"$head")"
[ "$sse" = "aws:kms" ] || fail "state object SSE is '$sse', expected aws:kms"

# 2. vpc_id parameter equals the network output.
net_vpc="$(bash scripts/tf.sh network dev output -raw vpc_id)"
param_vpc="$(aws ssm get-parameter --name /hcps3-dev/app/vpc_id --query Parameter.Value --output text)"
[ -n "$net_vpc" ] && [ "$param_vpc" = "$net_vpc" ] || fail "SSM vpc_id '$param_vpc' != network vpc_id '$net_vpc'"
[ "$(tf output -raw consumed_vpc_id)" = "$net_vpc" ] || fail "consumed_vpc_id output differs from the network vpc_id"

# 3. Concurrent apply.
etag() { aws s3api head-object --bucket "$bucket" --key "$key" --query ETag --output text; }
tf apply -auto-approve -var demo_slow_apply=true >"$log_dir/first.log" 2>&1 &
bg_pid=$!
held=0
for _ in $(seq 1 60); do
  if aws s3api head-object --bucket "$bucket" --key "$key.tflock" >/dev/null 2>&1; then held=1; break; fi
  kill -0 "$bg_pid" 2>/dev/null || break
  sleep 0.5
done
[ "$held" = 1 ] || { cat "$log_dir/first.log" >&2; fail "first apply never took the lock ($key.tflock not found)"; }

etag_before="$(etag)"
rc=0
tf apply -auto-approve -lock-timeout=0s >"$log_dir/second.log" 2>&1 || rc=$?
etag_after="$(etag)"
lock_still_there=0
aws s3api head-object --bucket "$bucket" --key "$key.tflock" >/dev/null 2>&1 && lock_still_there=1

first_rc=0
wait "$bg_pid" || first_rc=$?
bg_pid=""

[ "$rc" -ne 0 ] || fail "second apply succeeded while the first held the lock (use_lockfile off?)"
grep -q "Error acquiring the state lock" "$log_dir/second.log" || { cat "$log_dir/second.log" >&2; fail "second apply failed, but not with a state lock error"; }
[ "$etag_before" = "$etag_after" ] || fail "state ETag changed during the blocked apply: $etag_before -> $etag_after"
[ "$lock_still_there" = 1 ] || fail "the first apply's lock object vanished while it was still running"
[ "$first_rc" -eq 0 ] || { cat "$log_dir/first.log" >&2; fail "first apply exited $first_rc"; }

# 4. Back to the default (hook off): the hook resource is removed and the plan is clean.
tf apply -auto-approve >/dev/null || fail "cleanup apply failed"
rc=0
tf plan -detailed-exitcode >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] || fail "final plan exit code $rc, expected 0 (no changes)"

echo "OK: app state at s3://$bucket/$key (SSE aws:kms), vpc_id from network state, second apply blocked by the lock (ETag $etag_after unchanged), plan clean"
