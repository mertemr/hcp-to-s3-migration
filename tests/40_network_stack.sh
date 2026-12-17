#!/usr/bin/env bash
# state-backend: "Stack initialises from env file" (network stack).
# `scripts/tf.sh network dev init` must read the shared envs/local/dev.s3.tfbackend plus the key
# network/dev/terraform.tfstate. After an apply the state object exists at exactly that key with
# SSE-KMS, nothing is stored at a wrong key (bucket root, env:/ workspace prefix, default key),
# the VPC carries the migration-demo tags, no security group rule is open to 0.0.0.0/0, and a
# second apply plans no changes. Needs Floci and `make bootstrap`. Leaves the stack applied.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE

fail() { echo "FAIL: $*" >&2; exit 1; }
tf() { bash scripts/tf.sh network dev "$@"; }

bucket="$(sed -n 's/^bucket *= *"\(.*\)"/\1/p' envs/local/dev.s3.tfbackend)"
key="network/dev/terraform.tfstate"

aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 || fail "bucket $bucket missing (run 'make up' and 'make bootstrap')"

# Backend file must not hard-code a key; the key comes from tf.sh.
grep -Eq '^key *=' envs/local/dev.s3.tfbackend && fail "envs/local/dev.s3.tfbackend must not set key"
grep -q 'use_lockfile *= *true' envs/local/dev.s3.tfbackend || fail "use_lockfile = true missing in backend file"

# Start from a clean init so a stale .terraform/ cannot hide a wrong key.
rm -rf stacks/network/.terraform
tf init -reconfigure >/dev/null || fail "terraform init failed"
tf apply -auto-approve >/dev/null || fail "terraform apply failed"

head="$(aws s3api head-object --bucket "$bucket" --key "$key" 2>&1)" || fail "no state object at s3://$bucket/$key: $head"
sse="$(jq -r .ServerSideEncryption <<<"$head")"
[ "$sse" = "aws:kms" ] || fail "state object SSE is '$sse', expected aws:kms"
[ "$(aws s3api list-objects-v2 --bucket "$bucket" --prefix network/ --query 'Contents[?ends_with(Key, `.tfstate`)].Key | join(`,`, @)' --output text)" = "$key" ] \
  || fail "unexpected state objects under network/"

for wrong in terraform.tfstate "env:/dev/$key" "env:/default/$key" network/terraform.tfstate dev/terraform.tfstate; do
  if aws s3api head-object --bucket "$bucket" --key "$wrong" >/dev/null 2>&1; then
    fail "state object found at wrong key $wrong"
  fi
done

# Tags on the VPC come from the provider default_tags.
vpc_id="$(tf output -raw vpc_id)"
found="$(aws ec2 describe-vpcs --filters Name=tag:migration-demo:stack,Values=network Name=tag:migration-demo:env,Values=dev \
  --query 'Vpcs[].VpcId' --output json)"
jq -e --arg id "$vpc_id" 'index($id) != null' <<<"$found" >/dev/null || fail "VPC $vpc_id not found by migration-demo tags: $found"

# Security group: no rule open to the world.
sg_id="$(tf output -raw security_group_id)"
rules="$(aws ec2 describe-security-groups --group-ids "$sg_id" --query 'SecurityGroups[0]' --output json)"
jq -e '[.IpPermissions[]?, .IpPermissionsEgress[]? | .IpRanges[]?.CidrIp] | index("0.0.0.0/0") == null' <<<"$rules" >/dev/null \
  || fail "security group $sg_id has a rule open to 0.0.0.0/0: $rules"
jq -e '(.IpPermissions | length) == 0' <<<"$rules" >/dev/null || fail "security group $sg_id has ingress rules"

# Second apply: nothing to change.
rc=0
tf plan -detailed-exitcode >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] || fail "second plan exit code $rc, expected 0 (no changes)"

echo "OK: network state at s3://$bucket/$key (SSE aws:kms), tags present, no open rules, plan clean"
