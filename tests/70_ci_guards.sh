#!/usr/bin/env bash
# supply-chain-pinning, CI guards:
#   "Tampered hash fails init"      a provider hash in a lock file is altered; init -lockfile=readonly
#                                   must fail with a checksum mismatch, and must not rewrite the file.
#   "Lock file not rewritten in CI" the untampered copy passes init and leaves the lock file identical;
#                                   scripts/ci-init-readonly.sh's git diff pathspec matches nested lock files.
#   "Unpinned action detected"      scripts/check-action-pins.sh rejects tag/branch refs and images
#                                   without a digest, accepts SHA-pinned ones, and passes on the real workflows.
# Needs network access to the provider registry (plugin cache lives in a temp dir). No Floci needed.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"
elif command -v terraform >/dev/null 2>&1; then tf="$(command -v terraform)"
else echo "FAIL: terraform not found" >&2; exit 1; fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# --- (a) lock file read-only ------------------------------------------------------------------------
export TF_PLUGIN_CACHE_DIR="$work/plugin-cache"
mkdir -p "$TF_PLUGIN_CACHE_DIR"
export TF_IN_AUTOMATION=1

good="$work/good"; bad="$work/bad"
mkdir "$good" "$bad"
cp bootstrap/*.tf bootstrap/.terraform.lock.hcl "$good/"
cp bootstrap/*.tf bootstrap/.terraform.lock.hcl "$bad/"

# Flip one character in every h1:/zh: hash of the copy. Terraform accepts a package when ANY recorded
# hash matches, so altering a single hash of several would still pass; each hash stays well-formed but wrong.
python3 - "$bad/.terraform.lock.hcl" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
def flip(m):
    h = m.group(2)
    return '"' + m.group(1) + ("A" if h[0] != "A" else "B") + h[1:] + '"'
s, n = re.subn(r'"((?:h1|zh):)([A-Za-z0-9+/=]+)"', flip, s)
assert n, "no h1:/zh: hash in lock file"
open(p, "w").write(s)
PY
cmp -s "$good/.terraform.lock.hcl" "$bad/.terraform.lock.hcl" && fail "tamper step left the lock file unchanged"
cp "$bad/.terraform.lock.hcl" "$work/bad.lock.before"

# Positive control: the untampered copy initialises and keeps its lock file.
if ! "$tf" -chdir="$good" init -backend=false -lockfile=readonly -input=false >"$work/good.log" 2>&1; then
  sed 's/^/  /' "$work/good.log" >&2
  fail "init -lockfile=readonly failed on the untampered lock file (positive control)"
fi
cmp -s bootstrap/.terraform.lock.hcl "$good/.terraform.lock.hcl" || fail "init rewrote the untampered lock file"

# Tampered: init must fail with a checksum/lock mismatch.
if "$tf" -chdir="$bad" init -no-color -backend=false -lockfile=readonly -input=false >"$work/bad.log" 2>&1; then
  fail "init succeeded with a tampered lock file"
fi
# Terraform wraps the message across lines behind a box-drawing prefix; flatten before matching.
tr -d '│╷╵' <"$work/bad.log" | tr '\n' ' ' | tr -s ' ' | grep -q "doesn't match any of the checksums previously recorded in the dependency lock file" \
  || { sed 's/^/  /' "$work/bad.log" >&2; fail "init failed, but not with a checksum/lock mismatch message"; }
cmp -s "$work/bad.lock.before" "$bad/.terraform.lock.hcl" || fail "failed init rewrote the tampered lock file"
[ ! -e "$bad/.terraform/providers" ] || fail "tampered init left an installed provider behind"
echo "PASS: tampered hash fails init, lock file not rewritten"

# The CI pathspec must see nested lock files: a change under bootstrap/ shows up in git diff.
git diff --quiet -- '*.terraform.lock.hcl' || fail "working tree has uncommitted lock file changes; commit or revert them first"
cp bootstrap/.terraform.lock.hcl "$work/bootstrap.lock.orig"
trap 'cp "$work/bootstrap.lock.orig" bootstrap/.terraform.lock.hcl; rm -rf "$work"' EXIT
printf '\n# tamper\n' >>bootstrap/.terraform.lock.hcl
if git diff --quiet --exit-code -- '*.terraform.lock.hcl'; then
  fail "git diff pathspec '*.terraform.lock.hcl' did not detect a change in bootstrap/"
fi
cp "$work/bootstrap.lock.orig" bootstrap/.terraform.lock.hcl
git diff --quiet --exit-code -- '*.terraform.lock.hcl' || fail "lock files differ after restore"
echo "PASS: lock-file git diff pathspec matches nested lock files and is clean now"

# --- (b) action pin check ---------------------------------------------------------------------------
check="scripts/check-action-pins.sh"
sha="3d3c42e5aac5ba805825da76410c181273ba90b1"
digest="sha256:8e4febf54c41f18b68d7970e81143fea68ed5f50c54688fae0f23a122587a7b5"
# wf NAME: write stdin to $work/NAME/w.yml
wf() { mkdir -p "$work/$1"; cat >"$work/$1/w.yml"; }
rejects() { # rejects NAME WHAT: the check must fail for $work/NAME
  if bash "$check" "$work/$1" >"$work/$1.log" 2>&1; then fail "check passed for $2"; fi
}

wf tag <<'EOF'
jobs:
  a:
    steps:
      - uses: actions/checkout@v4
EOF
rejects tag "uses: actions/checkout@v4"
grep -q 'w.yml:4:.*actions/checkout@v4' "$work/tag.log" || { cat "$work/tag.log" >&2; fail "failure did not name file:line of the unpinned action"; }

wf branch <<'EOF'
jobs:
  a:
    steps:
      - uses: actions/checkout@main
EOF
rejects branch "a branch ref"

wf reusable <<'EOF'
jobs:
  a:
    uses: org/repo/.github/workflows/x.yml@v1
EOF
rejects reusable "an unpinned reusable workflow"

wf short <<'EOF'
jobs:
  a:
    steps:
      - uses: actions/checkout@3d3c42e
EOF
rejects short "an abbreviated SHA"

wf ok <<EOF
jobs:
  a:
    steps:
      - uses: actions/checkout@$sha # v7.0.1
      - uses: ./.github/actions/local
      - uses: "actions/cache/restore@$sha"
      - uses: docker://alpine:3.20@$digest
EOF
bash "$check" "$work/ok" >"$work/ok.log" 2>&1 || { cat "$work/ok.log" >&2; fail "check rejected pinned references"; }

wf img <<'EOF'
jobs:
  a:
    services:
      floci:
        image: floci/floci:2.6.0
EOF
rejects img "an image without digest"
grep -q 'w.yml:5:.*floci/floci:2.6.0' "$work/img.log" || { cat "$work/img.log" >&2; fail "failure did not name the unpinned image line"; }

wf imgok <<EOF
jobs:
  a:
    container:
      image: floci/floci:2.6.0@$digest
EOF
bash "$check" "$work/imgok" >/dev/null 2>&1 || fail "check rejected a tag@digest image"

wf dockeruses <<'EOF'
jobs:
  a:
    steps:
      - uses: docker://alpine:3.20
EOF
rejects dockeruses "docker:// without digest"
echo "PASS: unpinned actions and images detected, pinned ones accepted"

# --- (c) the real workflows ------------------------------------------------------------------------
bash "$check" >"$work/real.log" 2>&1 || { cat "$work/real.log" >&2; fail "real .github/workflows are not fully pinned"; }
echo "PASS: real workflows pinned"
