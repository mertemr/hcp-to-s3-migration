#!/usr/bin/env bash
# state-migration: "Clean migration of a simulated workspace", "Lineage mismatch aborts",
# "Out-of-band change detected".
# Runs Path A on its own environment, hcpsim (state key network/hcpsim/terraform.tfstate, VPC
# 10.43.0.0/16), so network/dev and app/dev are never touched; their state objects' ETags are
# compared at the end. scripts/simulate-hcp.sh plays the HCP workspace (.hcp-sim/network-hcpsim.*).
#   1. lineage recorded for the workspace differs -> make path-a fails, no object under network/hcpsim/;
#      no recorded lineage and stdin not a terminal -> refused, nothing written
#   2. clean run -> S3 state has the workspace's lineage and serial, plan -detailed-exitcode exits 0;
#      a second run reports "already migrated" and leaves the object as it was
#   3. a VPC tag added with the AWS CLI after the snapshot -> the refresh-only plan shows it, exit non-zero
# Cleanup (start and end): destroy the hcpsim network, delete every version under network/hcpsim/ as
# the break-glass role, remove .hcp-sim/network-hcpsim.*, re-init stacks/network for dev.
# Needs Floci and `make bootstrap`.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE EXPECTED_LINEAGE

fail() { echo "FAIL: $*" >&2; exit 1; }

aws sts get-caller-identity >/dev/null 2>&1 || fail "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"
if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"; else tf=terraform; fi
bucket="$(sed -n 's/^bucket *= *"\(.*\)"/\1/p' envs/local/hcpsim.s3.tfbackend)"
aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 || fail "bucket $bucket missing (run 'make bootstrap')"
bg_arn="$("$tf" -chdir=bootstrap output -raw break_glass_role_arn)" || fail "no break_glass_role_arn output (run 'make bootstrap')"

stack=network env_name=hcpsim
prefix="$stack/$env_name/"
key="${prefix}terraform.tfstate"
sim_state=".hcp-sim/$stack-$env_name.tfstate"
sim_lineage=".hcp-sim/$stack-$env_name.lineage"
work="$(mktemp -d)"
vpc_id=""

etag() { aws s3api head-object --bucket "$bucket" --key "$1" --query ETag --output text 2>/dev/null || echo absent; }
versions() { aws s3api list-object-versions --bucket "$bucket" --prefix "$prefix" --output json | jq '[.Versions[]?, .DeleteMarkers[]?] | length'; }
s3_state() { aws s3 cp "s3://$bucket/$key" - 2>/dev/null; }
path_a() { make --no-print-directory path-a STACK="$stack" ENV="$env_name" </dev/null 2>&1; }

purge() { # every version and delete marker under network/hcpsim/, as break-glass (state deletes need it)
  local ak sk st k v
  read -r ak sk st < <(aws sts assume-role --role-arn "$bg_arn" --role-session-name t50 \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text) || return 1
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] || continue
    AWS_ACCESS_KEY_ID="$ak" AWS_SECRET_ACCESS_KEY="$sk" AWS_SESSION_TOKEN="$st" \
      aws s3api delete-object --bucket "$bucket" --key "$k" --version-id "$v" >/dev/null || return 1
  done < <(aws s3api list-object-versions --bucket "$bucket" --prefix "$prefix" --output json \
    | jq -r '[.Versions[]?, .DeleteMarkers[]?] | .[] | [.Key, .VersionId] | @tsv')
  [ "$(versions)" = 0 ]
}

reset_hcpsim() {
  [ -z "$vpc_id" ] || aws ec2 delete-tags --resources "$vpc_id" --tags Key=changed-by >/dev/null 2>&1 || true
  if [ "$(etag "$key")" != absent ]; then
    bash scripts/tf.sh "$stack" "$env_name" init -reconfigure >/dev/null && \
      bash scripts/tf.sh "$stack" "$env_name" destroy -auto-approve >/dev/null || return 1
  elif [ -f "$sim_state" ]; then
    bash scripts/simulate-hcp.sh "$stack" "$env_name" destroy >/dev/null || return 1
  fi
  purge || return 1
  rm -rf .hcp-sim/"$stack-$env_name".*
  # Leave the stack initialised for dev, as tests 40/42 and `make plan` expect.
  bash scripts/tf.sh "$stack" dev init -reconfigure >/dev/null
}

cleanup() {
  local rc=$?
  reset_hcpsim || echo "WARN: could not fully clean up $stack/$env_name (state under s3://$bucket/$prefix or .hcp-sim/)" >&2
  rm -rf "$work"
  exit "$rc"
}

dev_before="$(etag network/dev/terraform.tfstate) $(etag app/dev/terraform.tfstate)"
reset_hcpsim || fail "could not clean up a previous run's $stack/$env_name"
trap cleanup EXIT

