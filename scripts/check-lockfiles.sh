#!/usr/bin/env bash
# Check that every root module's committed .terraform.lock.hcl carries provider hashes for all five
# platforms (linux_amd64, linux_arm64, darwin_amd64, darwin_arm64, windows_amd64).
#
# Method: a lock file cannot tell which h1: hash belongs to which platform, so the check regenerates
# it. For each root module the script copies its *.tf files and the committed lock file into a temp
# directory, runs `terraform providers lock` with the five platforms there, and fails unless the
# result is byte-identical to the committed file. A missing platform makes the regenerated file add
# the hash back, so the two files differ. Needs network access to the provider registry.
#
# Root modules are found under bootstrap, stacks/*, recovery/discover and examples/*: a directory is a
# root when one of its *.tf files has a terraform block that contains required_providers.
#
# Usage:
#   scripts/check-lockfiles.sh                 check every root module (exit 0 when none exist yet)
#   scripts/check-lockfiles.sh --dir DIR       check only DIR (used by tests/20_lockfiles.sh)
#   scripts/check-lockfiles.sh --list          print the root module directories, one per line
#
# Terraform: $TERRAFORM if set, else ./.bin/terraform when present, else terraform from PATH.
set -euo pipefail

# Keep in sync with LOCK_PLATFORMS in the Makefile.
PLATFORMS=(linux_amd64 linux_arm64 darwin_amd64 darwin_arm64 windows_amd64)

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

die() { echo "check-lockfiles: $*" >&2; exit 1; }

terraform_bin() {
  if [ -n "${TERRAFORM:-}" ]; then
    echo "$TERRAFORM"
  elif [ -x "$root/.bin/terraform" ]; then
    echo "$root/.bin/terraform"
  elif command -v terraform >/dev/null 2>&1; then
    command -v terraform
  else
    die "terraform not found (run 'make terraform' or put terraform on PATH)"
  fi
}

# is_root DIR: true when a *.tf file in DIR has a terraform block containing required_providers.
is_root() {
  local dir="$1" f
  for f in "$dir"/*.tf; do
    [ -f "$f" ] || continue
    if awk '
      /^[[:space:]]*terraform[[:space:]]*[{]/ { in_block = 1; depth = 0 }
      in_block {
        opens = gsub(/[{]/, "{"); closes = gsub(/[}]/, "}")
        depth += opens - closes
        if ($0 ~ /required_providers/) found = 1
        if (depth <= 0) in_block = 0
      }
      END { exit found ? 0 : 1 }
    ' "$f"; then
      return 0
    fi
  done
  return 1
}

discover_roots() {
  local dir
  for dir in bootstrap stacks/* recovery/discover examples/*; do
    [ -d "$dir" ] || continue
    if is_root "$dir"; then
      echo "${dir%/}"
    fi
  done
}

list_mode=0
single_dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    --list) list_mode=1; shift ;;
    --dir) [ $# -ge 2 ] || die "--dir needs a value"; single_dir="$2"; shift 2 ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

if [ "$list_mode" -eq 1 ]; then
  discover_roots
  exit 0
fi

if [ -n "$single_dir" ]; then
  [ -d "$single_dir" ] || die "no such directory: $single_dir"
  roots="$(cd "$single_dir" && pwd)"
else
  roots="$(discover_roots)"
fi

if [ -z "$roots" ]; then
  echo "check-lockfiles: no root modules yet, nothing to check"
  exit 0
fi

tf="$(terraform_bin)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

platform_args=()
for p in "${PLATFORMS[@]}"; do
  platform_args+=("-platform=$p")
done

failures=0
while IFS= read -r dir; do
  [ -n "$dir" ] || continue
  lock="$dir/.terraform.lock.hcl"
  if [ ! -f "$lock" ]; then
    echo "FAIL: $dir has no .terraform.lock.hcl (run 'make lock')" >&2
    failures=$((failures + 1))
    continue
  fi

  name="$(echo "$dir" | tr '/' '_')"
  scratch="$work/$name"
  mkdir -p "$scratch"
  cp "$dir"/*.tf "$scratch/"
  cp "$lock" "$scratch/.terraform.lock.hcl"

  if ! "$tf" -chdir="$scratch" providers lock "${platform_args[@]}" >"$scratch/lock.log" 2>&1; then
    echo "FAIL: terraform providers lock failed for $dir" >&2
    sed 's/^/  /' "$scratch/lock.log" >&2
    failures=$((failures + 1))
    continue
  fi

  if cmp -s "$lock" "$scratch/.terraform.lock.hcl"; then
    echo "OK:   $dir lock file covers ${#PLATFORMS[@]} platforms"
  else
    echo "FAIL: $dir lock file does not cover all ${#PLATFORMS[@]} platforms (regenerated file differs):" >&2
    diff -u "$lock" "$scratch/.terraform.lock.hcl" | sed 's/^/  /' >&2 || true
    failures=$((failures + 1))
  fi
done <<<"$roots"

if [ "$failures" -gt 0 ]; then
  echo "check-lockfiles: $failures root module(s) failed" >&2
  exit 1
fi
echo "check-lockfiles: all root modules cover ${#PLATFORMS[@]} platforms"
