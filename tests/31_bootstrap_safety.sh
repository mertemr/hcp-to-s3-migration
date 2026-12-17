#!/usr/bin/env bash
# state-backend: bootstrap must never overwrite a real state in the bucket.
#   (a) head-bucket failing for a reason other than 404 (unreachable endpoint) -> non-zero exit with an
#       explicit error, no local state or backend override created, S3 state ETag unchanged.
#   (b) local state present AND s3://<bucket>/bootstrap/terraform.tfstate present -> refuses before
#       `init -migrate-state -force-copy`, S3 state ETag unchanged; the local file is removed afterwards.
#   (c) bootstrap/.terraform initialised against another backend (another key holding a newer copy of
#       the state, standing in for "Floci after the quickstart, then a run against AWS") -> no
#       -migrate-state/-force-copy; the real state keeps its own serial (a no-op apply may rewrite the
#       object, so its ETag is not compared) and the other key is unchanged.
#   (d) a non-local env never gets -auto-approve unless AUTO_APPROVE=1, and uses its own data dir.
#   (e) a leftover temporary state of another env (bootstrap/terraform-aws.tfstate, standing in for a
#       half-finished real-AWS first apply) is never migrated or deleted by a `local` bootstrap, and a
#       legacy shared bootstrap/terraform.tfstate makes the script refuse instead of being ignored.
# Needs Floci (make up) and a bootstrapped bucket (make bootstrap).
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE
real_endpoint="$AWS_ENDPOINT_URL"

fail() { echo "FAIL: $*" >&2; exit 1; }

aws sts get-caller-identity >/dev/null 2>&1 || fail "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"

if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"; else tf=terraform; fi
bucket="$(sed -n 's/^bucket_name *= *"\(.*\)"/\1/p' envs/local/bootstrap.tfvars)"
key="$(sed -n 's/^key *= *"\(.*\)"/\1/p' envs/local/bootstrap.s3.tfbackend)"
[ -n "$bucket" ] && [ -n "$key" ] || fail "no bucket_name / key in envs/local"

local_state=bootstrap/terraform-local.tfstate
other_env_state=bootstrap/terraform-aws.tfstate
override=bootstrap/_backend_override.tf
[ ! -e "$local_state" ] || fail "$local_state already exists before the test; remove it first"
legacy_state=bootstrap/terraform.tfstate
[ ! -e "$legacy_state" ] || fail "$legacy_state exists; not touching it"
[ ! -e "$other_env_state" ] || fail "$other_env_state exists (a real half-finished AWS bootstrap?); not touching it"

make bootstrap >/dev/null || fail "make bootstrap failed"
etag() { AWS_ENDPOINT_URL="$real_endpoint" aws s3api head-object --bucket "$bucket" --key "$key" --query ETag --output text; }
before="$(etag)" || fail "no state object s3://$bucket/$key"

log="$(mktemp)"
cleanup() { rm -f "$log" "$local_state" "$local_state.backup" "$override"; }
trap cleanup EXIT

# --- (a) bucket check fails for a reason other than 404 ------------------------------------------
set +e
AWS_ENDPOINT_URL=http://127.0.0.1:1 TERRAFORM="$tf" bash scripts/bootstrap.sh local >"$log" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || { cat "$log" >&2; fail "(a) bootstrap.sh exited 0 although the endpoint was unreachable"; }
grep -q 'other than 404' "$log" || { cat "$log" >&2; fail "(a) bootstrap.sh did not report the non-404 head-bucket error"; }
grep -q 'bucket .* missing' "$log" && { cat "$log" >&2; fail "(a) bootstrap.sh treated an unreachable endpoint as 'bucket missing'"; }
[ ! -e "$local_state" ] && [ ! -e "$override" ] || fail "(a) bootstrap.sh left local state or a backend override behind"
[ "$(etag)" = "$before" ] || fail "(a) state ETag changed ($before -> $(etag))"
echo "PASS: (a) non-404 head-bucket error aborts: exit $rc, no local state, ETag unchanged"

# --- (b) local state + S3 state -> refuse to force-copy ------------------------------------------
AWS_ENDPOINT_URL="$real_endpoint" aws s3api get-object --bucket "$bucket" --key "$key" "$local_state" >/dev/null
[ -s "$local_state" ] || fail "(b) could not copy the S3 state to $local_state"
set +e
TERRAFORM="$tf" bash scripts/bootstrap.sh local >"$log" 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] || { cat "$log" >&2; fail "(b) bootstrap.sh exited 0 with a local state and an S3 state present"; }
grep -q 'refusing to migrate' "$log" || { cat "$log" >&2; fail "(b) bootstrap.sh did not refuse explicitly"; }
grep -q 'migrate-state\|Successfully configured the backend' "$log" && { cat "$log" >&2; fail "(b) bootstrap.sh reached the migrate step"; }
[ "$(etag)" = "$before" ] || fail "(b) state ETag changed ($before -> $(etag))"
rm -f "$local_state" "$local_state.backup"
echo "PASS: (b) local state + S3 state: refused before -migrate-state -force-copy, ETag unchanged"

