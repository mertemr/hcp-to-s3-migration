#!/usr/bin/env bash
# Roll a stack's state back to an earlier S3 object version.
#
#   scripts/state-rollback.sh <stack> <env> [--list]
#
# --list prints every version of <stack>/<env>/terraform.tfstate: version id, LastModified, size,
# serial and lineage (newest first, "current" marks the live one). Without --list the previous
# version (the one just before the current) is restored; VERSION_ID=<id> picks another one.
#
# How: the chosen version is COPIED over the current key (s3api copy-object with the backend's KMS
# key). That creates a NEW version whose bytes equal the old one. No version is ever deleted, so the
# bad write stays in the history for inspection, and the bucket policy needs only PutObject (state
# deletes are break-glass only). Rolling back twice in a row therefore toggles between two versions;
# use --list and VERSION_ID to be exact.
#
# Refuses when:
#   - <key>.tflock exists: a Terraform run holds the lock. This script does not take the lock itself,
#     so the operator must make sure no plan/apply is running (CI included) between the check and the
#     copy, and that nobody starts one until it has finished.
#   - the chosen version's lineage differs from the current one, unless ALLOW_LINEAGE_CHANGE=1. A
#     different lineage is a different state history (a state recreated from scratch, another
#     workspace, or the new lineage Terraform 1.15.9 stamps on a first write into an empty key, see
#     the Path A notes in docs/migration-guide.md). Restoring it replaces the record of the real
#     infrastructure with another history, which is rarely what a rollback means.
#
# Afterwards `terraform plan -detailed-exitcode` must exit 0; the restored serial is printed.
# Local target only changes credentials/endpoint, as in scripts/tf.sh (TARGET=local|aws).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -ge 2 ] && [ $# -le 3 ] || { sed -n '4p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
stack="$1" env_name="$2" mode="${3:-}"
case "$mode" in "" | --list) ;; *) echo "state-rollback: unknown option $mode" >&2; exit 2 ;; esac
log() { echo "state-rollback: $*"; }
die() { echo "state-rollback: $*" >&2; exit 1; }
tf() { bash "$root/scripts/tf.sh" "$stack" "$env_name" "$@"; }

# shellcheck source=lib/backend.sh
. "$root/scripts/lib/backend.sh"
backend_load "$root" "${TARGET:-local}" "$env_name" || die "backend settings unreadable (see above)"
key="$stack/$env_name/terraform.tfstate"

work="$(mktemp -d)"
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

# Versions of exactly this key, newest first: "<VersionId> <IsLatest> <LastModified> <Size>" per line.
mapfile -t rows < <(backend_aws s3api list-object-versions --bucket "$bucket" --prefix "$key" --output json \
  | jq -r --arg k "$key" '[.Versions[]? | select(.Key == $k)] | sort_by(.LastModified) | reverse | .[]
      | [.VersionId, .IsLatest, .LastModified, .Size] | @tsv')
[ "${#rows[@]}" -gt 0 ] || die "no versions of s3://$bucket/$key"

fetch() { # <version id> <file>: download one version, readable by the owner only
  ( umask 077; backend_aws s3api get-object --bucket "$bucket" --key "$key" --version-id "$1" "$2" >/dev/null ) \
    || die "cannot download version $1 of $key"
  chmod 600 "$2"
}
field() { jq -r "$1 // \"?\"" "$2" 2>/dev/null || echo "?"; } # serial/lineage of a downloaded version

current=""
for row in "${rows[@]}"; do
  IFS=$'\t' read -r vid latest _ _ <<<"$row"
  [ "$latest" = true ] && current="$vid"
done
[ -n "$current" ] || die "no current version of $key (latest entry is a delete marker?)"

if [ "$mode" = --list ]; then
  printf '%-34s %-26s %7s %7s  %s\n' VERSION_ID LAST_MODIFIED SIZE SERIAL LINEAGE
  for row in "${rows[@]}"; do
    IFS=$'\t' read -r vid latest lm size <<<"$row"
    fetch "$vid" "$work/v"
    printf '%-34s %-26s %7s %7s  %s%s\n' "$vid" "$lm" "$size" "$(field .serial "$work/v")" "$(field .lineage "$work/v")" \
      "$([ "$latest" = true ] && echo '  (current)')"
    rm -f "$work/v"
  done
  exit 0
fi

# Which version to restore: VERSION_ID, else the one right after the current in newest-first order.
target="${VERSION_ID:-}"
if [ -z "$target" ]; then
  [ "${#rows[@]}" -ge 2 ] || die "$key has only one version; there is no previous version to restore"
  IFS=$'\t' read -r target _ <<<"${rows[1]}"
fi
[ "$target" != "$current" ] || die "version $target is already the current one; nothing to restore"
grep -q "^$target"$'\t' <<<"$(printf '%s\n' "${rows[@]}")" || die "VERSION_ID $target is not a version of $key (see --list)"

# Lock: a run in flight holds <key>.tflock.
if backend_aws s3api head-object --bucket "$bucket" --key "$key.tflock" >/dev/null 2>&1; then
  die "s3://$bucket/$key.tflock exists: a Terraform run holds the state lock. Wait for it, or if it is stale see 'terraform force-unlock'; nothing was changed"
fi

fetch "$current" "$work/current"
fetch "$target" "$work/target"
cur_lineage="$(field .lineage "$work/current")" tgt_lineage="$(field .lineage "$work/target")"
if [ "$cur_lineage" != "$tgt_lineage" ] && [ "${ALLOW_LINEAGE_CHANGE:-}" != 1 ]; then
  die "version $target has lineage $tgt_lineage, the current state has $cur_lineage: a different state history. Refusing; set ALLOW_LINEAGE_CHANGE=1 only if that is really what you want"
fi
log "restoring $target (serial $(field .serial "$work/target")) over current $current (serial $(field .serial "$work/current"))"

# Copy, never delete: the old bytes become a new version.
backend_aws s3api copy-object --bucket "$bucket" --key "$key" --copy-source "$bucket/$key?versionId=$target" \
  --server-side-encryption aws:kms --ssekms-key-id "$kms" >/dev/null || die "copy-object failed; the current state was not changed"

backend_aws s3api get-object --bucket "$bucket" --key "$key" "$work/after" >/dev/null || die "cannot read back $key"
[ "$(sha256sum <"$work/after")" = "$(sha256sum <"$work/target")" ] || die "the object now at $key differs from version $target"
log "restored: $key now holds lineage $tgt_lineage serial $(field .serial "$work/after")"

tf init -reconfigure >/dev/null || die "terraform init failed"
rc=0
out="$(tf plan -detailed-exitcode -no-color 2>&1)" || rc=$?
case "$rc" in
  0) log "plan: no changes" ;;
  2) echo "$out"; die "plan wants changes after the rollback: the restored state does not match the configuration or the real infrastructure" ;;
  *) echo "$out" >&2; die "plan failed (exit $rc)" ;;
esac
