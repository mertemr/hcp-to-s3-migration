#!/usr/bin/env bash
# Fail when a GitHub workflow depends on something that is not pinned by digest.
#
# Rules (supply-chain-pinning: "CI dependencies pinned by digest"):
#   - `uses: owner/repo[/path]@<40 hex chars>` for every action and reusable workflow. A tag or branch
#     (@v4, @main) fails. A trailing `# v4.1.0` comment is allowed and encouraged.
#   - `uses: ./local/path` is local and always fine.
#   - `uses: docker://image` and every `image:` / `container:` image must be `name:tag@sha256:<64 hex>`.
# Offending lines are printed as file:line: text. Exit 1 when any exists, 0 otherwise.
#
# Usage: scripts/check-action-pins.sh [DIR]    (default .github/workflows, relative to the repo root)
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
dir="${1:-$root/.github/workflows}"
[ -d "$dir" ] || { echo "check-action-pins: no such directory: $dir" >&2; exit 1; }

sha_re='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(/[A-Za-z0-9_./-]+)?@[0-9a-f]{40}$'
image_re='^.+:[^/@:]+@sha256:[0-9a-f]{64}$'
docker_re='^docker://.+:[^/@:]+@sha256:[0-9a-f]{64}$'

failures=0
checked=0
shopt -s nullglob
for f in "$dir"/*.yml "$dir"/*.yaml; do
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    # key: value, ignoring comment-only lines and a leading "- ".
    stripped="${line#"${line%%[![:space:]]*}"}"
    case "$stripped" in '#'*) continue ;; esac
    stripped="${stripped#- }"
    stripped="${stripped#"${stripped%%[![:space:]]*}"}"
    case "$stripped" in
      uses:* | image:* | container:*) ;;
      *) continue ;;
    esac
    key="${stripped%%:*}"
    value="${stripped#*:}"
    value="${value%%[[:space:]]#*}"            # drop trailing comment
    value="${value#"${value%%[![:space:]]*}"}"  # trim
    value="${value%"${value##*[![:space:]]}"}"
    value="${value//\"/}"
    value="${value//\'/}"
    # `container:` with a nested mapping has no value here; its `image:` line is checked on its own.
    [ -n "$value" ] || continue
    checked=$((checked + 1))
    ok=0
    case "$key" in
      uses)
        case "$value" in
          ./*) ok=1 ;;
          docker://*) [[ "$value" =~ $docker_re ]] && ok=1 ;;
          *) [[ "$value" =~ $sha_re ]] && ok=1 ;;
        esac
        ;;
      image | container)
        [[ "$value" =~ $image_re ]] && ok=1
        ;;
    esac
    if [ "$ok" -eq 0 ]; then
      echo "$f:$n: not pinned by digest: $stripped" >&2
      failures=$((failures + 1))
    fi
  done <"$f"
done

if [ "$failures" -gt 0 ]; then
  echo "check-action-pins: $failures reference(s) not pinned (actions need a full 40-char commit SHA, images need tag@sha256:digest)" >&2
  exit 1
fi
echo "check-action-pins: $checked reference(s) pinned in $dir"
