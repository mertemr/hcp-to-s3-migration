#!/usr/bin/env bash
# Probe the Floci emulator for the S3 and IAM behaviours the demo's tests rely on.
# Usage: scripts/probe-emulator.sh [all|conditional|lock|policy|iam|prefix]
#   all (default): run every probe, print a summary, exit 0 (a FAIL is a finding, not a script error).
#   one probe:     exit non-zero when that probe FAILs (used by tests/10_state_lock.sh).
# Everything it creates (bucket, roles, temp dir) has a unique suffix and is removed on exit.
set -euo pipefail

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE

MODE="${1:-all}"
SUFFIX="$(date +%s)-$RANDOM"
BUCKET="probe-${SUFFIX}"
BUCKET_TLS="probe-tls-${SUFFIX}"
WORK="$(mktemp -d)"
ROLES=()
declare -A RESULT NOTE
TF_PID=""

log() { printf '%s\n' "$*"; }
pass() { RESULT[$1]=PASS; NOTE[$1]="$2"; log "PASS  $1: $2"; }
fail() { RESULT[$1]=FAIL; NOTE[$1]="$2"; log "FAIL  $1: $2"; }

ACCOUNT="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" || {
  log "ERROR: cannot reach the emulator at ${AWS_ENDPOINT_URL}; run 'make up'" >&2
  rm -rf "$WORK"
  exit 2
}

purge_bucket() {
  local b="$1" key ver
  aws s3api head-bucket --bucket "$b" >/dev/null 2>&1 || return 0
  while read -r key ver; do
    [ -n "$key" ] && aws s3api delete-object --bucket "$b" --key "$key" --version-id "$ver" >/dev/null 2>&1 || true
  done < <(aws s3api list-object-versions --bucket "$b" --query 'Versions[].[Key,VersionId]' --output text 2>/dev/null | grep -v '^None' || true)
  while read -r key; do
    [ -n "$key" ] && aws s3api delete-object --bucket "$b" --key "$key" >/dev/null 2>&1 || true
  done < <(aws s3api list-objects-v2 --bucket "$b" --query 'Contents[].Key' --output text 2>/dev/null | tr '\t' '\n' | grep -v '^None' || true)
  aws s3api delete-bucket --bucket "$b" >/dev/null 2>&1 || true
}

cleanup() {
  [ -n "$TF_PID" ] && kill "$TF_PID" 2>/dev/null || true
  local r
  for r in "${ROLES[@]:-}"; do
    [ -z "$r" ] && continue
    local p
    for p in $(aws iam list-role-policies --role-name "$r" --query 'PolicyNames[]' --output text 2>/dev/null || true); do
      [ "$p" = None ] || aws iam delete-role-policy --role-name "$r" --policy-name "$p" >/dev/null 2>&1 || true
    done
    aws iam delete-role --role-name "$r" >/dev/null 2>&1 || true
  done
  purge_bucket "$BUCKET"
  purge_bucket "$BUCKET_TLS"
  rm -rf "$WORK"
}
trap cleanup EXIT

make_bucket() { aws s3api create-bucket --bucket "$1" --create-bucket-configuration LocationConstraint=eu-central-1 >/dev/null; }

# make_role <name> <inline-policy-json>; prints nothing, registers the role for cleanup.
make_role() {
  local name="$1" policy="$2"
  ROLES+=("$name")
  aws iam create-role --role-name "$name" --assume-role-policy-document \
    "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"arn:aws:iam::${ACCOUNT}:root\"},\"Action\":\"sts:AssumeRole\"}]}" >/dev/null
  aws iam put-role-policy --role-name "$name" --policy-name inline --policy-document "$policy" >/dev/null
}

