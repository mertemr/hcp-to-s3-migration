#!/usr/bin/env bash
# state-backend: "Unencrypted PUT rejected", "Non-TLS request rejected", "Apply role cannot delete state".
# Applies the bootstrap (idempotent), then acts as a throwaway role whose IAM policy allows s3:* and
# kms:* on everything, so only the bucket policy can produce a denial:
#   - put without SSE -> AccessDenied; put with aws:kms -> allowed (control)
#   - delete of <prefix>/terraform.tfstate (object and version) -> AccessDenied, object remains;
#     delete of <prefix>/terraform.tfstate.tflock -> allowed
#   - the applied policy contains the aws:SecureTransport=false deny (behaviour is AWS-only)
#   - bucket-level actions (PutBucketVersioning, DeleteBucketPolicy) -> AccessDenied, versioning stays Enabled
#   - put with another KMS key id -> AccessDenied; with the state key (id, alias ARN, bare alias) -> allowed
# Cleanup: state objects can only be deleted by the break-glass role, which `make bootstrap` creates,
# so the test assumes it. Needs Floci (make up).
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

make bootstrap >/dev/null || fail "make bootstrap failed (the bucket policy must not block the backend's own writes)"
out="$(make bootstrap 2>&1)" || { echo "$out" >&2; fail "second make bootstrap failed"; }
grep -q 'Apply complete! Resources: 0 added, 0 changed, 0 destroyed' <<<"$out" \
  || { echo "$out" >&2; fail "second make bootstrap was not a no-op"; }

key_arn="$("$tf" -chdir=bootstrap output -raw kms_key_arn)"
key_alias="$("$tf" -chdir=bootstrap output -raw kms_alias)"
bg_name="$("$tf" -chdir=bootstrap output -raw break_glass_role_arn)"; bg_name="${bg_name##*/}"
[ -n "$bg_name" ] || fail "no break_glass_role_arn output"
account="$(aws sts get-caller-identity --query Account --output text)"
suffix="$(date +%s)$RANDOM"
role="hcps3-t32-$suffix"
prefix="zz-test-$suffix"
state_key="$prefix/terraform.tfstate"
lock_key="$prefix/terraform.tfstate.tflock"
work="$(mktemp -d)"
other_key=""

# as_creds <credfile> <aws args...>: run the aws CLI with an assumed role's credentials.
as_creds() { local f="$1"; shift; ( source "$f"; aws "$@" ); }

# assume <role-name> <outfile>
assume() {
  local out ak sk st
  out="$(aws sts assume-role --role-arn "arn:aws:iam::${account}:role/$1" --role-session-name t32 \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)" || return 1
  read -r ak sk st <<<"$out"
  printf 'export AWS_ACCESS_KEY_ID=%q AWS_SECRET_ACCESS_KEY=%q AWS_SESSION_TOKEN=%q\n' "$ak" "$sk" "$st" >"$2"
}

make_role() {
  aws iam create-role --role-name "$1" --assume-role-policy-document \
    "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"arn:aws:iam::${account}:root\"},\"Action\":\"sts:AssumeRole\"}]}" >/dev/null
  aws iam put-role-policy --role-name "$1" --policy-name inline --policy-document \
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:*","kms:*"],"Resource":"*"}]}' >/dev/null
}

drop_role() { aws iam delete-role-policy --role-name "$1" --policy-name inline >/dev/null 2>&1 || true; aws iam delete-role --role-name "$1" >/dev/null 2>&1 || true; }

cleanup() {
  local rc=$? left=0 k v left_n
  # Remove every version and delete marker under the test prefix (state, lock, plain.txt, pinned.txt, ...)
  # as the break-glass role (the only principal allowed to delete the state keys).
  if assume "$bg_name" "$work/bg" 2>/dev/null; then
    while IFS=$'\t' read -r k v; do
      [ -n "$k" ] || continue
      as_creds "$work/bg" s3api delete-object --bucket "$bucket" --key "$k" --version-id "$v" >/dev/null 2>&1 || left=1
    done < <(aws s3api list-object-versions --bucket "$bucket" --prefix "$prefix/" --output json 2>/dev/null \
      | jq -r '[.Versions[]?, .DeleteMarkers[]?] | .[] | [.Key, .VersionId] | @tsv' || true)
    left_n="$(aws s3api list-object-versions --bucket "$bucket" --prefix "$prefix/" --output json 2>/dev/null \
      | jq '[.Versions[]?, .DeleteMarkers[]?] | length' || echo 1)"
    [ "$left_n" = 0 ] || left=1
  else
    left=1
  fi
  [ "$left" = 0 ] || echo "WARN: could not remove test objects under s3://$bucket/$prefix/ (break-glass role not assumable)" >&2
  drop_role "$role"
  [ -z "$other_key" ] || aws kms schedule-key-deletion --key-id "$other_key" --pending-window-in-days 7 >/dev/null 2>&1 || true
  rm -rf "$work"
  exit "$rc"
}
trap cleanup EXIT

