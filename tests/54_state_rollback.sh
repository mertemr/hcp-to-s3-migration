#!/usr/bin/env bash
# state-migration: "Restore previous version", also as the stack's own apply role (not break-glass).
# Runs on its own environment, rbtest (state key network/rbtest/terraform.tfstate, VPC 10.44.0.0/16),
# so network/dev and app/dev are never touched; their state objects' ETags are compared at the end.
#   1. apply network/rbtest, remember the object bytes (sha256) and serial
#   2. a deliberately bad push: same lineage, serial+1, one resource removed -> plan exits 2
#   3. make state-rollback LIST=1 shows both versions; make state-rollback restores the previous one:
#      the current object has the original bytes again, as a NEW version (nothing deleted), plan exits 0
#   4. a lock object makes the rollback refuse; a version with another lineage is refused unless
#      ALLOW_LINEAGE_CHANGE=1
# Cleanup (start and end): destroy rbtest, delete every version under network/rbtest/ as break-glass,
# re-init stacks/network for dev. Needs Floci and `make bootstrap`.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE VERSION_ID ALLOW_LINEAGE_CHANGE

fail() { echo "FAIL: $*" >&2; exit 1; }

aws sts get-caller-identity >/dev/null 2>&1 || fail "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"
if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"; else tf=terraform; fi
bucket="$(sed -n 's/^bucket *= *"\(.*\)"/\1/p' envs/local/rbtest.s3.tfbackend)"
kms="$(sed -n 's/^kms_key_id *= *"\(.*\)"/\1/p' envs/local/rbtest.s3.tfbackend)"
aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 || fail "bucket $bucket missing (run 'make bootstrap')"
bg_arn="$("$tf" -chdir=bootstrap output -raw break_glass_role_arn)" || fail "no break_glass_role_arn output (run 'make bootstrap')"

stack=network env_name=rbtest
prefix="$stack/$env_name/"
key="${prefix}terraform.tfstate"
work="$(mktemp -d)"
tfs() { bash scripts/tf.sh "$stack" "$env_name" "$@"; }
rollback() { make --no-print-directory state-rollback STACK="$stack" ENV="$env_name" "$@" 2>&1; }

etag() { aws s3api head-object --bucket "$bucket" --key "$1" --query ETag --output text 2>/dev/null || echo absent; }
versions() { aws s3api list-object-versions --bucket "$bucket" --prefix "$prefix" --output json | jq '[.Versions[]?, .DeleteMarkers[]?] | length'; }
nversions() { aws s3api list-object-versions --bucket "$bucket" --prefix "$key" --output json | jq --arg k "$key" '[.Versions[]? | select(.Key == $k)] | length'; }
current_sha() { aws s3 cp "s3://$bucket/$key" - | sha256sum | cut -d' ' -f1; }

purge() { # every version and delete marker under network/rbtest/, as break-glass (state deletes need it)
  local ak sk st k v
  read -r ak sk st < <(aws sts assume-role --role-arn "$bg_arn" --role-session-name t54 \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text) || return 1
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] || continue
    AWS_ACCESS_KEY_ID="$ak" AWS_SECRET_ACCESS_KEY="$sk" AWS_SESSION_TOKEN="$st" \
      aws s3api delete-object --bucket "$bucket" --key "$k" --version-id "$v" >/dev/null || return 1
  done < <(aws s3api list-object-versions --bucket "$bucket" --prefix "$prefix" --output json \
    | jq -r '[.Versions[]?, .DeleteMarkers[]?] | .[] | [.Key, .VersionId] | @tsv')
  [ "$(versions)" = 0 ]
}

orphan_vpc_cleanup() { # a failed run can leave a VPC whose subnets the (broken) state no longer lists
  local v s
  for v in $(aws ec2 describe-vpcs --filters Name=cidr,Values=10.44.0.0/16 --query 'Vpcs[].VpcId' --output text); do
    for s in $(aws ec2 describe-subnets --filters Name=vpc-id,Values="$v" --query 'Subnets[].SubnetId' --output text); do
      aws ec2 delete-subnet --subnet-id "$s" >/dev/null || return 1
    done
    aws ec2 delete-vpc --vpc-id "$v" >/dev/null || return 1
  done
}

reset_rbtest() {
  if [ "$(etag "$key")" != absent ]; then
    tfs init -reconfigure >/dev/null || return 1
    timeout 120 bash scripts/tf.sh "$stack" "$env_name" destroy -auto-approve >/dev/null 2>&1 || orphan_vpc_cleanup || return 1
  fi
  purge || return 1
  # Leave the stack initialised for dev, as tests 40/42 and `make plan` expect.
  bash scripts/tf.sh "$stack" dev init -reconfigure >/dev/null
}

cleanup() {
  local rc=$?
  reset_rbtest || echo "WARN: could not fully clean up $stack/$env_name (state under s3://$bucket/$prefix)" >&2
  rm -rf "$work"
  exit "$rc"
}