# assume <name> <outfile>: writes shell exports for the role's temporary credentials.
assume() {
  local out
  out="$(aws sts assume-role --role-arn "arn:aws:iam::${ACCOUNT}:role/$1" --role-session-name probe \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)"
  read -r ak sk st <<<"$out"
  printf 'export AWS_ACCESS_KEY_ID=%q AWS_SECRET_ACCESS_KEY=%q AWS_SESSION_TOKEN=%q\n' "$ak" "$sk" "$st" >"$2"
}

# as_role <credfile> <aws args...>: run the aws CLI with the assumed role's credentials.
as_role() {
  local f="$1"; shift
  ( source "$f"; aws "$@" )
}

probe_conditional() {
  local id="1 S3 conditional PUT (If-None-Match)" k=cond/x.txt out
  echo one >"$WORK/body"
  if ! aws s3api put-object --bucket "$BUCKET" --key "$k" --body "$WORK/body" --if-none-match '*' >/dev/null 2>"$WORK/e1"; then
    fail "$id" "first put with If-None-Match: * was rejected: $(tr '\n' ' ' <"$WORK/e1")"; return
  fi
  if out="$(aws s3api put-object --bucket "$BUCKET" --key "$k" --body "$WORK/body" --if-none-match '*' 2>&1)"; then
    fail "$id" "second put with If-None-Match: * succeeded (header ignored)"
  elif grep -q 'PreconditionFailed' <<<"$out"; then
    pass "$id" "second put failed with PreconditionFailed (412)"
  else
    fail "$id" "second put failed, but not with PreconditionFailed: $out"
  fi
}

etag_of() { aws s3api head-object --bucket "$BUCKET" --key "$1" --query ETag --output text 2>/dev/null; }

probe_lock() {
  local id="2 Terraform native S3 lock (use_lockfile)" d="$WORK/tf" key=network/dev/terraform.tfstate
  mkdir -p "$d"
  cat >"$d/main.tf" <<TF
terraform {
  backend "s3" {
    bucket                      = "${BUCKET}"
    key                         = "${key}"
    region                      = "eu-central-1"
    use_lockfile                = true
    use_path_style              = true
    skip_credentials_validation = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_region_validation      = true
    endpoints = {
      s3 = "${AWS_ENDPOINT_URL}"
    }
  }
}

variable "run" {
  type    = number
  default = 1
}

variable "sleep_seconds" {
  type    = number
  default = 0
}

resource "terraform_data" "slow" {
  triggers_replace = var.run
  provisioner "local-exec" {
    command = "sleep \${var.sleep_seconds}"
  }
}
TF
  local tf=(terraform -chdir="$d")
  if ! "${tf[@]}" init -input=false -no-color >"$WORK/init.log" 2>&1; then
    fail "$id" "terraform init failed: $(tail -n 5 "$WORK/init.log" | tr '\n' ' ')"; return
  fi
  if ! "${tf[@]}" apply -auto-approve -input=false -no-color -var run=1 -var sleep_seconds=0 >"$WORK/apply0.log" 2>&1; then
    fail "$id" "initial apply failed: $(tail -n 8 "$WORK/apply0.log" | tr '\n' ' ')"; return
  fi
  "${tf[@]}" apply -auto-approve -input=false -no-color -var run=2 -var sleep_seconds=15 >"$WORK/apply1.log" 2>&1 &
  TF_PID=$!
  local i held=""
  for i in $(seq 1 30); do
    if aws s3api head-object --bucket "$BUCKET" --key "${key}.tflock" >/dev/null 2>&1; then held=yes; break; fi
    sleep 0.5
  done
  if [ -z "$held" ]; then
    fail "$id" "first apply never created ${key}.tflock"; kill "$TF_PID" 2>/dev/null || true; wait "$TF_PID" 2>/dev/null || true; TF_PID=""; return
  fi
  local before after rc=0
  before="$(etag_of "$key")"
  "${tf[@]}" apply -auto-approve -input=false -no-color -lock-timeout=0s -var run=3 -var sleep_seconds=0 >"$WORK/apply2.log" 2>&1 || rc=$?
  after="$(etag_of "$key")"
  log "      state ETag before second apply: ${before}"
  log "      state ETag after second apply:  ${after}"
  log "      second apply exit code: ${rc}"
  sed 's/^/      | /' "$WORK/apply2.log" | head -n 14
  wait "$TF_PID" 2>/dev/null || true
  TF_PID=""
  if [ "$rc" -eq 0 ]; then
    fail "$id" "second apply succeeded while the first held the lock"
  elif ! grep -q 'Error acquiring the state lock' "$WORK/apply2.log"; then
    fail "$id" "second apply failed, but not with a state lock error"
  elif [ "$before" != "$after" ]; then
    fail "$id" "second apply hit the lock, but the state object changed (${before} -> ${after})"
  else
    pass "$id" "second apply failed with 'Error acquiring the state lock'; state ETag unchanged"
  fi
}

