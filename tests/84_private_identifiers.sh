#!/usr/bin/env bash
# common-pitfalls: "No private identifiers". scripts/check-private-identifiers.sh must
#   1. exit 1 and print file:line (not the term) for a planted term in a tracked file of a throwaway repo,
#      also when the term differs in case;
#   2. exit 0 when the term is absent, and exit 0 with "no denylist, skipping" without a denylist;
#   3. pass on this repository with the maintainer's real .private-denylist (skipped with a message
#      when the file does not exist, as in CI). The real denylist is never printed.
# Needs no Floci.
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
check="$repo/scripts/check-private-identifiers.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

term="zz-planted-term-$$"
git init -q "$work/r"
printf '# comment\n\n%s\n' "$term" > "$work/denylist"
printf 'nothing to see\n' > "$work/r/clean.md"
git -C "$work/r" add clean.md

# 2a. clean repo, denylist present
PRIVATE_DENYLIST="$work/denylist" "$check" --root "$work/r" >/dev/null || fail "clean repo should pass"

# 1. planted term, different case, on line 2 of a tracked file
printf 'line one\nsome %s here\n' "$(echo "$term" | tr a-z A-Z)" > "$work/r/notes.md"
git -C "$work/r" add notes.md
rc=0; out="$(PRIVATE_DENYLIST="$work/denylist" "$check" --root "$work/r" 2>"$work/err")" || rc=$?
[ "$rc" -eq 1 ] || fail "planted term: expected exit 1, got $rc"
grep -qx 'notes.md:2' <<<"$out" || fail "planted term: expected notes.md:2 in output, got: $out"
grep -qiF -- "$term" <<<"$out$(cat "$work/err")" && fail "the term must not be printed"

# 1b. an untracked, not ignored file counts too
git -C "$work/r" rm -q -f --cached notes.md; mv "$work/r/notes.md" "$work/r/untracked.md"
rc=0; out="$(PRIVATE_DENYLIST="$work/denylist" "$check" --root "$work/r" 2>/dev/null)" || rc=$?
[ "$rc" -eq 1 ] && grep -qx 'untracked.md:2' <<<"$out" || fail "untracked file should be scanned (rc=$rc)"

# 2b. term removed again
rm "$work/r/untracked.md"
PRIVATE_DENYLIST="$work/denylist" "$check" --root "$work/r" >/dev/null || fail "repo without the term should pass"

# 2c. no denylist at all
rc=0; out="$(PRIVATE_DENYLIST="$work/missing" "$check" --root "$work/r")" || rc=$?
[ "$rc" -eq 0 ] && grep -q 'no denylist, skipping' <<<"$out" || fail "missing denylist: expected skip and exit 0"

# 3. the real repository
if [ -f "$repo/.private-denylist" ]; then
  "$check" >/dev/null || fail "tracked files contain a term from .private-denylist (run scripts/check-private-identifiers.sh)"
  echo "PASS: planted term caught, clean repo passes, real denylist passes"
else
  echo "SKIP: no .private-denylist here; real-repository check not run"
  echo "PASS: planted term caught, clean repo passes"
fi
