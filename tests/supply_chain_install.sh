#!/usr/bin/env bash
# supply-chain-pinning: "Bad checksum rejected" and "Bad signature rejected".
# Downloads the real release artifacts once into tests/.cache (gitignored), then runs the installer
# offline against (a) the clean files, (b) a zip with one flipped byte, (c) a .sig with one flipped
# byte. (b) and (c) must exit non-zero and leave no binary behind; (a) must install a working binary.
# Needs network on the first run; fails (does not skip) when the artifacts cannot be fetched.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
version="$(tr -d '[:space:]' <.terraform-version)"
case "$(uname -s)" in Linux) os=linux ;; Darwin) os=darwin ;; *) echo "FAIL: unsupported OS" >&2; exit 1 ;; esac
case "$(uname -m)" in x86_64 | amd64) arch=amd64 ;; aarch64 | arm64) arch=arm64 ;; *) echo "FAIL: unsupported arch" >&2; exit 1 ;; esac
zip="terraform_${version}_${os}_${arch}.zip"
sums="terraform_${version}_SHA256SUMS"
sig="${sums}.sig"

cache="$root/tests/.cache/$version"
mkdir -p "$cache"
for f in "$zip" "$sums" "$sig"; do
  if [ ! -s "$cache/$f" ]; then
    curl -fsSL --retry 3 -o "$cache/$f.part" "https://releases.hashicorp.com/terraform/$version/$f" \
      || { rm -f "$cache/$f.part"; echo "FAIL: cannot download $f (network required to build the fixture cache)" >&2; exit 1; }
    mv "$cache/$f.part" "$cache/$f"
  fi
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# flip_byte FILE OFFSET: XOR one byte with 0xFF, in place.
flip_byte() {
  local b
  b="$(dd if="$1" bs=1 skip="$2" count=1 2>/dev/null | od -An -tu1 | tr -d ' ')"
  printf "$(printf '\\%03o' $((b ^ 255)))" | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}

fixture() { # fixture NAME -> fresh copy of the clean artifacts in $tmp/NAME
  mkdir -p "$tmp/$1"
  cp "$cache/$zip" "$cache/$sums" "$cache/$sig" "$tmp/$1/"
}

# (a) clean run installs and the binary reports the pinned version.
fixture clean
out="$(bash scripts/install-terraform.sh --from-dir "$tmp/clean" --dest "$tmp/clean-bin")" \
  || { echo "FAIL: clean install exited non-zero" >&2; exit 1; }
echo "$out" | grep -q "verified sha256" || { echo "FAIL: clean install did not print the verified sha256" >&2; exit 1; }
# Capture first: piping into head/grep -q can SIGPIPE terraform and trip pipefail.
tf_version_out="$(CHECKPOINT_DISABLE=1 "$tmp/clean-bin/terraform" version)"
[[ "$tf_version_out" == "Terraform v$version"* ]] \
  || { echo "FAIL: installed binary does not report v$version" >&2; exit 1; }
echo "OK: clean run installed terraform v$version"

# (b) Bad checksum rejected.
fixture badzip
flip_byte "$tmp/badzip/$zip" 1000
if bash scripts/install-terraform.sh --from-dir "$tmp/badzip" --dest "$tmp/badzip-bin" >"$tmp/badzip.log" 2>&1; then
  echo "FAIL: corrupted zip was accepted" >&2; exit 1
fi
[ ! -e "$tmp/badzip-bin/terraform" ] || { echo "FAIL: binary installed despite corrupted zip" >&2; exit 1; }
grep -q "SHA-256" "$tmp/badzip.log" || { echo "FAIL: corrupted zip rejected for the wrong reason:" >&2; cat "$tmp/badzip.log" >&2; exit 1; }
echo "OK: bad checksum rejected, nothing installed"

# (c) Bad signature rejected.
fixture badsig
flip_byte "$tmp/badsig/$sig" 100
if bash scripts/install-terraform.sh --from-dir "$tmp/badsig" --dest "$tmp/badsig-bin" >"$tmp/badsig.log" 2>&1; then
  echo "FAIL: corrupted signature was accepted" >&2; exit 1
fi
[ ! -e "$tmp/badsig-bin/terraform" ] || { echo "FAIL: binary installed despite corrupted signature" >&2; exit 1; }
grep -q "signature" "$tmp/badsig.log" || { echo "FAIL: corrupted signature rejected for the wrong reason:" >&2; cat "$tmp/badsig.log" >&2; exit 1; }
echo "OK: bad signature rejected, nothing installed"
