#!/usr/bin/env bash
# Path A: copy a state file out of HCP Terraform into the stack's S3 backend, unchanged.
#
#   scripts/path-a.sh <stack> <env> <state-file>
#
# <state-file> is the workspace state: .hcp-sim/<stack>-<env>.tfstate from scripts/simulate-hcp.sh,
# or a file downloaded from HCP Terraform (`terraform state pull`, or the API in path-a-hcp.sh).
# Expected lineage: $EXPECTED_LINEAGE, else .hcp-sim/<stack>-<env>.lineage, else the lineage is
# printed and an operator must type it back (refused when stdin is not a terminal).
#
# Steps, each stopping the script on failure:
#   1. the file's lineage must equal the expected lineage (nothing has touched S3 yet)
#   2. scripts/tf.sh <stack> <env> init -reconfigure   (switch the stack to the S3 backend)
#   3. if the S3 key already holds a state: same lineage and serial >= the file's means "already
#      migrated", push is skipped; anything else stops
#   4. create-only PUT of the file to the S3 key (Terraform would give it a new lineage, see below),
#      then terraform state push <state-file>, never -force, as Terraform's own lineage/serial check
#   5. the S3 state must now carry the file's lineage and serial
#   6. plan -refresh-only -detailed-exitcode: exit 2 means drift (something changed outside Terraform)
#   7. plan -detailed-exitcode must exit 0 (configuration and state agree)
# Re-running after a successful migration repeats only the checks (steps 3, 5, 6, 7).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -eq 3 ] || { sed -n '4p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
stack="$1" env_name="$2" src="$3"
log() { echo "path-a: $*"; }
die() { echo "path-a: $*" >&2; exit 1; }
tf() { bash "$root/scripts/tf.sh" "$stack" "$env_name" "$@"; }

[ -r "$src" ] || die "state file not found: $src"
src="$(cd "$(dirname "$src")" && pwd)/$(basename "$src")" # terraform runs with -chdir
src_lineage="$(jq -er '.lineage // empty' "$src" 2>/dev/null)" || die "$src is not a Terraform state (no lineage)"
src_serial="$(jq -er '.serial' "$src" 2>/dev/null)" || die "$src is not a Terraform state (no serial)"
log "source $src: lineage $src_lineage, serial $src_serial"

# 1. Lineage check. A different lineage means a different state history: the wrong workspace, or a
#    state recreated from scratch. Pushing it would replace the record of real infrastructure.
lineage_file="$root/.hcp-sim/$stack-$env_name.lineage"
expected="${EXPECTED_LINEAGE:-}"
if [ -z "$expected" ] && [ -f "$lineage_file" ]; then expected="$(cat "$lineage_file")"; fi
if [ -z "$expected" ]; then
  [ -t 0 ] || die "no expected lineage (set EXPECTED_LINEAGE or create ${lineage_file#"$root"/}) and stdin is not a terminal; refusing"
  echo "path-a: no recorded lineage for $stack/$env_name. Compare it with the workspace's state in HCP."
  read -r -p "path-a: type the lineage $src_lineage to confirm: " expected
fi
[ "$expected" = "$src_lineage" ] || die "lineage mismatch: state file has $src_lineage, expected $expected; nothing was written"
log "lineage matches"

# The S3 location, read from the same env backend file tf.sh uses; the key follows tf.sh too.
target="${TARGET:-local}"
# shellcheck source=lib/backend.sh
. "$root/scripts/lib/backend.sh"
backend_load "$root" "$target" "$env_name" || die "backend settings unreadable (see above)"
key="$stack/$env_name/terraform.tfstate"
put_create_only() { # <file>
  backend_aws s3api put-object --bucket "$bucket" --key "$key" --body "$1" --if-none-match '*' \
    --content-type application/json --server-side-encryption aws:kms --ssekms-key-id "$kms" >/dev/null
}

# 2. Switch the stack to the S3 backend for <stack>/<env>.
tf init -reconfigure >/dev/null || die "terraform init against S3 failed"

# 3. What does the S3 key hold already? For an empty key `state pull` prints a blank state with
#    lineage "" and serial 0.
remote="$(tf state pull)" || die "terraform state pull from S3 failed"
[ -n "$remote" ] || remote='{}'
r_lineage="$(jq -r '.lineage // ""' <<<"$remote")" r_serial="$(jq -r '.serial // 0' <<<"$remote")"
if [ -n "$r_lineage" ]; then
  [ "$r_lineage" = "$src_lineage" ] \
    || die "the S3 key already holds a different state (lineage $r_lineage); not overwriting it"
  [ "$r_serial" -ge "$src_serial" ] \
    || die "the S3 key holds an older state of this lineage (serial $r_serial < $src_serial); compare them by hand"
  log "already migrated: S3 holds lineage $r_lineage serial $r_serial, skipping push"
else
  # 4. Copy. Terraform cannot do the first write itself: writing to an EMPTY key, its remote state
  #    manager re-reads the key, finds nothing, and stamps a NEW lineage with serial 1 (both
  #    `state push` and `init -migrate-state`, seen with Terraform 1.15.9). So the file goes up byte for byte
  #    with a create-only PUT (If-None-Match: *), which S3 refuses if any object appeared meanwhile,
  #    with the backend's KMS key. Then `state push` (never -force) checks it the Terraform way:
  #    it refuses a lineage or serial conflict, and writes nothing when the states are identical.
  put_create_only "$src" || die "create-only PUT to s3://$bucket/$key failed (see above); nothing was overwritten"
  tf state push "$src" || die "terraform state push refused the state (see above); not retrying with -force"
  remote="$(tf state pull)" || die "terraform state pull after push failed"
  # 5. The S3 copy must be the same state.
  [ "$(jq -r .lineage <<<"$remote")" = "$src_lineage" ] && [ "$(jq -r .serial <<<"$remote")" = "$src_serial" ] \
    || die "S3 state after push does not carry lineage $src_lineage serial $src_serial"
  log "pushed: S3 holds lineage $src_lineage serial $src_serial"
fi

# 6. Drift check: compare the state with the real infrastructure, without changing anything.
rc=0
out="$(tf plan -refresh-only -detailed-exitcode -no-color 2>&1)" || rc=$?
case "$rc" in
  0) log "refresh-only plan: no drift" ;;
  2) echo "$out"; die "drift: resources changed outside Terraform since the state was taken. Review it before going on." ;;
  *) echo "$out" >&2; die "refresh-only plan failed (exit $rc)" ;;
esac

# 7. Configuration and state must agree.
rc=0
out="$(tf plan -detailed-exitcode -no-color 2>&1)" || rc=$?
case "$rc" in
  0) log "plan: no changes. $stack/$env_name now lives in S3." ;;
  2) echo "$out"; die "plan wants changes after the migration; the state and the configuration disagree" ;;
  *) echo "$out" >&2; die "plan failed (exit $rc)" ;;
esac