# --- (c) data dir pointing at another backend -> reconfigure, never migrate ----------------------
other_key=zzfixture/bootstrap-other.tfstate
kms="$(sed -n 's/^kms_key_id *= *"\(.*\)"/\1/p' envs/local/bootstrap.s3.tfbackend)"
s3r() { AWS_ENDPOINT_URL="$real_endpoint" aws s3api "$@"; }
cleanup_c() { s3r delete-object --bucket "$bucket" --key "$other_key" >/dev/null 2>&1 || true; s3r delete-object --bucket "$bucket" --key "$other_key.tflock" >/dev/null 2>&1 || true; }
trap 'cleanup; cleanup_c' EXIT
# A newer state with the same lineage at the other key: a -force-copy from there would overwrite the real one.
s3r get-object --bucket "$bucket" --key "$key" "$log" >/dev/null
serial_before="$(jq .serial "$log")"
jq '.serial += 10' "$log" >"$log.other"
s3r put-object --bucket "$bucket" --key "$other_key" --body "$log.other" --server-side-encryption aws:kms --ssekms-key-id "$kms" >/dev/null
other_before="$(s3r head-object --bucket "$bucket" --key "$other_key" --query ETag --output text)"
"$tf" -chdir=bootstrap init -input=false -reconfigure -backend-config=../envs/local/bootstrap.s3.tfbackend \
  -backend-config="key=$other_key" >/dev/null || fail "(c) could not point bootstrap/.terraform at $other_key"
set +e
TERRAFORM="$tf" bash scripts/bootstrap.sh local >"$log" 2>&1
rc=$?
set -e
rm -f "$log.other"
[ "$rc" -eq 0 ] || { cat "$log" >&2; fail "(c) bootstrap.sh failed"; }
grep -q 'no state migration' "$log" || { cat "$log" >&2; fail "(c) bootstrap.sh did not take the -reconfigure branch"; }
if grep -v 'no state migration' "$log" | grep -qi 'migrat\|copy existing state'; then cat "$log" >&2; fail "(c) bootstrap.sh migrated state"; fi
s3r get-object --bucket "$bucket" --key "$key" "$log.after" >/dev/null
serial_after="$(jq .serial "$log.after")"; rm -f "$log.after"
[ "$serial_after" -le "$((serial_before + 1))" ] || fail "(c) real state serial $serial_before -> $serial_after: the other key's state was copied over it"
[ "$(s3r head-object --bucket "$bucket" --key "$other_key" --query ETag --output text)" = "$other_before" ] || fail "(c) the other key changed"
grep -q "\"key\": *\"$key\"" bootstrap/.terraform/terraform.tfstate || fail "(c) bootstrap/.terraform does not point at $key afterwards"
cleanup_c
echo "PASS: (c) data dir on another backend: -reconfigure, no migration (serial $serial_before -> $serial_after), other key unchanged"

# --- (d) non-local envs: own data dir, no -auto-approve unless AUTO_APPROVE=1 ---------------------
grep -q 'TF_DATA_DIR="$dir/.terraform-$env_name"' scripts/bootstrap.sh || fail "(d) non-local envs do not get their own data dir"
grep -Eq '"\$env_name" = local \] \|\| \[ "\$\{AUTO_APPROVE:-\}" = 1' scripts/bootstrap.sh || fail "(d) auto-approve is not limited to local / AUTO_APPROVE=1"
[ "$(grep -v '^ *#' scripts/bootstrap.sh | grep -c -- '-auto-approve')" = 1 ] \
  || fail "(d) -auto-approve used outside apply_args"
echo "PASS: (d) non-local env: own TF_DATA_DIR, apply asks unless AUTO_APPROVE=1"

# --- (e) another env's leftover local state is never picked up -----------------------------------
trap 'cleanup; cleanup_c; rm -f "$other_env_state" "$legacy_state"' EXIT
grep -q 'path = "terraform-$env_name.tfstate"' scripts/bootstrap.sh || fail "(e) the first-apply local backend path is not per env"
printf '{"version":4,"terraform_version":"1.15.9","serial":999,"lineage":"zz-aws-sentinel","outputs":{},"resources":[]}\n' >"$other_env_state"
sentinel_sum="$(sha256sum "$other_env_state" | cut -d' ' -f1)"
TERRAFORM="$tf" bash scripts/bootstrap.sh local >"$log" 2>&1 || { cat "$log" >&2; fail "(e) local bootstrap failed"; }
[ -f "$other_env_state" ] && [ "$(sha256sum "$other_env_state" | cut -d' ' -f1)" = "$sentinel_sum" ] \
  || fail "(e) the other env's local state was moved, changed or deleted"
s3r get-object --bucket "$bucket" --key "$key" "$log.after" >/dev/null
[ "$(jq -r .lineage "$log.after")" != zz-aws-sentinel ] || fail "(e) the other env's state was migrated into the local bucket"
rm -f "$log.after" "$other_env_state"
echo '{"version":4,"serial":1,"lineage":"zz-legacy","outputs":{},"resources":[]}' >"$legacy_state"
if TERRAFORM="$tf" bash scripts/bootstrap.sh local >"$log" 2>&1; then cat "$log" >&2; fail "(e) bootstrap ran with a legacy shared local state present"; fi
grep -q 'older version of this script' "$log" || { cat "$log" >&2; fail "(e) no explicit refusal for the legacy local state"; }
[ -f "$legacy_state" ] || fail "(e) the legacy local state was removed"
rm -f "$legacy_state"
echo "PASS: (e) another env's leftover local state is left alone and never migrated; a legacy shared one stops the script"

make bootstrap >/dev/null || fail "make bootstrap no longer works after the refusals"
[ "$(etag)" != "" ] || fail "state object missing after the final bootstrap"