dev_before="$(etag network/dev/terraform.tfstate) $(etag app/dev/terraform.tfstate)"
reset_rbtest || fail "could not clean up a previous run's $stack/$env_name"
trap cleanup EXIT

# --- Setup: a good state, then a bad push --------------------------------------------------------
tfs init -reconfigure >/dev/null || fail "init for $stack/$env_name failed"
tfs apply -auto-approve >/dev/null || fail "apply of $stack/$env_name failed"
good_sha="$(current_sha)"
good_serial="$(aws s3 cp "s3://$bucket/$key" - | jq .serial)"
good_lineage="$(aws s3 cp "s3://$bucket/$key" - | jq -r .lineage)"
n_good="$(nversions)"
rc=0; tfs plan -detailed-exitcode >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] || fail "plan after apply exited $rc, expected 0"

# Valid for Terraform (same lineage, higher serial), wrong for the infrastructure: one subnet forgotten.
aws s3 cp "s3://$bucket/$key" - | jq '.serial += 1
  | .resources |= (to_entries | (map(select(.value.type == "aws_subnet")) | .[0].key) as $drop
                   | map(select(.key != $drop)) | map(.value))' >"$work/bad.tfstate"
[ "$(jq '.resources | length' "$work/bad.tfstate")" -lt "$(aws s3 cp "s3://$bucket/$key" - | jq '.resources | length')" ] \
  || fail "could not build the bad state (no aws_subnet resource to drop)"
tfs state push "$work/bad.tfstate" >/dev/null 2>&1 || fail "terraform state push of the bad state was refused"
[ "$(current_sha)" != "$good_sha" ] || fail "the bad push did not change the state object"
rc=0; tfs plan -detailed-exitcode >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "plan after the bad push exited $rc, expected 2 (changes)"
# Terraform may bump the serial of a pushed state again, so read the real one back.
bad_serial="$(aws s3 cp "s3://$bucket/$key" - | jq .serial)"
[ "$bad_serial" -gt "$good_serial" ] || fail "bad state serial $bad_serial is not above $good_serial"
echo "PASS: bad push is real (serial $good_serial -> $bad_serial, plan exit 2)"

# --- Restore previous version --------------------------------------------------------------------
n_bad="$(nversions)"
out="$(rollback LIST=1)" || { echo "$out" >&2; fail "make state-rollback LIST=1 failed"; }
grep -q "(current)" <<<"$out" && grep -q "$good_lineage" <<<"$out" \
  && grep -Eq "(^| )$bad_serial " <<<"$out" && grep -Eq "(^| )$good_serial " <<<"$out" \
  || { echo "$out" >&2; fail "--list output lacks the current marker, lineage or serials"; }
[ "$(nversions)" = "$n_bad" ] || fail "--list changed the versions"
echo "PASS: --list shows versions with serial and lineage"

out="$(rollback)" || { echo "$out" >&2; fail "make state-rollback failed after a bad push"; }
[ "$(current_sha)" = "$good_sha" ] || { echo "$out" >&2; fail "current object bytes differ from the original version"; }
[ "$(nversions)" = "$((n_bad + 1))" ] || fail "rollback should add exactly one version (copy, no delete): $n_bad -> $(nversions)"
rc=0; tfs plan -detailed-exitcode >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] || fail "plan after rollback exited $rc, expected 0"
grep -q "serial $good_serial" <<<"$out" || { echo "$out" >&2; fail "rollback did not print the restored serial $good_serial"; }
echo "PASS: Restore previous version (bytes equal the original, one new version, plan exit 0)"

# --- The apply role can roll back its own stack, not another one ---------------------------------
# state-rollback.sh uses list-object-versions --prefix <key>, get-object --version-id and copy-object
# from a version. Locally the script always runs with the Floci root credentials, so the same calls
# are made here directly with assumed apply-role credentials.
creds() { # <role-arn>: "ak sk st"
  aws sts assume-role --role-arn "$1" --role-session-name t54 \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text
}
as_role() { local ak sk st; read -r ak sk st <<<"$1"; shift; AWS_ACCESS_KEY_ID="$ak" AWS_SECRET_ACCESS_KEY="$sk" AWS_SESSION_TOKEN="$st" aws "$@" 2>&1; }
net_creds="$(creds "$("$tf" -chdir=bootstrap output -json apply_role_arns | jq -r .network)")" || fail "cannot assume hcps3-apply-network"
app_creds="$(creds "$("$tf" -chdir=bootstrap output -json apply_role_arns | jq -r .app)")" || fail "cannot assume hcps3-apply-app"
cur_vid="$(aws s3api list-object-versions --bucket "$bucket" --prefix "$key" --output json | jq -r --arg k "$key" '.Versions[] | select(.Key == $k and .IsLatest) | .VersionId')"
before="$(etag "$key")"
# ListBucketVersions is allowed with s3:prefix = network/*. Floci evaluates s3:prefix for ListBucket
# but not for ListBucketVersions (docs/emulator-notes.md), so locally only the statement is checked.
aws iam get-role-policy --role-name hcps3-apply-network --policy-name state-apply --output json \
  | jq -e '.PolicyDocument.Statement[] | select(.Sid == "OwnPrefixVersions" and .Action == "s3:ListBucketVersions"
      and .Condition.StringLike["s3:prefix"] == "network/*")' >/dev/null || fail "apply-network lacks ListBucketVersions on network/*"
