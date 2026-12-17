#!/usr/bin/env bash
# state-backend: "Concurrent apply is blocked".
# Runs the lock probe: one terraform apply holds the lock on network/dev/terraform.tfstate in a
# throwaway bucket, a second apply on the same key must fail with a state lock error and leave the
# state object (ETag) unchanged. Exits non-zero if it does not.
set -euo pipefail
cd "$(dirname "$0")/.."
export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"

if ! curl -s -o /dev/null --max-time 5 "$AWS_ENDPOINT_URL"; then
  echo "FAIL: Floci is not reachable at $AWS_ENDPOINT_URL; run 'make up' first" >&2
  exit 1
fi

if bash scripts/probe-emulator.sh lock; then
  echo "OK: concurrent apply is blocked by the native S3 lock"
else
  echo "FAIL: the second apply was not blocked by the state lock" >&2
  exit 1
fi