make_role "$role"
assume "$role" "$work/role" || fail "cannot assume throwaway role $role"
echo test >"$work/body"

denied() { grep -q 'AccessDenied' <<<"$1"; }

# --- Unencrypted PUT rejected ------------------------------------------------------------------
res="$(as_creds "$work/role" s3api put-object --bucket "$bucket" --key "$prefix/plain.txt" --body "$work/body" 2>&1)" \
  && fail "put without SSE succeeded"
denied "$res" || fail "put without SSE failed, but not with AccessDenied: $res"
as_creds "$work/role" s3api head-object --bucket "$bucket" --key "$prefix/plain.txt" >/dev/null 2>&1 \
  && fail "unencrypted object exists after the denied put"
as_creds "$work/role" s3api put-object --bucket "$bucket" --key "$prefix/plain.txt" --body "$work/body" \
  --server-side-encryption AES256 >/dev/null 2>&1 && fail "put with AES256 succeeded (only aws:kms is allowed)"
echo "PASS: Unencrypted PUT rejected (AccessDenied without SSE and with AES256)"
as_creds "$work/role" s3api put-object --bucket "$bucket" --key "$state_key" --body "$work/body" \
  --server-side-encryption aws:kms --ssekms-key-id "$key_arn" >/dev/null 2>&1 \
  || fail "control: put with aws:kms was denied"
as_creds "$work/role" s3api put-object --bucket "$bucket" --key "$lock_key" --body "$work/body" \
  --server-side-encryption aws:kms --ssekms-key-id "$key_arn" >/dev/null 2>&1 \
  || fail "control: put of the lock object with aws:kms was denied"
echo "PASS: control: put with --server-side-encryption aws:kms is allowed"

# --- Apply role cannot delete state ------------------------------------------------------------
res="$(as_creds "$work/role" s3api delete-object --bucket "$bucket" --key "$state_key" 2>&1)" \
  && fail "delete of $state_key succeeded"
denied "$res" || fail "delete of $state_key failed, but not with AccessDenied: $res"
ver="$(aws s3api head-object --bucket "$bucket" --key "$state_key" --query VersionId --output text)" \
  || fail "state object $state_key is gone after the denied delete"
res="$(as_creds "$work/role" s3api delete-object --bucket "$bucket" --key "$state_key" --version-id "$ver" 2>&1)" \
  && fail "delete of version $ver of $state_key succeeded"
denied "$res" || fail "version delete failed, but not with AccessDenied: $res"
aws s3api head-object --bucket "$bucket" --key "$state_key" --version-id "$ver" >/dev/null 2>&1 \
  || fail "state object version $ver is gone after the denied delete"
# The backend's own state object is protected too.
res="$(as_creds "$work/role" s3api delete-object --bucket "$bucket" --key bootstrap/terraform.tfstate 2>&1)" \
  && fail "delete of bootstrap/terraform.tfstate succeeded"
denied "$res" || fail "delete of bootstrap/terraform.tfstate failed, but not with AccessDenied: $res"
echo "PASS: Apply role cannot delete state (object and version delete denied, object remains)"
as_creds "$work/role" s3api delete-object --bucket "$bucket" --key "$lock_key" >/dev/null 2>&1 \
  || fail "delete of the lock object $lock_key was denied (locks must stay deletable)"
echo "PASS: lock objects (*.tflock) stay deletable"
assume "$bg_name" "$work/bg" || fail "cannot assume break-glass role $bg_name"
as_creds "$work/bg" s3api delete-object --bucket "$bucket" --key "$state_key" --version-id "$ver" >/dev/null 2>&1 \
  || fail "control: break-glass role could not delete the state object version"
echo "PASS: control: break-glass role can delete state"

# --- Bucket-level actions are protected --------------------------------------------------------
res="$(as_creds "$work/role" s3api put-bucket-versioning --bucket "$bucket" --versioning-configuration Status=Suspended 2>&1)" \
  && fail "put-bucket-versioning Suspended succeeded for a non-admin role"
denied "$res" || fail "put-bucket-versioning failed, but not with AccessDenied: $res"
res="$(as_creds "$work/role" s3api delete-bucket-policy --bucket "$bucket" 2>&1)" \
  && fail "delete-bucket-policy succeeded for a non-admin role"
denied "$res" || fail "delete-bucket-policy failed, but not with AccessDenied: $res"
[ "$(aws s3api get-bucket-versioning --bucket "$bucket" --query Status --output text)" = Enabled ] \
  || fail "versioning is no longer Enabled after the denied calls"
