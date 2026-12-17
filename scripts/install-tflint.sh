#!/usr/bin/env bash
# Install a pinned tflint release into ./.bin after checking the zip against a SHA-256 pinned below.
# Releases are also cosign-signed (checksums.txt.keyless.sig); cosign is not used here because the
# pinned digest already fixes the exact bytes. Bump TFLINT_VERSION and both digests together, taking
# the digests from the release's checksums.txt.
#
# Usage: scripts/install-tflint.sh [--dest DIR]
set -euo pipefail

TFLINT_VERSION="0.66.0"
SHA256_LINUX_AMD64="22be11cadc25cd02401e94c0ccc91aa63467debb8485c2a755d98f4c0a9d1e2e"
SHA256_LINUX_ARM64="1105a0a5ddee7cdac7957a3475571a946b839192ea1bc0c722c6c4686001067e"

dest="./.bin"
while [ $# -gt 0 ]; do
  case "$1" in
    --dest) [ $# -ge 2 ] || { echo "install-tflint: --dest needs a value" >&2; exit 1; }; dest="$2"; shift 2 ;;
    *) echo "install-tflint: unknown argument: $1" >&2; exit 1 ;;
  esac
done

[ "$(uname -s)" = Linux ] || { echo "install-tflint: only Linux is supported (CI runner)" >&2; exit 1; }
case "$(uname -m)" in
  x86_64) arch=amd64; want="$SHA256_LINUX_AMD64" ;;
  aarch64 | arm64) arch=arm64; want="$SHA256_LINUX_ARM64" ;;
  *) echo "install-tflint: unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
zip="tflint_linux_${arch}.zip"
curl -fsSL -o "$tmp/$zip" "https://github.com/terraform-linters/tflint/releases/download/v${TFLINT_VERSION}/${zip}"
got="$(sha256sum "$tmp/$zip" | cut -d' ' -f1)"
if [ "$got" != "$want" ]; then
  echo "install-tflint: checksum mismatch for $zip: expected $want, got $got" >&2
  exit 1
fi
mkdir -p "$dest"
unzip -q -o "$tmp/$zip" tflint -d "$dest"
chmod +x "$dest/tflint"
echo "install-tflint: installed tflint ${TFLINT_VERSION} to $dest/tflint"
