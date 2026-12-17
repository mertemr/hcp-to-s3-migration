#!/usr/bin/env bash
# state-backend: "Other stack's environment rejected", "MFA required" (rendered trust policies), and
# migration-guide "No static credentials" / "Apply bound to its environment": the stack roles get
# infrastructure permissions (plan: scoped infra-read; apply: only what apply_policy_arns names), and
# "Bucket configuration check": the default bucket admin keeps the caller role's path (admin.tftest.hcl).
# Runs bootstrap/tests/*.tftest.hcl (plan only, GitHub trust and MFA switched on). Needs Floci
# because the AWS provider looks up the account. Run `make bootstrap` first so the module is initialised.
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

out="$("$tf" -chdir=bootstrap test 2>&1)" || { echo "$out" >&2; fail "terraform test failed"; }
echo "$out" | tail -n 3
grep -q '8 passed, 0 failed' <<<"$out" || fail "expected 8 passing runs: $out"

# Applied by make bootstrap: no managed policies by default, a scoped infra-read inline policy per
# demo plan role.
for s in network app; do
  for r in plan apply; do
    attached="$(aws iam list-attached-role-policies --role-name "hcps3-$r-$s" --query 'AttachedPolicies[].PolicyArn' --output text)"
    [ -z "$attached" ] || fail "hcps3-$r-$s has managed policies by default: '$attached'"
  done
  aws iam get-role-policy --role-name "hcps3-plan-$s" --policy-name infra-read >/dev/null || fail "hcps3-plan-$s lacks infra-read"
done
echo "PASS: Stack roles have infrastructure permissions (plan: scoped infra-read, no managed policy; apply: explicit only)"
echo "PASS: Other stack's environment rejected (app apply trust accepts only environment app-apply, StringEquals)"
echo "PASS: Bucket configuration check: default bucket admin of an SSO assumed-role caller is the role ARN with its path; explicit admins win"
echo "PASS: MFA required (break-glass trust: own principals, no GitHub, aws:MultiFactorAuthPresent true; absent when off)"
