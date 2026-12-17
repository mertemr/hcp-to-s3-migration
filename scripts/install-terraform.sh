#!/usr/bin/env bash
# Install the Terraform version pinned in .terraform-version after verifying it twice:
#   1. gpg: terraform_<v>_SHA256SUMS.sig must be a valid signature, over SHA256SUMS, made by a key
#      whose primary fingerprint is the pinned HASHICORP_FINGERPRINT below.
#   2. sha256sum: the zip must match its line in SHA256SUMS.
# Nothing is installed unless both pass. The public key is committed at scripts/keys/hashicorp.asc
# (from https://www.hashicorp.com/.well-known/pgp-key.txt); its fingerprint is checked against the
# pinned constant before it is imported into a throwaway keyring.
#
# Usage: scripts/install-terraform.sh [--dest DIR] [--from-dir DIR]
#   --dest DIR      install directory (default ./.bin)
#   --from-dir DIR  use pre-downloaded terraform_<v>_<os>_<arch>.zip, _SHA256SUMS and _SHA256SUMS.sig
#                   from DIR instead of the network (used by tests with corrupted fixtures)
set -euo pipefail

HASHICORP_FINGERPRINT="C874011F0AB405110D02105534365D9472D7468F"
BASE_URL="https://releases.hashicorp.com/terraform"

root="$(cd "$(dirname "$0")/.." && pwd)"
dest="./.bin"
from_dir=""

die() { echo "install-terraform: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dest) [ $# -ge 2 ] || die "--dest needs a value"; dest="$2"; shift 2 ;;
    --from-dir) [ $# -ge 2 ] || die "--from-dir needs a value"; from_dir="$2"; shift 2 ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

version="$(tr -d '[:space:]' <"$root/.terraform-version")"
[ -n "$version" ] || die ".terraform-version is empty"

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) die "unsupported OS: $(uname -s)" ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=amd64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac

zip_name="terraform_${version}_${os}_${arch}.zip"
sums_name="terraform_${version}_SHA256SUMS"
sig_name="${sums_name}.sig"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GNUPGHOME="$work/gnupg"
mkdir -m 700 "$GNUPGHOME"

if [ -n "$from_dir" ]; then
  for f in "$zip_name" "$sums_name" "$sig_name"; do
    [ -f "$from_dir/$f" ] || die "missing $from_dir/$f"
    cp "$from_dir/$f" "$work/$f"
  done
else
  for f in "$zip_name" "$sums_name" "$sig_name"; do
    curl -fsSL --retry 3 -o "$work/$f" "$BASE_URL/$version/$f" || die "download failed: $BASE_URL/$version/$f"
  done
fi

# Pinned key: committed file must carry exactly the pinned primary fingerprint.
key="$root/scripts/keys/hashicorp.asc"
[ -f "$key" ] || die "missing $key"
key_fprs="$(gpg --batch --show-keys --with-colons "$key" | awk -F: '$1=="pub"{p=1;next} p&&$1=="fpr"{print $10;p=0}')"
[ "$key_fprs" = "$HASHICORP_FINGERPRINT" ] || die "committed key fingerprint (${key_fprs:-none}) does not match the pinned fingerprint"
gpg --batch --quiet --import "$key" 2>/dev/null || die "could not import $key"

# Signature: require VALIDSIG whose primary-key fingerprint (last field) is the pinned one.
status="$(gpg --batch --status-fd 1 --verify "$work/$sig_name" "$work/$sums_name" 2>/dev/null)" || true
if ! printf '%s\n' "$status" | awk -v fpr="$HASHICORP_FINGERPRINT" '$1=="[GNUPG:]" && $2=="VALIDSIG" && $NF==fpr {ok=1} END{exit !ok}'; then
  die "SHA256SUMS signature does not verify against pinned fingerprint $HASHICORP_FINGERPRINT; nothing installed"
fi

# Checksum: the zip must match its entry in the (now trusted) SHA256SUMS.
grep -F "  $zip_name" "$work/$sums_name" >"$work/zip.sum" || die "$zip_name not listed in $sums_name"
(cd "$work" && sha256sum -c zip.sum >/dev/null 2>&1) || die "SHA-256 of $zip_name does not match $sums_name; nothing installed"
sha="$(cut -d' ' -f1 "$work/zip.sum")"

mkdir "$work/out"
unzip -q -o "$work/$zip_name" terraform -d "$work/out" || die "could not extract terraform from $zip_name"
chmod 0755 "$work/out/terraform"

mkdir -p "$dest"
# Same filesystem as the target so the final mv is an atomic rename.
cp "$work/out/terraform" "$dest/.terraform.$$"
mv -f "$dest/.terraform.$$" "$dest/terraform"

echo "verified sha256 $sha  $zip_name"
echo "installed terraform $version to $dest/terraform"
