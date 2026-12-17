#!/usr/bin/env bash
# CI treats provider lock files as read-only (supply-chain-pinning: "CI treats the lock file as
# read-only"). For every root module this runs
#     terraform init -backend=false -lockfile=readonly -input=false
# so a provider whose checksum is missing from or differs from .terraform.lock.hcl fails init, then
# `terraform validate`. Finally `git diff --exit-code` proves no lock file was rewritten.
# -backend=false: the lint job has no state bucket; the s3 backend is configured per environment.
#
# Terraform: $TERRAFORM if set, else ./.bin/terraform when present, else terraform from PATH.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -n "${TERRAFORM:-}" ]; then
  tf="$TERRAFORM"
elif [ -x "$PWD/.bin/terraform" ]; then
  tf="$PWD/.bin/terraform"
else
  tf="$(command -v terraform)" || { echo "ci-init-readonly: terraform not found" >&2; exit 1; }
fi

roots="$(bash scripts/check-lockfiles.sh --list)"
[ -n "$roots" ] || { echo "ci-init-readonly: no root modules found" >&2; exit 1; }

# A throwaway data dir keeps a developer's .terraform (possibly bound to the local s3 backend) out of
# the picture and leaves no .terraform behind. Providers are downloaded once into a shared cache.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-$work/plugin-cache}"
mkdir -p "$TF_PLUGIN_CACHE_DIR"

while IFS= read -r dir; do
  [ -n "$dir" ] || continue
  export TF_DATA_DIR="$work/data/$dir"
  echo "== init -lockfile=readonly + validate: $dir"
  "$tf" -chdir="$dir" init -backend=false -lockfile=readonly -input=false
  "$tf" -chdir="$dir" validate
done <<<"$roots"

# The pathspec has no leading directory part, so it also matches nested lock files.
if ! git diff --exit-code -- '*.terraform.lock.hcl'; then
  echo "ci-init-readonly: a lock file changed during CI; commit the update from a trusted machine" >&2
  exit 1
fi
echo "ci-init-readonly: lock files unchanged"
