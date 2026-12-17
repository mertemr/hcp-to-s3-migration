#!/usr/bin/env bash
# Every lint step CI runs, so `make lint` and the CI lint job cannot drift apart:
#   bash -n on scripts and tests, terraform fmt -check, init -lockfile=readonly + validate +
#   lock-file diff (scripts/ci-init-readonly.sh), tflint per root, five-platform lock check,
#   pin check of .github/workflows and examples/github-actions. Needs network access to the provider registry.
# Terraform and tflint: ./.bin/<tool> when present, else PATH.
set -euo pipefail
cd "$(dirname "$0")/.."

tool() {
  if [ -x "$PWD/.bin/$1" ]; then echo "$PWD/.bin/$1"; else command -v "$1" || { echo "lint: $1 not found (make terraform / scripts/install-tflint.sh)" >&2; return 1; }; fi
}
tf="$(tool terraform)"
tflint="$(tool tflint)"
export TERRAFORM="$tf"

echo "== bash -n"
for f in scripts/*.sh scripts/lib/*.sh tests/*.sh; do
  [ -f "$f" ] || continue
  bash -n "$f" || { echo "lint: syntax error in $f" >&2; exit 1; }
done

echo "== terraform fmt -check"
"$tf" fmt -check -recursive

bash scripts/ci-init-readonly.sh

echo "== tflint"
while IFS= read -r dir; do
  [ -n "$dir" ] || continue
  echo "-- $dir"
  "$tflint" --chdir="$dir"
done < <(bash scripts/check-lockfiles.sh --list)

echo "== lock files cover all platforms"
bash scripts/check-lockfiles.sh

echo "== workflow pins"
bash scripts/check-action-pins.sh
bash scripts/check-action-pins.sh examples/github-actions
echo "lint: ok"