aws s3api get-bucket-policy --bucket "$bucket" >/dev/null 2>&1 || fail "bucket policy is gone after the denied delete"
echo "PASS: Bucket-level actions denied for non-admin roles (versioning still Enabled, policy intact)"
# The bootstrap deployer (admin) can still change the bucket config; break-glass cannot write the
# bucket policy (it could drop every other deny) or change versioning.
aws s3api put-bucket-versioning --bucket "$bucket" --versioning-configuration Status=Enabled >/dev/null 2>&1 \
  || fail "control: the bootstrap caller could not manage the bucket (make bootstrap would break)"
aws s3api get-bucket-policy --bucket "$bucket" --query Policy --output text >"$work/policy.json"
res="$(as_creds "$work/bg" s3api put-bucket-policy --bucket "$bucket" --policy "file://$work/policy.json" 2>&1)" \
  && fail "break-glass role wrote the bucket policy (it could drop every other deny)"
denied "$res" || fail "break-glass put-bucket-policy failed, but not with AccessDenied: $res"
[ "$(aws s3api get-bucket-policy --bucket "$bucket" --query Policy --output text)" = "$(cat "$work/policy.json")" ] \
  || fail "bucket policy changed after the denied break-glass write"
res="$(as_creds "$work/bg" s3api put-bucket-versioning --bucket "$bucket" --versioning-configuration Status=Suspended 2>&1)" \
  && fail "break-glass role changed bucket versioning"
denied "$res" || fail "break-glass put-bucket-versioning failed, but not with AccessDenied: $res"
echo "PASS: control: bootstrap caller can manage the bucket; break-glass can neither write the policy nor change versioning"

# --- Bucket configuration denied by pattern ----------------------------------------------------
# Actions the old explicit list missed must be denied too (s3:* role, so only the bucket policy can deny).
sse_alg() { aws s3api get-bucket-encryption --bucket "$bucket" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text; }
[ "$(sse_alg)" = "aws:kms" ] || fail "bucket default encryption is not aws:kms before the test"
res="$(as_creds "$work/role" s3api put-bucket-encryption --bucket "$bucket" --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' 2>&1)" \
  && fail "put-bucket-encryption AES256 succeeded for a non-admin role"
denied "$res" || fail "put-bucket-encryption failed, but not with AccessDenied: $res"
[ "$(sse_alg)" = "aws:kms" ] || fail "bucket default encryption changed from aws:kms after the denied call"
res="$(as_creds "$work/role" s3api put-bucket-ownership-controls --bucket "$bucket" \
  --ownership-controls 'Rules=[{ObjectOwnership=ObjectWriter}]' 2>&1)" \
  && fail "put-bucket-ownership-controls succeeded for a non-admin role"
denied "$res" || fail "put-bucket-ownership-controls failed, but not with AccessDenied: $res"
res="$(as_creds "$work/role" s3api put-bucket-acl --bucket "$bucket" --acl public-read 2>&1)" \
  && fail "put-bucket-acl succeeded for a non-admin role"
denied "$res" || fail "put-bucket-acl failed, but not with AccessDenied: $res"
res="$(as_creds "$work/role" s3api put-bucket-logging --bucket "$bucket" --bucket-logging-status \
  "{\"LoggingEnabled\":{\"TargetBucket\":\"$bucket\",\"TargetPrefix\":\"logs/\"}}" 2>&1)" \
  && fail "put-bucket-logging succeeded for a non-admin role"
denied "$res" || fail "put-bucket-logging failed, but not with AccessDenied: $res"
res="$(as_creds "$work/role" s3api put-bucket-replication --bucket "$bucket" --replication-configuration \
  "{\"Role\":\"arn:aws:iam::${account}:role/x\",\"Rules\":[{\"Status\":\"Enabled\",\"Priority\":1,\"Filter\":{},\"DeleteMarkerReplication\":{\"Status\":\"Disabled\"},\"Destination\":{\"Bucket\":\"arn:aws:s3:::${bucket}-x\"}}]}" 2>&1)" \
  && fail "put-bucket-replication succeeded for a non-admin role"
denied "$res" || fail "put-bucket-replication failed, but not with AccessDenied: $res"
res="$(as_creds "$work/role" s3api put-object-acl --bucket "$bucket" --key "$prefix/pinned.txt" --acl public-read 2>&1)" \
  && fail "put-object-acl succeeded for a non-admin role"
denied "$res" || fail "put-object-acl failed, but not with AccessDenied: $res"
echo "PASS: Bucket configuration denied by pattern (encryption, ownership controls, ACL, logging, replication, object ACL; encryption still aws:kms)"
# The policy carries the patterns (asserted whatever the emulator evaluates).
pol="$(aws s3api get-bucket-policy --bucket "$bucket" --query Policy --output text)"
jq -e '.Statement | (if type == "array" then . else [.] end) as $s
  | ([$s[] | select(.Effect == "Deny") | .Action | if type == "array" then .[] else . end]) as $a
  | all(["s3:PutBucket*", "s3:DeleteBucket*", "s3:Put*Configuration", "s3:PutReplicationConfiguration",
         "s3:PutEncryptionConfiguration", "s3:PutObjectAcl", "s3:PutObjectVersionAcl"][]; . as $w | $a | index($w) != null)' <<<"$pol" >/dev/null \
  || fail "applied bucket policy lacks the wildcard bucket-config denies: $pol"
