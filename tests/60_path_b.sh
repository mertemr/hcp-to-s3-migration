#!/usr/bin/env bash
# state-migration: "Lost state recovered", "Import is idempotent".
# Runs on its own environment, pbtest (state keys network/pbtest/ and app/pbtest/, VPC 10.45.0.0/16),
# so network/dev and app/dev are never touched; their state objects' ETags are compared at the end.
# The spec words the scenarios with app/dev; the procedure is the same for every env.
#   1. apply network/pbtest and app/pbtest, record `state list` of both
#   2. delete every version of the app/pbtest state (break-glass): plan now wants to create everything
#   3. guard: with one SSM parameter changed out of band, make path-b stops (the plan would update it),
#      writes no state and leaves no staged files behind
#   4. Lost state recovered: make path-b STACK=app ENV=pbtest imports every resource (for_each over
#      the config parameters included), state list as before, plan -detailed-exitcode 0
#   5. Import is idempotent: a second run imports nothing, the state object is unchanged, plan 0
#   6. the same for network/pbtest (for_each over the subnets); app/pbtest still plans clean on top
# Cleanup (start and end): destroy app and network pbtest (or delete leftovers by name/CIDR when their
# state is gone), delete every version under app/pbtest/ and network/pbtest/ as break-glass, re-init
# both stacks for dev. Needs Floci and `make bootstrap`.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE

fail() { echo "FAIL: $*" >&2; exit 1; }

aws sts get-caller-identity >/dev/null 2>&1 || fail "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"
if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"; else tf=terraform; fi
bucket="$(sed -n 's/^bucket *= *"\(.*\)"/\1/p' envs/local/pbtest.s3.tfbackend)"
aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 || fail "bucket $bucket missing (run 'make bootstrap')"
bg_arn="$("$tf" -chdir=bootstrap output -raw break_glass_role_arn)" || fail "no break_glass_role_arn output (run 'make bootstrap')"

env_name=pbtest
cidr=10.45.0.0/16
prefix="hcps3-$env_name"
work="$(mktemp -d)"
tfs() { local s="$1"; shift; bash scripts/tf.sh "$s" "$env_name" "$@"; }
pathb() { make --no-print-directory path-b STACK="$1" ENV="$env_name" 2>&1; }
key() { echo "$1/$env_name/terraform.tfstate"; }

etag() { aws s3api head-object --bucket "$bucket" --key "$1" --query ETag --output text 2>/dev/null || echo absent; }
versions() { aws s3api list-object-versions --bucket "$bucket" --prefix "$1/$env_name/" --output json | jq '[.Versions[]?, .DeleteMarkers[]?] | length'; }
plan_rc() { local rc=0; tfs "$1" plan -detailed-exitcode >/dev/null 2>&1 || rc=$?; echo "$rc"; }

purge() { # <stack>: every version and delete marker under <stack>/pbtest/, as break-glass (state deletes need it)
  local ak sk st k v
  read -r ak sk st < <(aws sts assume-role --role-arn "$bg_arn" --role-session-name t60 \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text) || return 1
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] || continue
    AWS_ACCESS_KEY_ID="$ak" AWS_SECRET_ACCESS_KEY="$sk" AWS_SESSION_TOKEN="$st" \
      aws s3api delete-object --bucket "$bucket" --key "$k" --version-id "$v" >/dev/null || return 1
  done < <(aws s3api list-object-versions --bucket "$bucket" --prefix "$1/$env_name/" --output json \
    | jq -r '[.Versions[]?, .DeleteMarkers[]?] | .[] | [.Key, .VersionId] | @tsv')
  [ "$(versions "$1")" = 0 ]
}

