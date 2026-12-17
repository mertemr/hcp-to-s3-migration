#!/usr/bin/env bash
# Walkthrough of `terraform plan -generate-config-out` on examples/generate-config (Floci only).
#
#   scripts/generate-config.sh           run the walkthrough
#   scripts/generate-config.sh --clean   delete the parameter, local state and generated.tf
#
# Steps, each stopping the script on failure:
#   1. create the unmanaged SSM parameter with the AWS CLI (skipped when it exists)
#   2. terraform plan -generate-config-out=generated.tf. With aws provider 6.x Terraform writes the
#      file but the plan itself fails: the generated block sets computed attributes (arn, id, version,
#      tags_all, ...) and `value = null`, and the provider requires one of value/insecure_value/value_wo.
#      Only the file counts at this step; it must contain the resource block.
#   3. review and edit, as Terraform's own header asks: drop the computed attributes and set
#      insecure_value from the real parameter (a plain String, not a secret). A real adoption would do
#      this by hand.
#   4. apply imports the parameter (the plan shows one in-place change too: state holds the imported
#      value in `value`, the config sets `insecure_value`; same text, so it is harmless), then plan -detailed-exitcode must exit 0. Otherwise the plan is
#      printed and the script fails.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/examples/generate-config"
name="/hcps3-example/legacy/setting"
log() { echo "generate-config: $*"; }
die() { echo "generate-config: $*" >&2; exit 1; }

if [ -n "${TERRAFORM:-}" ]; then tf="$TERRAFORM"
elif [ -x "$root/.bin/terraform" ]; then tf="$root/.bin/terraform"
else tf=terraform; fi

# Floci only: dummy credentials, never a real profile.
unset AWS_PROFILE AWS_SESSION_TOKEN
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true TF_IN_AUTOMATION=1

clean() { rm -f "$dir/generated.tf" "$dir/terraform.tfstate" "$dir/terraform.tfstate.backup"; }

if [ "${1:-}" = --clean ]; then
  aws ssm delete-parameter --name "$name" >/dev/null 2>&1 || true
  clean
  log "removed the parameter, local state and generated.tf"
  exit 0
fi

aws sts get-caller-identity >/dev/null 2>&1 || die "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"
tfv=(-input=false -no-color "-var=aws_endpoint=$AWS_ENDPOINT_URL")

# Start from nothing generated and nothing in state, so a re-run repeats the whole walkthrough.
clean
if ! aws ssm get-parameter --name "$name" >/dev/null 2>&1; then
  aws ssm put-parameter --name "$name" --type String --value hello --tags Key=owner,Value=legacy-team >/dev/null
  log "created unmanaged parameter $name"
fi

"$tf" -chdir="$dir" init -input=false >/dev/null || die "terraform init failed"

log "plan -generate-config-out=generated.tf"
"$tf" -chdir="$dir" plan "${tfv[@]}" -generate-config-out=generated.tf >"$dir/.generate.log" 2>&1 || true
rm -f "$dir/.generate.log"
grep -q 'resource "aws_ssm_parameter" "legacy"' "$dir/generated.tf" 2>/dev/null \
  || die "generated.tf was not written or has no aws_ssm_parameter.legacy block"

log "editing generated.tf: drop computed attributes, set insecure_value"
value="$(aws ssm get-parameter --name "$name" --query Parameter.Value --output text)"
sed -i -E \
  -e '/^[[:space:]]*(arn|has_value_wo|id|key_id|overwrite|value_wo|value_wo_version|version)[[:space:]]*=/d' \
  -e "s|^([[:space:]]*)value[[:space:]]*=.*|\\1insecure_value = \"$value\"|" \
  "$dir/generated.tf"
# tags_all spans a block of lines; delete what is left of it.
awk '/^[[:space:]]*tags_all[[:space:]]*=/ {skip=1} skip {if ($0 ~ /^[[:space:]]*}/) skip=0; next} {print}' \
  "$dir/generated.tf" >"$dir/generated.tf.new" && mv "$dir/generated.tf.new" "$dir/generated.tf"
"$tf" fmt "$dir/generated.tf" >/dev/null

log "apply (import)"
"$tf" -chdir="$dir" apply "${tfv[@]}" -auto-approve || die "apply failed"

log "plan -detailed-exitcode"
rc=0
"$tf" -chdir="$dir" plan "${tfv[@]}" -detailed-exitcode || rc=$?
[ "$rc" -eq 0 ] || die "follow-up plan is not clean (exit $rc), see the diff above"
log "OK: generated.tf adopted the parameter, follow-up plan has no changes"