echo "PASS: applied policy denies bucket config by pattern (PutBucket*, DeleteBucket*, Put*Configuration, object ACLs)"
# Admin still manages the bucket: the bootstrap caller can write bucket encryption (same value as the bootstrap sets).
aws s3api put-bucket-encryption --bucket "$bucket" --server-side-encryption-configuration \
  "{\"Rules\":[{\"ApplyServerSideEncryptionByDefault\":{\"SSEAlgorithm\":\"aws:kms\",\"KMSMasterKeyID\":\"$key_arn\"},\"BucketKeyEnabled\":true}]}" >/dev/null 2>&1 \
  || fail "control: the bootstrap caller could not write bucket encryption"
res="$(as_creds "$work/bg" s3api put-bucket-acl --bucket "$bucket" --acl public-read 2>&1)" && fail "break-glass put-bucket-acl succeeded"
denied "$res" || fail "break-glass put-bucket-acl failed, but not with AccessDenied: $res"
echo "PASS: control: bootstrap caller keeps bucket admin; break-glass cannot change the ACL"

# --- KMS key pinned on PUT ---------------------------------------------------------------------
other_key="$(aws kms create-key --query KeyMetadata.KeyId --output text)" || fail "cannot create throwaway KMS key"
res="$(as_creds "$work/role" s3api put-object --bucket "$bucket" --key "$prefix/other-key.txt" --body "$work/body" \
  --server-side-encryption aws:kms --ssekms-key-id "$other_key" 2>&1)" && fail "put with another KMS key succeeded"
denied "$res" || fail "put with another KMS key failed, but not with AccessDenied: $res"
for kid in "$key_arn" "${key_arn/:key\/*/:$key_alias}" "$key_alias"; do
  as_creds "$work/role" s3api put-object --bucket "$bucket" --key "$prefix/pinned.txt" --body "$work/body" \
    --server-side-encryption aws:kms --ssekms-key-id "$kid" >/dev/null 2>&1 \
    || fail "control: put with the state key as '$kid' was denied"
done
echo "PASS: KMS key pinned (another key denied; key id, alias ARN and bare alias allowed)"
pol="$(aws s3api get-bucket-policy --bucket "$bucket" --query Policy --output text)"
jq -e '.Statement | (if type == "array" then . else [.] end)
  | any(.Effect == "Deny" and .Action == "s3:PutObject"
        and (.Condition.StringNotEqualsIfExists["s3:x-amz-server-side-encryption-aws-kms-key-id"] | length) == 3)' <<<"$pol" >/dev/null \
  || fail "applied bucket policy has no StringNotEqualsIfExists KMS key pin: $pol"
echo "PASS: applied policy carries the StringNotEqualsIfExists key pin (key id, alias ARN, alias)"
echo "SKIP (Floci): 'PUT without the key id header falls back to the bucket key' is not emulated: Floci treats the missing header as a mismatch (docs/emulator-notes.md)"

# --- Break-glass exception pinned to the role's unique id --------------------------------------
bg_uid="$(aws iam get-role --role-name "$bg_name" --query Role.RoleId --output text)"
jq -e --arg uid "$bg_uid:*" '.Statement | (if type == "array" then . else [.] end)
  | any(.Sid == "DenyStateDelete" and (.Condition.StringNotLike["aws:userid"] | tostring) == $uid)' <<<"$pol" >/dev/null \
  || fail "DenyStateDelete is not pinned to the break-glass role unique id $bg_uid: $pol"
echo "PASS: break-glass exception pinned by aws:userid (role unique id), not by a name-built ARN"

# --- Non-TLS request rejected ------------------------------------------------------------------
pol="$(aws s3api get-bucket-policy --bucket "$bucket" --query Policy --output text)"
jq -e '.Statement | (if type == "array" then . else [.] end)
  | any(.Effect == "Deny"
        and ((.Action | if type == "array" then . else [.] end) | index("s3:*"))
        and (.Condition.Bool["aws:SecureTransport"] | tostring) == "false")' <<<"$pol" >/dev/null \
  || fail "applied bucket policy has no Deny s3:* with aws:SecureTransport false: $pol"
echo "PASS: Non-TLS request rejected (policy statement present in the applied bucket policy)"
echo "SKIP (AWS-only): non-TLS request denial is not evaluated by Floci (docs/emulator-notes.md)"
