#!/usr/bin/env bash
# state-backend: "Plan role cannot write state", "Plan role cannot touch locks", "Plan role confined to its
# stack", "Apply role confined to its prefix", "Break-glass cannot destroy the key".
# Applies the bootstrap (idempotent), seeds fixture state objects as the break-glass role, then
# assumes the plan and apply roles through STS and checks what each may do. Fixtures are removed
# (all versions) as break-glass at the end. Needs Floci (make up).
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE

fail() { echo "FAIL: $*" >&2; exit 1; }
aws sts get-caller-identity >/dev/null 2>&1 || fail "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"

if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"; else tf=terraform; fi
make bootstrap >/dev/null || fail "make bootstrap failed"

bucket="$("$tf" -chdir=bootstrap output -raw bucket_name)"
key_arn="$("$tf" -chdir=bootstrap output -raw kms_key_arn)"
plan_net_arn="$("$tf" -chdir=bootstrap output -json plan_role_arns | jq -r .network)"
plan_app_arn="$("$tf" -chdir=bootstrap output -json plan_role_arns | jq -r .app)"
app_arn="$("$tf" -chdir=bootstrap output -json apply_role_arns | jq -r .app)"
net_arn="$("$tf" -chdir=bootstrap output -json apply_role_arns | jq -r .network)"
bg_arn="$("$tf" -chdir=bootstrap output -raw break_glass_role_arn)"

work="$(mktemp -d)"
# Fixture keys live under their own env so the purge never touches a real stack state.
net_state=network/zzfixture/terraform.tfstate
app_state=app/zzfixture/terraform.tfstate
orphan_state=zzorphan/zzfixture/terraform.tfstate # a stack bootstrap does not know about
root_state=zzfixture-root.tfstate                  # a key at the bucket root
net_note=network/zzfixture/note.txt                # own prefix, not a state: only the broad policy allows it
plan_net_role="${plan_net_arn##*/}"
echo '{"fixture":true}' >"$work/body"

as_creds() { local f="$1"; shift; ( source "$f"; aws "$@" ); }
assume() { # <role-arn> <outfile>
  local out ak sk st
  out="$(aws sts assume-role --role-arn "$1" --role-session-name t34 \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)" || return 1
  read -r ak sk st <<<"$out"
  printf 'export AWS_ACCESS_KEY_ID=%q AWS_SECRET_ACCESS_KEY=%q AWS_SESSION_TOKEN=%q\n' "$ak" "$sk" "$st" >"$2"
}
put() { # <creds> <key>
  as_creds "$1" s3api put-object --bucket "$bucket" --key "$2" --body "$work/body" \
    --server-side-encryption aws:kms --ssekms-key-id "$key_arn" 2>&1
}
get() { as_creds "$1" s3api get-object --bucket "$bucket" --key "$2" "$work/out" 2>&1; }
del() { as_creds "$1" s3api delete-object --bucket "$bucket" --key "$2" 2>&1; }
expect_ok() { local what="$1"; shift; out="$("$@")" || fail "$what was denied: $out"; }
expect_denied() { local what="$1"; shift; out="$("$@")" && fail "$what succeeded"; grep -q AccessDenied <<<"$out" || fail "$what failed, but not with AccessDenied: $out"; }

purge() { # remove every version of the fixture keys as break-glass
  local k v
  assume "$bg_arn" "$work/bg" 2>/dev/null || return 1
  for k in "$net_state" "$app_state" "$orphan_state" "$root_state" "$net_note" "$net_state.tflock"; do
    for q in Versions DeleteMarkers; do
      while read -r v; do
        [ -n "$v" ] && as_creds "$work/bg" s3api delete-object --bucket "$bucket" --key "$k" --version-id "$v" >/dev/null
      done < <(aws s3api list-object-versions --bucket "$bucket" --prefix "$k" --query "$q[?Key=='$k'].VersionId" --output text 2>/dev/null | tr '\t' '\n' | grep -v '^None$' || true)
    done
  done
}
cleanup() { local rc=$?; aws iam delete-role-policy --role-name "$plan_net_role" --policy-name t34-broad-read >/dev/null 2>&1 || true; purge || echo "WARN: could not purge fixtures" >&2; rm -rf "$work"; exit "$rc"; }
trap cleanup EXIT

assume "$bg_arn" "$work/bg" || fail "cannot assume break-glass role"
expect_ok "break-glass fixture put (network)" put "$work/bg" "$net_state"
expect_ok "break-glass fixture put (app)" put "$work/bg" "$app_state"
expect_ok "break-glass fixture put (unknown stack)" put "$work/bg" "$orphan_state"
expect_ok "break-glass fixture put (bucket root)" put "$work/bg" "$root_state"
expect_ok "break-glass fixture put (non-state object)" put "$work/bg" "$net_note"
# A broad read policy on the plan role, standing in for ReadOnlyAccess attached later: the bucket
# policy's per-stack allowlist must still deny everything outside the stack's own and consumed states.
aws iam put-role-policy --role-name "$plan_net_role" --policy-name t34-broad-read --policy-document \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"s3:GetObject*\",\"Resource\":\"arn:aws:s3:::$bucket/*\"}]}" \
  || fail "could not attach the broad read policy to $plan_net_role"
