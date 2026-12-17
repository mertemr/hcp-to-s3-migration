#!/usr/bin/env bash
# supply-chain-pinning: "Lock file covers all platforms".
# Builds a throwaway root module (hashicorp/random), locks it for the five platforms with the same
# command as `make lock`, then runs scripts/check-lockfiles.sh --dir on it. The check must pass on the
# generated file, fail when one h1: hash is removed, and fail when the lock file is missing.
# Needs network access to the provider registry. Leaves nothing behind (temp dir removed on exit).
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -x "$PWD/.bin/terraform" ]; then
  tf="$PWD/.bin/terraform"
elif command -v terraform >/dev/null 2>&1; then
  tf="$(command -v terraform)"
else
  echo "FAIL: terraform not found (run 'make terraform' or put terraform on PATH)" >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mod="$work/module"
mkdir "$mod"
cat >"$mod/main.tf" <<'EOF'
terraform {
  required_providers {
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}
EOF

platforms=(-platform=linux_amd64 -platform=linux_arm64 -platform=darwin_amd64 -platform=darwin_arm64 -platform=windows_amd64)
if ! "$tf" -chdir="$mod" providers lock "${platforms[@]}" >"$work/lock.log" 2>&1; then
  echo "FAIL: terraform providers lock could not run (registry access needed)" >&2
  sed 's/^/  /' "$work/lock.log" >&2
  exit 1
fi

lock="$mod/.terraform.lock.hcl"
h1_count="$(grep -c 'h1:' "$lock" || true)"
if [ "$h1_count" -ne 5 ]; then
  echo "FAIL: expected 5 h1: hashes after locking for five platforms, found $h1_count" >&2
  exit 1
fi

# 1. Generated lock file passes.
if ! bash scripts/check-lockfiles.sh --dir "$mod" >"$work/pass.log" 2>&1; then
  echo "FAIL: check-lockfiles.sh rejected a complete lock file" >&2
  sed 's/^/  /' "$work/pass.log" >&2
  exit 1
fi
echo "OK: check passes on the five-platform lock file"

# 2. Remove one h1: line (one platform's hash) and expect the check to fail.
awk 'BEGIN { done = 0 } /h1:/ && !done { done = 1; next } { print }' "$lock" >"$work/broken.hcl"
cp "$work/broken.hcl" "$lock"
if bash scripts/check-lockfiles.sh --dir "$mod" >"$work/fail.log" 2>&1; then
  echo "FAIL: check-lockfiles.sh accepted a lock file with one platform hash removed" >&2
  exit 1
fi
if ! grep -q 'does not cover all 5 platforms' "$work/fail.log"; then
  echo "FAIL: check failed, but not for the missing-platform reason" >&2
  sed 's/^/  /' "$work/fail.log" >&2
  exit 1
fi
echo "OK: check fails when one platform hash is removed"

# 3. Missing lock file is a failure.
rm -f "$lock"
if bash scripts/check-lockfiles.sh --dir "$mod" >"$work/missing.log" 2>&1; then
  echo "FAIL: check-lockfiles.sh accepted a root module without a lock file" >&2
  exit 1
fi
echo "OK: check fails when the lock file is missing"

echo "PASS: lock file covers all platforms"
