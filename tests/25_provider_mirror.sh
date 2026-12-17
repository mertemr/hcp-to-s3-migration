#!/usr/bin/env bash
# supply-chain-pinning: "Init from mirror offline".
# Builds a throwaway root module (hashicorp/random), locks it for the five platforms, builds the
# filesystem mirror with scripts/build-mirror.sh, then runs init with the registry unreachable:
#   (a) negative control: a CLI config with `direct {}` and a dead proxy must FAIL, proving the block works;
#   (b) the mirror CLI config with the same dead proxy must succeed with -lockfile=readonly;
#   (c) the lock file is byte-identical after init (hashes still match).
# Needs registry access once (locking and mirroring); the init steps need none.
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
mirror="$work/mirror"
mkdir "$mod"
cat >"$mod/main.tf" <<'TF'
terraform {
  required_providers {
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}
TF

platforms=(-platform=linux_amd64 -platform=linux_arm64 -platform=darwin_amd64 -platform=darwin_arm64 -platform=windows_amd64)
if ! "$tf" -chdir="$mod" providers lock "${platforms[@]}" >"$work/lock.log" 2>&1; then
  echo "FAIL: terraform providers lock could not run (registry access needed)" >&2
  sed 's/^/  /' "$work/lock.log" >&2
  exit 1
fi
cp "$mod/.terraform.lock.hcl" "$work/lock.before"

if ! TERRAFORM="$tf" bash scripts/build-mirror.sh --dir "$mod" --out "$mirror" >"$work/mirror.log" 2>&1; then
  echo "FAIL: build-mirror.sh failed" >&2
  sed 's/^/  /' "$work/mirror.log" >&2
  exit 1
fi
[ -f "$mirror/terraformrc" ] || { echo "FAIL: $mirror/terraformrc was not written" >&2; exit 1; }
if grep -q 'direct' "$mirror/terraformrc"; then
  echo "FAIL: mirror CLI config has a direct block" >&2
  exit 1
fi

cat >"$work/direct.tfrc" <<'RC'
provider_installation {
  direct {}
}
RC

# Registry blocked: every HTTP(S) request goes to a closed local port. NO_PROXY is empty so nothing bypasses it.
run_init() {
  local cfg="$1" log="$2"
  rm -rf "$mod/.terraform"
  env -u TF_PLUGIN_CACHE_DIR \
    TF_CLI_CONFIG_FILE="$cfg" TF_IN_AUTOMATION=1 \
    HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 NO_PROXY= \
    https_proxy=http://127.0.0.1:9 http_proxy=http://127.0.0.1:9 no_proxy= \
    "$tf" -chdir="$mod" init -input=false -lockfile=readonly >"$log" 2>&1
}

# (a) negative control
if run_init "$work/direct.tfrc" "$work/direct.log"; then
  echo "FAIL: init with direct installation succeeded under the blocked proxy; the block is not real" >&2
  exit 1
fi
echo "OK:   control: init with direct {} fails with the registry blocked"

# (b) mirror init
if ! run_init "$mirror/terraformrc" "$work/mirror-init.log"; then
  echo "FAIL: init from the mirror failed with the registry blocked" >&2
  sed 's/^/  /' "$work/mirror-init.log" >&2
  exit 1
fi
echo "OK:   init from the filesystem mirror succeeds with the registry blocked"

# (c) lock file unchanged
if ! cmp -s "$work/lock.before" "$mod/.terraform.lock.hcl"; then
  echo "FAIL: lock file changed during init from the mirror" >&2
  diff -u "$work/lock.before" "$mod/.terraform.lock.hcl" | sed 's/^/  /' >&2 || true
  exit 1
fi
echo "OK:   lock file is unchanged after init (hashes match the mirrored provider)"
echo "PASS: Init from mirror offline"
