#!/usr/bin/env bash
# Build a Terraform provider filesystem mirror and the CLI config that uses it.
#
# For each root module, runs `terraform providers mirror` for the host platform and linux_amd64 into
# the mirror directory (default ./.mirror), then writes <mirror>/terraformrc with a filesystem_mirror
# block and no direct block, so init can only install from the mirror. Needs registry access once.
#
# Root modules come from scripts/check-lockfiles.sh --list. With none, only the config is written.
#
# Usage:
#   scripts/build-mirror.sh                    mirror every root module into ./.mirror
#   scripts/build-mirror.sh --dir DIR          mirror only DIR (used by tests/25_provider_mirror.sh)
#   scripts/build-mirror.sh --out DIR          write the mirror to DIR instead of ./.mirror
#
# Terraform: $TERRAFORM if set, else ./.bin/terraform when present, else terraform from PATH.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"

die() { echo "build-mirror: $*" >&2; exit 1; }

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

single_dir=""
out="$root/.mirror"
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) [ $# -ge 2 ] || die "--dir needs a value"; single_dir="$2"; shift 2 ;;
    --out) [ $# -ge 2 ] || die "--out needs a value"; out="$2"; shift 2 ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

tf="$(terraform_bin)"
host="$("$tf" version -json | jq -r .platform)"
[ -n "$host" ] && [ "$host" != "null" ] || die "cannot read the host platform from terraform version -json"

mkdir -p "$out"
out="$(cd "$out" && pwd)"

if [ -n "$single_dir" ]; then
  [ -d "$single_dir" ] || die "no such directory: $single_dir"
  roots="$(cd "$single_dir" && pwd)"
else
  roots="$(cd "$root" && bash scripts/check-lockfiles.sh --list | sed "s#^#$root/#")"
fi

platforms=("$host")
[ "$host" = "linux_amd64" ] || platforms+=("linux_amd64")
platform_args=()
for p in "${platforms[@]}"; do
  platform_args+=("-platform=$p")
done

if [ -z "$roots" ]; then
  echo "build-mirror: no root modules yet, nothing to mirror"
else
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    echo "== mirror $dir (${platforms[*]})"
    "$tf" -chdir="$dir" providers mirror "${platform_args[@]}" "$out" || die "terraform providers mirror failed for $dir"
  done <<<"$roots"
fi

cat >"$out/terraformrc" <<RC
provider_installation {
  filesystem_mirror {
    path    = "$out"
    include = ["registry.terraform.io/*/*"]
  }
}
RC

echo "build-mirror: mirror in $out"
echo "Use it with:"
echo "  export TF_CLI_CONFIG_FILE=$out/terraformrc"
