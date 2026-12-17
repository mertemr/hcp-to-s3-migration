#!/usr/bin/env bash
# Compare the state keys declared in code with the state objects in an S3 bucket.
#
#   audit-state-keys.sh --bucket BUCKET [--prefix PREFIX] [--declared FILE]... [DIR...]
#
# Declared keys come from two sources, which may be combined:
#   - literal `key = "..."` lines inside `backend "s3" { ... }` blocks of the *.tf files under each DIR
#     (searched recursively, .terraform/ skipped)
#   - each --declared FILE: one key per line; blank lines and lines starting with # are ignored. Use
#     it for keys computed outside the code, e.g. a wrapper script that passes
#     -backend-config=key=<stack>/<env>/terraform.tfstate. A partial `backend "s3" {}` without a
#     literal key contributes nothing.
# State objects are the keys in BUCKET (under PREFIX when given) that end in .tfstate. Lock objects
# (.tflock) and anything else are ignored. Workspace states (default prefix env:/<workspace>/<key>)
# are plain keys like any other: list them in --declared, or they show up as "state, no root".
# With --prefix, declared keys that do not start with PREFIX are ignored, so one audit can be
# limited to one team's or one environment's part of a shared bucket.
#
# Output: two sorted sections, "declared, no state" (a root that was never applied or whose state
# was lost) and "state, no root" (a state object nothing declares), then a summary.
# Exit status: 0 both lists empty, 1 at least one entry, 2 usage or listing error.
# Needs: aws CLI v2, jq. Honours AWS_ENDPOINT_URL and the usual credential variables; pagination of
# list-objects-v2 is handled by the CLI.
set -euo pipefail

usage() { sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die() { echo "audit-state-keys: $*" >&2; exit 2; }

bucket="" prefix="" declared_files=() dirs=()
while [ $# -gt 0 ]; do
  case "$1" in
    --bucket) [ $# -ge 2 ] || usage; bucket="$2"; shift 2 ;;
    --prefix) [ $# -ge 2 ] || usage; prefix="$2"; shift 2 ;;
    --declared) [ $# -ge 2 ] || usage; declared_files+=("$2"); shift 2 ;;
    -h | --help) usage ;;
    -*) echo "audit-state-keys: unknown option $1" >&2; usage ;;
    *) dirs+=("$1"); shift ;;
  esac
done
[ -n "$bucket" ] || usage
[ ${#declared_files[@]} -gt 0 ] || [ ${#dirs[@]} -gt 0 ] || die "give at least one DIR or --declared FILE"
command -v jq >/dev/null 2>&1 || die "jq not found"
command -v aws >/dev/null 2>&1 || die "aws CLI not found"
export AWS_DEFAULT_OUTPUT=json AWS_PAGER=""

work="$(mktemp -d)"
cleanup() { rm -f "$work"/*; rmdir "$work"; }
trap cleanup EXIT
: >"$work/declared.raw"

# Literal keys of backend "s3" blocks. Tracks brace depth from the block's opening line; only a
# `key` argument directly in the block counts (depth 1), not one nested in an inner block.
for d in "${dirs[@]+"${dirs[@]}"}"; do
  [ -d "$d" ] || die "no such directory: $d"
  while IFS= read -r -d '' f; do
    awk '
      !inb && /^[[:space:]]*backend[[:space:]]+"s3"[[:space:]]*\{/ { inb = 1; depth = 0 }
      inb {
        line = $0
        if (depth == 1 && match(line, /^[[:space:]]*key[[:space:]]*=[[:space:]]*"[^"]*"/)) {
          k = substr(line, RSTART, RLENGTH); sub(/^[^"]*"/, "", k); sub(/"$/, "", k); print k
        }
        o = gsub(/\{/, "{", line); c = gsub(/\}/, "}", line); depth += o - c
        if (depth <= 0) inb = 0
      }
    ' "$f" >>"$work/declared.raw"
  done < <(find "$d" -name .terraform -prune -o -type f -name '*.tf' -print0)
done

for f in "${declared_files[@]+"${declared_files[@]}"}"; do
  [ -f "$f" ] || die "no such file: $f"
  sed -e 's/[[:space:]]*$//' -e '/^[[:space:]]*#/d' -e '/^$/d' "$f" >>"$work/declared.raw"
done

sort -u "$work/declared.raw" | awk -v p="$prefix" 'index($0, p) == 1' >"$work/declared"

aws s3api list-objects-v2 --bucket "$bucket" ${prefix:+--prefix "$prefix"} >"$work/list.json" 2>"$work/list.err" \
  || { sed 's/^/  /' "$work/list.err" >&2; die "cannot list s3://$bucket${prefix:+/$prefix}"; }
jq -r '.Contents[]?.Key | select(endswith(".tfstate"))' "$work/list.json" | sort -u >"$work/state"

comm -23 "$work/declared" "$work/state" >"$work/missing"
comm -13 "$work/declared" "$work/state" >"$work/orphan"

count() { wc -l <"$1" | tr -d ' '; }
echo "Bucket: s3://$bucket${prefix:+/$prefix}"
echo
echo "== declared, no state ($(count "$work/missing"))"
sed 's/^/  /' "$work/missing"
echo
echo "== state, no root ($(count "$work/orphan"))"
sed 's/^/  /' "$work/orphan"
echo
echo "Summary: $(count "$work/declared") declared, $(count "$work/state") state objects," \
  "$(count "$work/missing") declared without state, $(count "$work/orphan") state without root"
if [ -s "$work/missing" ] || [ -s "$work/orphan" ]; then exit 1; fi
echo "Both lists are empty: every declared key has a state object and every state object is declared."
