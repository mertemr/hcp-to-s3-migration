#!/usr/bin/env bash
# state-migration: "Unapplied root found", "Orphaned state found", "Clean migration".
# Works under a throwaway prefix zzaudit-<suffix>/ in the state bucket (scripts/audit-state-keys.sh
# --prefix), so no real state key is read as a fixture or written. Fixtures:
#   objects  zzaudit-<s>/a/terraform.tfstate, zzaudit-<s>/b/terraform.tfstate, zzaudit-<s>/a/terraform.tfstate.tflock
#   code     a temp dir with two .tf files whose backend "s3" blocks declare .../a/... and .../c/...,
#            (a commented key, a partial backend and a .terraform/ copy must not count)
#   1. c has no object, b is declared nowhere: c under "declared, no state", b under "state, no root",
#      exit 1; the .tflock object is not reported
#   2. a --declared file adds a key (computed-key convention); it is reported when it has no object
#   3. make it consistent (object for c, no b, declared file entry satisfied): both sections empty, exit 0
# Cleanup (start and end): every version and delete marker under the prefix, as break-glass.
# Needs Floci and `make bootstrap`.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE

fail() { echo "FAIL: $*" >&2; exit 1; }

aws sts get-caller-identity >/dev/null 2>&1 || fail "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"
if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"; else tf=terraform; fi
bucket="$(sed -n 's/^bucket *= *"\(.*\)"/\1/p' envs/local/bootstrap.s3.tfbackend)"
kms="$(sed -n 's/^kms_key_id *= *"\(.*\)"/\1/p' envs/local/bootstrap.s3.tfbackend)"
aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 || fail "bucket $bucket missing (run 'make bootstrap')"
bg_arn="$("$tf" -chdir=bootstrap output -raw break_glass_role_arn)" || fail "no break_glass_role_arn output (run 'make bootstrap')"

suffix="$(date +%s)$$"
prefix="zzaudit-$suffix/"
work="$(mktemp -d)"
out="$work/out.txt"

put() { # <key>: a small object with SSE-KMS as the bucket policy demands
  printf '{}' >"$work/body.json"
  aws s3api put-object --bucket "$bucket" --key "$1" --body "$work/body.json" \
    --server-side-encryption aws:kms --ssekms-key-id "$kms" >/dev/null
}

purge() { # every version and delete marker under $1, as break-glass (state deletes need it)
  local ak sk st k v
  read -r ak sk st < <(aws sts assume-role --role-arn "$bg_arn" --role-session-name t64 \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text) || return 1
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] || continue
    AWS_ACCESS_KEY_ID="$ak" AWS_SECRET_ACCESS_KEY="$sk" AWS_SESSION_TOKEN="$st" \
      aws s3api delete-object --bucket "$bucket" --key "$k" --version-id "$v" >/dev/null || return 1
  done < <(aws s3api list-object-versions --bucket "$bucket" --prefix "$1" --output json \
    | jq -r '[.Versions[]?, .DeleteMarkers[]?] | .[] | [.Key, .VersionId] | @tsv')
}
cleanup() {
  purge "$prefix" || echo "WARN: could not purge $prefix" >&2
  rm -f "$work"/*.tf "$work"/*.txt "$work/body.json" "$work"/code/*.tf "$work"/code/.terraform/*.tf
  rmdir "$work/code/.terraform" "$work/code" "$work" 2>/dev/null || true
}
trap cleanup EXIT

audit() { # <args...>: run the audit under the prefix, output to $out, return its exit code
  local rc=0
  bash scripts/audit-state-keys.sh --bucket "$bucket" --prefix "$prefix" "$@" >"$out" 2>&1 || rc=$?
  return "$rc"
}
section() { # <heading>: entries listed under that heading in $out
  awk -v h="$1" 'index($0, "== " h) == 1 {on = 1; next} /^== / {on = 0} on && /^  /' "$out" | sed 's/^ *//'
}

# 0. The script exists and rejects a call without a bucket.
[ -x scripts/audit-state-keys.sh ] || fail "scripts/audit-state-keys.sh is missing or not executable"
rc=0
bash scripts/audit-state-keys.sh >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "audit without arguments exited $rc, expected 2 (usage)"

purge "$prefix" || fail "could not clean $prefix before the run"
put "${prefix}a/terraform.tfstate"
put "${prefix}b/terraform.tfstate"
put "${prefix}a/terraform.tfstate.tflock"

mkdir -p "$work/code"
cat >"$work/code/a.tf" <<EOF
terraform {
  backend "s3" {
    bucket = "ignored"
    key    = "${prefix}a/terraform.tfstate"
    region = "eu-central-1"
  }
}
EOF
cat >"$work/code/c.tf" <<EOF
# key = "${prefix}commented/terraform.tfstate" must not count: it is outside a backend block
terraform {
  backend "s3" {
    region = "eu-central-1"
    key = "${prefix}c/terraform.tfstate"
  }
}
EOF
# A partial backend contributes nothing, and a key under .terraform/ is skipped.
cat >"$work/code/partial.tf" <<EOF
terraform {
  backend "s3" {}
}
EOF
mkdir -p "$work/code/.terraform"
cat >"$work/code/.terraform/cached.tf" <<EOF
terraform {
  backend "s3" {
    key = "${prefix}cached/terraform.tfstate"
  }
}
EOF

# 1. Unapplied root found + Orphaned state found.
rc=0
audit "$work/code" || rc=$?
cat "$out"
[ "$rc" -eq 1 ] || fail "audit exited $rc with a missing and an orphan key, expected 1"
[ "$(section 'declared, no state')" = "${prefix}c/terraform.tfstate" ] \
  || fail "'declared, no state' should list exactly ${prefix}c/terraform.tfstate, got: $(section 'declared, no state')"
[ "$(section 'state, no root')" = "${prefix}b/terraform.tfstate" ] \
  || fail "'state, no root' should list exactly ${prefix}b/terraform.tfstate, got: $(section 'state, no root')"
grep -q 'tflock' "$out" && fail ".tflock object was reported"
echo "OK: Unapplied root found (c) and Orphaned state found (b), exit 1, lock object ignored"

# 2. --declared FILE covers keys computed outside the code (the tf.sh convention).
printf '# computed by tf.sh\n%sd/terraform.tfstate\n\n' "$prefix" >"$work/declared.txt"
rc=0
audit "$work/code" --declared "$work/declared.txt" || rc=$?
[ "$rc" -eq 1 ] || fail "audit with --declared exited $rc, expected 1"
section 'declared, no state' | grep -qx "${prefix}d/terraform.tfstate" || fail "declared-file key d not reported as missing"
echo "OK: --declared FILE keys are audited"

# 3. Clean migration: apply c and d, drop the orphan b.
put "${prefix}c/terraform.tfstate"
put "${prefix}d/terraform.tfstate"
purge "${prefix}b/" || fail "could not remove orphan b"
rc=0
audit "$work/code" --declared "$work/declared.txt" || rc=$?
cat "$out"
[ "$rc" -eq 0 ] || fail "audit exited $rc on a consistent bucket, expected 0"
[ -z "$(section 'declared, no state')" ] && [ -z "$(section 'state, no root')" ] || fail "lists should be empty"
grep -q '== declared, no state (0)' "$out" && grep -q '== state, no root (0)' "$out" || fail "empty lists not printed"
echo "OK: Clean migration: both lists empty, exit 0"

echo "PASS: 64_audit"