orphan_app_cleanup() { # app resources whose state is gone (a failed run between delete and recovery)
  local b n
  for b in $(aws s3api list-buckets --query "Buckets[?starts_with(Name, '$prefix-app-artifacts-')].Name" --output text); do
    aws s3 rm "s3://$b" --recursive >/dev/null || return 1
    aws s3api list-object-versions --bucket "$b" --output json \
      | jq -r '[.Versions[]?, .DeleteMarkers[]?] | .[] | [.Key, .VersionId] | @tsv' \
      | while IFS=$'\t' read -r k v; do aws s3api delete-object --bucket "$b" --key "$k" --version-id "$v" >/dev/null; done
    aws s3api delete-bucket --bucket "$b" >/dev/null || return 1
  done
  for n in $(aws ssm get-parameters-by-path --path "/$prefix/app" --query 'Parameters[].Name' --output text); do
    aws ssm delete-parameter --name "$n" >/dev/null || return 1
  done
  if aws iam get-role --role-name "$prefix-app-task" >/dev/null 2>&1; then
    aws iam delete-role-policy --role-name "$prefix-app-task" --policy-name app-access >/dev/null 2>&1 || true
    aws iam delete-role --role-name "$prefix-app-task" >/dev/null || return 1
  fi
}

orphan_vpc_cleanup() { # network resources whose state is gone, found by the pbtest CIDR
  local v s g
  for v in $(aws ec2 describe-vpcs --filters Name=cidr,Values="$cidr" --query 'Vpcs[].VpcId' --output text); do
    for g in $(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$v" --query "SecurityGroups[?GroupName!='default'].GroupId" --output text); do
      aws ec2 delete-security-group --group-id "$g" >/dev/null || return 1
    done
    for s in $(aws ec2 describe-subnets --filters Name=vpc-id,Values="$v" --query 'Subnets[].SubnetId' --output text); do
      aws ec2 delete-subnet --subnet-id "$s" >/dev/null || return 1
    done
    aws ec2 delete-vpc --vpc-id "$v" >/dev/null || return 1
  done
}

destroy_stack() { # <stack>: destroy through Terraform when a state exists; leftovers go by name/CIDR
  if [ "$(etag "$(key "$1")")" != absent ]; then
    tfs "$1" init -reconfigure >/dev/null 2>&1 && timeout 180 bash scripts/tf.sh "$1" "$env_name" destroy -auto-approve >/dev/null 2>&1 || true
  fi
}

reset_pbtest() {
  destroy_stack app
  orphan_app_cleanup || return 1
  destroy_stack network
  orphan_vpc_cleanup || return 1
  purge app && purge network || return 1
  # Leave both stacks initialised for dev, as tests 40/42 and `make plan` expect.
  bash scripts/tf.sh network dev init -reconfigure >/dev/null && bash scripts/tf.sh app dev init -reconfigure >/dev/null
}

cleanup() {
  local rc=$?
  rm -f stacks/*/imports_recovery.tf stacks/*/recovery.auto.tfvars.json
  reset_pbtest || echo "WARN: could not fully clean up $env_name (state under s3://$bucket/{app,network}/$env_name/)" >&2
  rm -rf "$work"
  exit "$rc"
}

dev_before="$(etag network/dev/terraform.tfstate) $(etag app/dev/terraform.tfstate)"
reset_pbtest || fail "could not clean up a previous run's $env_name stacks"
trap cleanup EXIT

# --- Setup: network and app applied on pbtest ---------------------------------------------------
for s in network app; do
  tfs "$s" init -reconfigure >/dev/null || fail "init for $s/$env_name failed"
  tfs "$s" apply -auto-approve >/dev/null || fail "apply of $s/$env_name failed"
  tfs "$s" state list >"$work/$s.before"
  [ "$(plan_rc "$s")" = 0 ] || fail "plan of $s/$env_name after apply is not clean"
done
grep -q '^aws_ssm_parameter.config\["log_level"\]$' "$work/app.before" || fail "app state lacks the for_each SSM parameters"
grep -q '^aws_subnet.private\["a"\]$' "$work/network.before" || fail "network state lacks the for_each subnets"
echo "PASS: setup ($(wc -l <"$work/network.before") network and $(wc -l <"$work/app.before") app resources)"

# --- Lose the app state ---------------------------------------------------------------------------
purge app || fail "could not delete the app/$env_name state"
[ "$(tfs app state list 2>/dev/null | wc -l)" = 0 ] || fail "app/$env_name state still lists resources after the delete"
[ "$(plan_rc app)" = 2 ] || fail "plan with the lost state should want to create everything (exit 2)"
echo "PASS: app/$env_name state deleted (every version); plan wants to recreate it"

# --- Guard: an out-of-band change makes the plan an update, not just imports -----------------------
param="/$prefix/app/log_level"
aws ssm put-parameter --name "$param" --type String --value debug --overwrite >/dev/null || fail "cannot change $param"
rc=0; out="$(pathb app)" || rc=$?
aws ssm put-parameter --name "$param" --type String --value info --overwrite >/dev/null || fail "cannot restore $param"
[ "$rc" -ne 0 ] && grep -q 'not import-only' <<<"$out" && grep -q 'update aws_ssm_parameter.config\["log_level"\]' <<<"$out" \
  || { echo "$out" >&2; fail "path-b did not stop on a plan that updates a resource"; }
[ "$(etag "$(key app)")" = absent ] || fail "path-b wrote a state although its guard stopped it"
ls stacks/app/imports_recovery.tf stacks/app/recovery.auto.tfvars.json >/dev/null 2>&1 && fail "path-b left its staged files in stacks/app"
echo "PASS: guard stops a plan that is not import-only; no state written, staged files removed"

# --- Lost state recovered -------------------------------------------------------------------------
out="$(pathb app)" || { echo "$out" >&2; fail "make path-b STACK=app ENV=$env_name failed"; }
grep -q 'applying 11 import(s)' <<<"$out" || { echo "$out" >&2; fail "expected 11 imports for app (for_each over 3 config parameters included)"; }
grep -q 'aws_ssm_parameter.config\["region"\] will be imported' <<<"$out" || { echo "$out" >&2; fail "the for_each import did not cover config[\"region\"]"; }
tfs app state list | diff -u "$work/app.before" - || fail "recovered app state does not list the same resources"
[ "$(plan_rc app)" = 0 ] || fail "plan after the recovery is not clean"
ls stacks/app/imports_recovery.tf stacks/app/recovery.auto.tfvars.json >/dev/null 2>&1 && fail "path-b left its staged files in stacks/app"
echo "PASS: Lost state recovered (app/$env_name, every resource back in state, plan exit 0, new lineage $(aws s3 cp "s3://$bucket/$(key app)" - | jq -r .lineage))"

# --- Import is idempotent -------------------------------------------------------------------------
before="$(etag "$(key app)")"
out="$(pathb app)" || { echo "$out" >&2; fail "second make path-b failed"; }
grep -q 'nothing to import' <<<"$out" && grep -q 'No changes' <<<"$out" || { echo "$out" >&2; fail "second run should import nothing and report no changes"; }
[ "$(etag "$(key app)")" = "$before" ] || fail "second run rewrote the app/$env_name state"
[ "$(plan_rc app)" = 0 ] || fail "plan after the second run is not clean"
echo "PASS: Import is idempotent (nothing imported, state object unchanged, plan exit 0)"

# --- Network too: for_each over the subnets -------------------------------------------------------
purge network || fail "could not delete the network/$env_name state"
out="$(pathb network)" || { echo "$out" >&2; fail "make path-b STACK=network ENV=$env_name failed"; }
grep -q 'applying 5 import(s)' <<<"$out" && grep -q 'aws_subnet.private\["b"\] will be imported' <<<"$out" \
  || { echo "$out" >&2; fail "expected 5 network imports with the for_each subnets"; }
tfs network state list | diff -u "$work/network.before" - || fail "recovered network state does not list the same resources"
[ "$(plan_rc network)" = 0 ] || fail "network plan after the recovery is not clean"
[ "$(plan_rc app)" = 0 ] || fail "app plan on top of the recovered network state is not clean"
echo "PASS: network/$env_name recovered too; app/$env_name still plans clean on its outputs"

# --- Cleanup and the real stacks -----------------------------------------------------------------
trap - EXIT
reset_pbtest || fail "cleanup of $env_name failed"
rm -rf "$work"
[ "$(versions app)" = 0 ] && [ "$(versions network)" = 0 ] || fail "objects left under s3://$bucket/{app,network}/$env_name/"
dev_after="$(etag network/dev/terraform.tfstate) $(etag app/dev/terraform.tfstate)"
[ "$dev_after" = "$dev_before" ] || fail "network/dev or app/dev state changed: $dev_before -> $dev_after"
echo "OK: $env_name cleaned up; network/dev and app/dev state unchanged ($dev_after)"