probe_policy() {
  local id="3a Bucket policy: deny PutObject without SSE-KMS" idb="3b Bucket policy: deny when aws:SecureTransport is false"
  local pol rolepol="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"s3:*\",\"Resource\":[\"arn:aws:s3:::${BUCKET}\",\"arn:aws:s3:::${BUCKET}/*\",\"arn:aws:s3:::${BUCKET_TLS}\",\"arn:aws:s3:::${BUCKET_TLS}/*\"]}]}"
  make_role "probe-writer-${SUFFIX}" "$rolepol"
  assume "probe-writer-${SUFFIX}" "$WORK/writer.env"
  echo body >"$WORK/body"

  pol="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"DenyNoKms\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3:PutObject\",\"Resource\":\"arn:aws:s3:::${BUCKET}/*\",\"Condition\":{\"StringNotEquals\":{\"s3:x-amz-server-side-encryption\":\"aws:kms\"}}}]}"
  aws s3api put-bucket-policy --bucket "$BUCKET" --policy "$pol" >/dev/null
  local out
  if out="$(as_role "$WORK/writer.env" s3api put-object --bucket "$BUCKET" --key pol/plain --body "$WORK/body" 2>&1)"; then
    fail "$id" "put without SSE succeeded as the assumed role"
  elif grep -q 'AccessDenied' <<<"$out"; then
    pass "$id" "put without SSE denied (AccessDenied)"
  else
    fail "$id" "put without SSE failed, but not with AccessDenied: $out"
  fi
  if out="$(as_role "$WORK/writer.env" s3api put-object --bucket "$BUCKET" --key pol/kms --body "$WORK/body" --server-side-encryption aws:kms 2>&1)"; then
    log "      control: put with --server-side-encryption aws:kms is allowed"
  else
    log "      control: put with aws:kms was refused: $out"
  fi

  # Later probes share this bucket and must not inherit the deny policy.
  aws s3api delete-bucket-policy --bucket "$BUCKET"

  make_bucket "$BUCKET_TLS"
  pol="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"DenyInsecure\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3:*\",\"Resource\":[\"arn:aws:s3:::${BUCKET_TLS}\",\"arn:aws:s3:::${BUCKET_TLS}/*\"],\"Condition\":{\"Bool\":{\"aws:SecureTransport\":\"false\"}}}]}"
  aws s3api put-bucket-policy --bucket "$BUCKET_TLS" --policy "$pol" >/dev/null
  if out="$(as_role "$WORK/writer.env" s3api put-object --bucket "$BUCKET_TLS" --key tls/plain --body "$WORK/body" 2>&1)"; then
    fail "$idb" "put over plain http succeeded: Floci does not evaluate aws:SecureTransport (endpoint is ${AWS_ENDPOINT_URL})"
  elif grep -q 'AccessDenied' <<<"$out"; then
    pass "$idb" "put over plain http denied (AccessDenied)"
  else
    fail "$idb" "put over plain http failed, but not with AccessDenied: $out"
  fi
}