for r in plannet:"$plan_net_arn" planapp:"$plan_app_arn" app:"$app_arn" net:"$net_arn"; do
  assume "${r#*:}" "$work/${r%%:*}" || fail "cannot assume ${r%%:*} role"
done

# --- Plan role cannot write state --------------------------------------------------------------
expect_ok "plan-network get of $net_state" get "$work/plannet" "$net_state"
expect_denied "plan-network put of $net_state" put "$work/plannet" "$net_state"
expect_denied "plan-network delete of $net_state" del "$work/plannet" "$net_state"
echo "PASS: Plan role cannot write state (reads its state; put and delete denied)"

# --- Plan role cannot touch locks --------------------------------------------------------------
expect_denied "plan-network put of lock" put "$work/plannet" "$net_state.tflock"
expect_denied "plan-network delete of lock" del "$work/plannet" "$net_state.tflock"
echo "PASS: Plan role cannot touch locks (put and delete of *.tflock denied)"

# --- Plan role confined to its stack -----------------------------------------------------------
expect_denied "plan-network read of $app_state" get "$work/plannet" "$app_state"
expect_denied "plan-network read of the bootstrap state" get "$work/plannet" bootstrap/terraform.tfstate
# Control: the broad policy is in effect (its own allow is the only one covering this key), so the
# denials below come from the bucket policy's allowlist, not from a missing allow.
expect_ok "plan-network read of $net_note via the broad policy (control)" get "$work/plannet" "$net_note"
expect_denied "plan-network read of an unknown stack's state" get "$work/plannet" "$orphan_state"
expect_denied "plan-network read of a bucket-root key" get "$work/plannet" "$root_state"
expect_ok "break-glass read of $orphan_state (control: the fixture exists)" get "$work/bg" "$orphan_state"
expect_ok "plan-app remote-state read of $net_state" get "$work/planapp" "$net_state"
expect_ok "plan-app read of $app_state" get "$work/planapp" "$app_state"
expect_denied "plan-app put of $net_state" put "$work/planapp" "$net_state"
echo "PASS: Plan role confined to its stack (other stack, bootstrap, unknown-stack and root keys denied with a broad s3:GetObject* policy attached; declared remote_state read allowed)"

# --- Apply role confined to its prefix ---------------------------------------------------------
expect_ok "apply-app put of $app_state" put "$work/app" "$app_state"
expect_denied "apply-app put of $net_state" put "$work/app" "$net_state"
expect_ok "apply-app remote-state read of $net_state" get "$work/app" "$net_state"
expect_denied "apply-app delete of $app_state" del "$work/app" "$app_state"
expect_denied "apply-network read of $app_state" get "$work/net" "$app_state"
expect_ok "apply-network put of $net_state" put "$work/net" "$net_state"
echo "PASS: Apply role confined to its prefix (own prefix rw, other prefix denied, remote_state read-only)"

# --- Break-glass cannot destroy the key --------------------------------------------------------
# Control first: break-glass can use the key (describe), so a denial below is the policy, not a typo.
key_id="${key_arn##*/}"
as_creds "$work/bg" kms describe-key --key-id "$key_id" >/dev/null 2>&1 || fail "control: break-glass could not describe the state key"
res="$(as_creds "$work/bg" kms schedule-key-deletion --key-id "$key_id" --pending-window-in-days 7 2>&1)" && {
  aws kms cancel-key-deletion --key-id "$key_id" >/dev/null 2>&1 || true
  fail "break-glass scheduled deletion of the state key"
}
grep -q AccessDenied <<<"$res" || fail "schedule-key-deletion failed, but not with AccessDenied: $res"
state="$(aws kms describe-key --key-id "$key_id" --query KeyMetadata.KeyState --output text)"
[ "$state" = Enabled ] || fail "state key is $state after the denied call"
res="$(as_creds "$work/bg" s3api delete-bucket --bucket "$bucket" 2>&1)" && fail "break-glass deleted the state bucket"
grep -q AccessDenied <<<"$res" || fail "delete-bucket failed, but not with AccessDenied: $res"
aws s3api head-bucket --bucket "$bucket" >/dev/null || fail "bucket is gone"
echo "PASS: Break-glass cannot destroy the key (schedule-key-deletion and delete-bucket denied; key Enabled, bucket present)"
