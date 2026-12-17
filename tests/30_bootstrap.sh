#!/usr/bin/env bash
# state-backend: "Bucket configuration check".
# Runs `make bootstrap` twice (the second run must change nothing), then reads the bucket
# configuration back with the AWS CLI: versioning Enabled, default encryption aws:kms with the
# bootstrap KMS key, every public access block flag true, and the bootstrap state object stored in
# the bucket with SSE-KMS. Needs Floci (make up). Leaves the bucket in place for later tests.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE

fail() { echo "FAIL: $*" >&2; exit 1; }

aws sts get-caller-identity >/dev/null 2>&1 || fail "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"

if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"; else tf=terraform; fi
bucket="$(sed -n 's/^bucket_name *= *"\(.*\)"/\1/p' envs/local/bootstrap.tfvars)"
[ -n "$bucket" ] || fail "no bucket_name in envs/local/bootstrap.tfvars"

make bootstrap >/dev/null || fail "first make bootstrap failed"
out="$(make bootstrap 2>&1)" || { echo "$out" >&2; fail "second make bootstrap failed"; }
grep -q 'Apply complete! Resources: 0 added, 0 changed, 0 destroyed' <<<"$out" \
  || { echo "$out" >&2; fail "second make bootstrap was not a no-op"; }
[ ! -e bootstrap/terraform-local.tfstate ] && [ ! -e bootstrap/_backend_override.tf ] \
  || fail "local state or backend override left behind in bootstrap/"

key_arn="$("$tf" -chdir=bootstrap output -raw kms_key_arn)"
alias_name="$("$tf" -chdir=bootstrap output -raw kms_alias)"
key_id="${key_arn##*/}"
[ "$(aws kms describe-key --key-id "$alias_name" --query KeyMetadata.KeyId --output text)" = "$key_id" ] \
  || fail "alias $alias_name does not point at key $key_id"

v="$(aws s3api get-bucket-versioning --bucket "$bucket" --query Status --output text)"
[ "$v" = Enabled ] || fail "versioning is '$v', expected Enabled"

enc="$(aws s3api get-bucket-encryption --bucket "$bucket" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault' --output json)"
algo="$(jq -r .SSEAlgorithm <<<"$enc")"
kms="$(jq -r .KMSMasterKeyID <<<"$enc")"
[ "$algo" = aws:kms ] || fail "default encryption is '$algo', expected aws:kms"
case "$kms" in
  "$key_arn" | "$key_id" | "$alias_name") ;;
  *) fail "default encryption key is '$kms', expected $key_arn" ;;
esac

pab="$(aws s3api get-public-access-block --bucket "$bucket" --query PublicAccessBlockConfiguration --output json)"
for flag in BlockPublicAcls IgnorePublicAcls BlockPublicPolicy RestrictPublicBuckets; do
  [ "$(jq -r ".$flag" <<<"$pab")" = true ] || fail "public access block $flag is not true: $pab"
done

sse="$(aws s3api head-object --bucket "$bucket" --key bootstrap/terraform.tfstate --query ServerSideEncryption --output text 2>/dev/null)" \
  || fail "state object bootstrap/terraform.tfstate not found in $bucket"
[ "$sse" = aws:kms ] || fail "state object ServerSideEncryption is '$sse', expected aws:kms"

echo "PASS: bucket $bucket: versioning Enabled, default SSE aws:kms ($kms), public access fully blocked, state stored with aws:kms"
