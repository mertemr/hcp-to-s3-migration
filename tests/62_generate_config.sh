#!/usr/bin/env bash
# state-migration: "Generate and adopt".
# Runs `make generate-config` (examples/generate-config has an import block and no resource block):
# generated.tf must be written with resource "aws_ssm_parameter" "legacy", and the follow-up
# plan -detailed-exitcode must exit 0. Also checks the example really has no hand-written resource
# block and that the parameter ends up in the example's state. Needs Floci (make up).
# Cleanup (start and end): make generate-config-clean.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE

fail() { echo "FAIL: $*" >&2; exit 1; }
aws sts get-caller-identity >/dev/null 2>&1 || fail "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"
if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"; else tf=terraform; fi
dir=examples/generate-config
log="$(mktemp)"
cleanup() { make --no-print-directory generate-config-clean >/dev/null 2>&1 || true; rm -f "$log"; }
trap cleanup EXIT

cleanup
[ ! -e "$dir/generated.tf" ] || fail "generated.tf exists before the run"
if grep -qE '^[[:space:]]*resource[[:space:]]+"aws_ssm_parameter"' "$dir"/*.tf; then
  fail "the example contains a hand-written aws_ssm_parameter resource block"
fi
grep -q '^import {' "$dir/imports.tf" || fail "imports.tf has no import block"

make --no-print-directory generate-config >"$log" 2>&1 || { sed 's/^/  /' "$log" >&2; fail "make generate-config failed"; }
[ -f "$dir/generated.tf" ] || fail "generated.tf was not written"
grep -q 'resource "aws_ssm_parameter" "legacy"' "$dir/generated.tf" || fail "generated.tf has no aws_ssm_parameter.legacy block"
echo "OK: generated.tf written with resource \"aws_ssm_parameter\" \"legacy\""

rc=0
"$tf" -chdir="$dir" plan -input=false -no-color -detailed-exitcode -var="aws_endpoint=$AWS_ENDPOINT_URL" >"$log" 2>&1 || rc=$?
[ "$rc" -eq 0 ] || { sed 's/^/  /' "$log" >&2; fail "follow-up plan exit code $rc, expected 0"; }
"$tf" -chdir="$dir" state list 2>/dev/null | grep -qx 'aws_ssm_parameter.legacy' || fail "parameter is not in the example's state"
echo "OK: follow-up plan has no changes (exit 0), parameter adopted into state"

# The target is re-runnable from scratch.
make --no-print-directory generate-config >"$log" 2>&1 || { sed 's/^/  /' "$log" >&2; fail "second make generate-config failed"; }
echo "OK: make generate-config is re-runnable"
echo "PASS: 62_generate_config"
