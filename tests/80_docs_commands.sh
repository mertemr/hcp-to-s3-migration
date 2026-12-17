#!/usr/bin/env bash
# migration-guide: every `make <target>` and `scripts/<name>.sh` named in docs/*.md and README.md
# must exist (a Makefile target, a script file). Needs no Floci.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
files=(docs/*.md README.md)

while read -r t; do
  [ -n "$t" ] || continue
  if ! grep -E '^[a-z][a-z -]*:' Makefile | sed 's/:.*//' | tr ' ' '\n' | grep -qx -- "$t"; then
    echo "FAIL: docs mention 'make $t' but the Makefile has no such target" >&2
    fail=1
  fi
done < <(grep -hoE '\bmake [a-z][a-z-]*' "${files[@]}" | awk '{print $2}' | sort -u)

while read -r s; do
  [ -n "$s" ] || continue
  if [ ! -f "$s" ]; then
    echo "FAIL: docs mention '$s' but the file does not exist" >&2
    fail=1
  fi
done < <(grep -hoE 'scripts/[a-z0-9_/-]+\.sh' "${files[@]}" | sort -u)

[ "$fail" -eq 0 ] || exit 1
echo "PASS: every make target and script named in the docs exists"