probe_iam() {
  local id="4 IAM enforcement on an assumed role (read-only role)" out
  make_role "probe-ro-${SUFFIX}" "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"s3:GetObject\",\"Resource\":\"arn:aws:s3:::${BUCKET}/*\"}]}"
  assume "probe-ro-${SUFFIX}" "$WORK/ro.env"
  echo seed >"$WORK/body"
  aws s3api put-object --bucket "$BUCKET" --key iam/seed --body "$WORK/body" >/dev/null
  local put_ok=1 get_ok=1
  if out="$(as_role "$WORK/ro.env" s3api put-object --bucket "$BUCKET" --key iam/denied --body "$WORK/body" 2>&1)"; then
    put_ok=0; log "      PutObject as read-only role: allowed (unexpected)"
  else
    grep -q 'AccessDenied' <<<"$out" && log "      PutObject as read-only role: AccessDenied" || { put_ok=0; log "      PutObject failed with: $out"; }
  fi
  if as_role "$WORK/ro.env" s3api get-object --bucket "$BUCKET" --key iam/seed "$WORK/got" >/dev/null 2>&1; then
    log "      GetObject as read-only role: allowed"
  else
    get_ok=0; log "      GetObject as read-only role: refused (unexpected)"
  fi
  if [ $put_ok -eq 1 ] && [ $get_ok -eq 1 ]; then
    pass "$id" "PutObject denied, GetObject allowed"
  else
    fail "$id" "assumed-role identity policy not enforced (put_ok=${put_ok} get_ok=${get_ok})"
  fi
}

probe_prefix() {
  local id="5 Prefix-scoped allow (PutObject only on app/*)" out
  make_role "probe-pfx-${SUFFIX}" "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"s3:PutObject\",\"Resource\":\"arn:aws:s3:::${BUCKET}/app/*\"}]}"
  assume "probe-pfx-${SUFFIX}" "$WORK/pfx.env"
  echo body >"$WORK/body"
  local in_ok=1 out_ok=1
  as_role "$WORK/pfx.env" s3api put-object --bucket "$BUCKET" --key app/x --body "$WORK/body" >/dev/null 2>&1 \
    && log "      PutObject app/x: allowed" || { in_ok=0; log "      PutObject app/x: refused (unexpected)"; }
  if out="$(as_role "$WORK/pfx.env" s3api put-object --bucket "$BUCKET" --key network/x --body "$WORK/body" 2>&1)"; then
    out_ok=0; log "      PutObject network/x: allowed (unexpected)"
  elif grep -q 'AccessDenied' <<<"$out"; then
    log "      PutObject network/x: AccessDenied"
  else
    out_ok=0; log "      PutObject network/x failed with: $out"
  fi
  if [ $in_ok -eq 1 ] && [ $out_ok -eq 1 ]; then
    pass "$id" "app/x allowed, network/x denied (AccessDenied)"
  else
    fail "$id" "resource-scoped identity policy not enforced (in_ok=${in_ok} out_ok=${out_ok})"
  fi
}

log "Emulator: ${AWS_ENDPOINT_URL} (account ${ACCOUNT}), suffix ${SUFFIX}"
make_bucket "$BUCKET"
case "$MODE" in
  all)         probe_conditional; probe_lock; probe_policy; probe_iam; probe_prefix ;;
  conditional) probe_conditional ;;
  lock)        probe_lock ;;
  policy)      probe_policy ;;
  iam)         probe_iam ;;
  prefix)      probe_prefix ;;
  *) log "usage: $0 [all|conditional|lock|policy|iam|prefix]" >&2; exit 2 ;;
esac

log ""
log "Summary"
failed=0
while IFS= read -r k; do
  printf '  %-4s %s\n' "${RESULT[$k]}" "$k"
  [ "${RESULT[$k]}" = PASS ] || failed=1
done < <(printf '%s\n' "${!RESULT[@]}" | sort)
if [ "$MODE" != all ] && [ "$failed" -ne 0 ]; then exit 1; fi
exit 0