if out="$(as_role "$net_creds" s3api list-object-versions --bucket "$bucket" --prefix "$key")"; then
  echo "ok: apply-network lists versions of $key"
else
  grep -q AccessDenied <<<"$out" || fail "apply-network list-object-versions failed: $out"
  echo "SKIP (Floci): apply-network list-object-versions with s3:prefix=network/* is AWS-only (statement present)"
fi
out="$(as_role "$net_creds" s3api get-object --bucket "$bucket" --key "$key" --version-id "$cur_vid" "$work/v")" || fail "apply-network could not read a version of $key: $out"
out="$(as_role "$net_creds" s3api copy-object --bucket "$bucket" --key "$key" --copy-source "$bucket/$key?versionId=$cur_vid" \
  --server-side-encryption aws:kms --ssekms-key-id "$kms")" || fail "apply-network could not copy a version over $key: $out"
[ "$(current_sha)" = "$good_sha" ] || fail "copy of the current version changed the state bytes"
for call in "list-object-versions --bucket $bucket --prefix $key" "get-object --bucket $bucket --key $key --version-id $cur_vid $work/v2"; do
  # shellcheck disable=SC2086
  out="$(as_role "$app_creds" s3api $call)" && fail "apply-app could run $call on the network stack"
  grep -q AccessDenied <<<"$out" || fail "apply-app $call failed, but not with AccessDenied: $out"
done
out="$(as_role "$net_creds" s3api list-object-versions --bucket "$bucket" --prefix app/)" && fail "apply-network listed versions under app/"
grep -q AccessDenied <<<"$out" || fail "apply-network listing app/ failed, but not with AccessDenied: $out"
[ "$before" != absent ] || fail "state object vanished"
echo "PASS: apply role rolls back its own stack (list, versioned get, copy) and is denied on another stack"

# --- Guards --------------------------------------------------------------------------------------
# Lock held: refuse, change nothing.
before="$(etag "$key")"
printf '{"ID":"t54"}' | aws s3 cp - "s3://$bucket/$key.tflock" --sse aws:kms --sse-kms-key-id "$kms" >/dev/null || fail "cannot create the lock object"
rc=0; out="$(rollback)" || rc=$?
aws s3api delete-object --bucket "$bucket" --key "$key.tflock" >/dev/null 2>&1 || true
[ "$rc" -ne 0 ] && grep -q 'tflock exists' <<<"$out" || { echo "$out" >&2; fail "rollback did not refuse while the lock object existed"; }
[ "$(etag "$key")" = "$before" ] || fail "rollback changed the state although the lock existed"
echo "PASS: rollback refuses while the state is locked"

# Another lineage: refuse unless allowed.
jq '.lineage = "00000000-0000-0000-0000-000000000000" | .serial += 5' <<<"$(aws s3 cp "s3://$bucket/$key" -)" >"$work/other.tfstate"
aws s3 cp "$work/other.tfstate" "s3://$bucket/$key" --sse aws:kms --sse-kms-key-id "$kms" >/dev/null || fail "cannot write the other-lineage object"
rc=0; out="$(rollback)" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'different state history' <<<"$out" || { echo "$out" >&2; fail "rollback across lineages was not refused"; }
out="$(ALLOW_LINEAGE_CHANGE=1 rollback)" || { echo "$out" >&2; fail "ALLOW_LINEAGE_CHANGE=1 rollback failed"; }
[ "$(aws s3 cp "s3://$bucket/$key" - | jq -r .lineage)" = "$good_lineage" ] || fail "ALLOW_LINEAGE_CHANGE=1 did not restore the previous lineage"
echo "PASS: lineage change refused unless ALLOW_LINEAGE_CHANGE=1"

# --- Cleanup and the real stacks -----------------------------------------------------------------
trap - EXIT
reset_rbtest || fail "cleanup of $stack/$env_name failed"
rm -rf "$work"
[ "$(versions)" = 0 ] || fail "objects left under s3://$bucket/$prefix"
dev_after="$(etag network/dev/terraform.tfstate) $(etag app/dev/terraform.tfstate)"
[ "$dev_after" = "$dev_before" ] || fail "network/dev or app/dev state changed: $dev_before -> $dev_after"
echo "OK: rbtest cleaned up; network/dev and app/dev state unchanged ($dev_after)"
