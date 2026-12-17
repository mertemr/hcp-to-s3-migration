#!/usr/bin/env bash
# Fail when a tracked, staged or untracked-but-not-ignored file contains a term from a private denylist.
#
# The denylist is `.private-denylist` in the repository root (gitignored), or the file named by
# $PRIVATE_DENYLIST. One term per line, matched case-insensitively as a fixed string; blank lines and
# lines starting with `#` are ignored. The script prints file:line of each hit and never prints the
# terms. Without a denylist (CI) it prints "no denylist, skipping" and exits 0.
#
# Usage: scripts/check-private-identifiers.sh [--root DIR]
# Exit:  0 no hit or no denylist, 1 at least one hit, 2 usage or setup error.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
while [ $# -gt 0 ]; do
  case "$1" in
    --root) [ $# -ge 2 ] || { echo "check-private-identifiers: --root needs a directory" >&2; exit 2; }
            root="$(cd "$2" && pwd)"; shift 2 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "check-private-identifiers: unknown argument: $1" >&2; exit 2 ;;
  esac
done

denylist="${PRIVATE_DENYLIST:-$root/.private-denylist}"
if [ ! -f "$denylist" ]; then
  echo "no denylist, skipping"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Terms only: drop comments and blank lines (an empty pattern would match every line).
grep -v -E '^[[:space:]]*(#|$)' "$denylist" > "$work/terms" || true
if [ ! -s "$work/terms" ]; then
  echo "denylist has no terms, skipping"
  exit 0
fi

git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || { echo "check-private-identifiers: $root is not a git work tree" >&2; exit 2; }

# Tracked, staged and untracked-but-not-ignored files (the denylist itself is ignored by git).
git -C "$root" ls-files -z --cached --others --exclude-standard | sort -zu > "$work/files"

hits=0
while IFS= read -r -d '' f; do
  [ -f "$root/$f" ] || continue
  [ "$root/$f" = "$denylist" ] && continue
  # -I skips binary files; -n gives the line number; the matching text is dropped before printing.
  if out="$(cd "$root" && grep -I -i -F -n -f "$work/terms" -- "$f" 2>/dev/null | cut -d: -f1)"; then
    while IFS= read -r n; do
      echo "$f:$n"
      hits=$((hits + 1))
    done <<<"$out"
  fi
done < "$work/files"

if [ "$hits" -gt 0 ]; then
  echo "check-private-identifiers: $hits hit(s) from the private denylist (terms not shown)" >&2
  exit 1
fi
echo "check-private-identifiers: no hits"