bash scripts/simulate-hcp.sh "$stack" "$env_name" >/dev/null || fail "simulate-hcp.sh failed"
[ ! -e "stacks/$stack/_backend_override.tf" ] || fail "simulate-hcp.sh left its backend override behind"
src_lineage="$(jq -r .lineage "$sim_state")" src_serial="$(jq -r .serial "$sim_state")"
[ "$(cat "$sim_lineage")" = "$src_lineage" ] || fail "$sim_lineage does not hold the state's lineage"
vpc_id="$(jq -r .outputs.vpc_id.value "$sim_state")"

# --- Lineage mismatch aborts -------------------------------------------------------------------
cp "$sim_lineage" "$work/lineage"
echo 00000000-0000-0000-0000-000000000000 >"$sim_lineage"
rc=0; out="$(path_a)" || rc=$?
[ "$rc" -ne 0 ] || { echo "$out" >&2; fail "path-a succeeded with a lineage that does not match the recorded one"; }
grep -q 'lineage mismatch' <<<"$out" || { echo "$out" >&2; fail "path-a failed, but not on the lineage check"; }
[ "$(versions)" = 0 ] || fail "path-a wrote to s3://$bucket/$prefix despite the lineage mismatch"
echo "PASS: Lineage mismatch aborts (exit $rc, nothing under s3://$bucket/$prefix)"

rm "$sim_lineage"
rc=0; out="$(path_a)" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'not a terminal' <<<"$out" || { echo "$out" >&2; fail "path-a without a recorded lineage did not refuse on a non-terminal stdin"; }
[ "$(versions)" = 0 ] || fail "path-a wrote to S3 without an expected lineage"
echo "PASS: no recorded lineage and no terminal -> refused, nothing written"
cp "$work/lineage" "$sim_lineage"

# --- Clean migration of a simulated workspace --------------------------------------------------
out="$(path_a)" || { echo "$out" >&2; fail "make path-a failed on a clean simulated workspace"; }
got="$(s3_state | jq -c '[.lineage, .serial]')" || fail "no state at s3://$bucket/$key after path-a"
[ "$got" = "[\"$src_lineage\",$src_serial]" ] || fail "S3 state has [lineage,serial] $got, expected [$src_lineage,$src_serial]"
# One version only: the create-only PUT wrote it, and state push of the identical state wrote nothing.
n="$(aws s3api list-object-versions --bucket "$bucket" --prefix "$key" --output json | jq --arg k "$key" '[.Versions[]? | select(.Key == $k)] | length')"
[ "$n" = 1 ] || fail "expected exactly one version of $key after path-a, found $n"
rc=0; bash scripts/tf.sh "$stack" "$env_name" plan -detailed-exitcode >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] || fail "plan -detailed-exitcode after path-a exited $rc, expected 0"
echo "PASS: Clean migration of a simulated workspace (lineage $src_lineage, serial $src_serial; plan exit 0)"

before="$(etag "$key")"
out="$(path_a)" || { echo "$out" >&2; fail "second make path-a failed"; }
grep -q 'already migrated' <<<"$out" || { echo "$out" >&2; fail "second make path-a did not report 'already migrated'"; }
[ "$(etag "$key")" = "$before" ] || fail "second make path-a changed the S3 state object"
echo "PASS: make path-a is re-runnable (already migrated, object unchanged)"

# --- Out-of-band change detected ---------------------------------------------------------------
# Back to a first migration: empty key, then a change made outside Terraform after the snapshot.
purge || fail "could not empty s3://$bucket/$prefix"
aws ec2 create-tags --resources "$vpc_id" --tags Key=changed-by,Value=out-of-band || fail "create-tags failed"
rc=0; out="$(path_a)" || rc=$?
[ "$rc" -ne 0 ] || { echo "$out" >&2; fail "path-a succeeded although the VPC changed outside Terraform"; }
grep -q 'drift:' <<<"$out" && grep -q '"changed-by" *= *"out-of-band"' <<<"$out" \
  || { echo "$out" >&2; fail "path-a failed, but the refresh-only plan did not report the VPC tag"; }
echo "PASS: Out-of-band change detected (refresh-only plan shows the tag, exit $rc)"

# --- Cleanup and the real stacks ---------------------------------------------------------------
trap - EXIT
reset_hcpsim || fail "cleanup of $stack/$env_name failed"
rm -rf "$work"
[ "$(versions)" = 0 ] || fail "objects left under s3://$bucket/$prefix"
dev_after="$(etag network/dev/terraform.tfstate) $(etag app/dev/terraform.tfstate)"
[ "$dev_after" = "$dev_before" ] || fail "network/dev or app/dev state changed: $dev_before -> $dev_after"
echo "OK: hcpsim cleaned up; network/dev and app/dev state unchanged ($dev_after)"
