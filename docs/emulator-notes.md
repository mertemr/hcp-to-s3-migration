# Emulator notes

What the Floci emulator (pinned in `compose.yaml`, IAM enforcement switched on with
`FLOCI_SERVICES_IAM_ENFORCEMENT_ENABLED=true`) does and does not do, measured by
`scripts/probe-emulator.sh` (`make probe`). Tests for behaviour Floci lacks are AWS-only: they are
skipped locally with a visible `SKIP` message and listed in the migration guide.

## What each probe checks

| # | Probe | How |
|---|-------|-----|
| 1 | S3 conditional PUT | `put-object --if-none-match '*'` twice on one key; the second must fail with `PreconditionFailed` (412). |
| 2 | Native Terraform lock, end to end | Throwaway root module with `backend "s3"` (`use_lockfile = true`) on key `network/dev/terraform.tfstate`. One apply holds the lock (a `local-exec` sleep of 15 s); a second apply with `-lock-timeout=0s` must fail with `Error acquiring the state lock`, and the state object's ETag must be the same before and after it. |
| 3a | Bucket policy, SSE | Policy denies `s3:PutObject` when `s3:x-amz-server-side-encryption` is not `aws:kms` (`StringNotEquals`). `PutObject` without SSE as an assumed role (identity policy allows `s3:*`) must be `AccessDenied`; a put with `aws:kms` is the control and must be allowed. |
| 3b | Bucket policy, TLS | Separate bucket, policy denies `s3:*` when `aws:SecureTransport` is `false`. A put as an assumed role over the plain-http endpoint must be `AccessDenied`. |
| 4 | IAM on an assumed role | Role (trust: account root) with an inline policy allowing only `s3:GetObject` on `bucket/*`; after `sts assume-role`, `PutObject` must be `AccessDenied` and `GetObject` allowed. |
| 5 | Prefix-scoped allow | Role allowing `s3:PutObject` only on `bucket/app/*`; `PutObject app/x` allowed, `PutObject network/x` must be `AccessDenied`. |

Each run creates its own bucket(s) and roles with a unique suffix and removes them on exit.

## Results

| Probe | Result | Consequence |
|-------|--------|-------------|
| 1 S3 conditional PUT | PASS | None. S3 stays on Floci; no MinIO service is added. |
| 2 Native S3 lock | PASS | None. "Concurrent apply is blocked" runs locally (`tests/10_state_lock.sh`). |
| 3a Deny PutObject without SSE-KMS | PASS | "Unencrypted PUT rejected" runs locally. |
| 3b Deny when `aws:SecureTransport` is false | FAIL | Floci does not evaluate `aws:SecureTransport`: a request over plain http passes a policy that denies it. "Non-TLS request rejected" is AWS-only. Locally the test checks only that the bucket policy document contains the `aws:SecureTransport` deny statement (see below). |
| 4 IAM on an assumed role | PASS | Plan/apply/break-glass role tests run locally. |
| 5 Prefix-scoped allow | PASS | "Apply role confined to its prefix" and the other prefix-based role scenarios run locally. |

## Decision

Probes 1 and 2 pass, so the MinIO fallback from `design.md` is not used. Probes 3a, 4 and 5 pass, so
no IAM or SSE test is AWS-only. Only probe 3b fails:

- AWS-only: scenario "Non-TLS request rejected" (state-backend spec), the part that sends a request
  with `aws:SecureTransport` false and expects a denial. Locally the matching test asserts that the
  policy statement is present and correctly shaped, and prints a `SKIP` line for the behavioural
  check. The migration guide lists it as verified on AWS only.

Observed Floci details worth knowing:

- A bucket policy `Deny` is evaluated for assumed-role requests (probe 3a), and it matters that the
  role's own identity policy allows the action, so the denial comes from the bucket policy.
- A put with `--server-side-encryption aws:kms` and no key id is accepted.
- The lock object is `<key>.tflock` in the same bucket; the lock conflict surfaces as
  `PreconditionFailed` (412) from the conditional PUT, which Terraform reports as
  `Error acquiring the state lock`.

## Bucket policy conditions probed for the hardening

Measured by hand against Floci 2.6.0 while adding the bucket-admin, KMS-pin and break-glass-pin statements:

| Condition key | Floci | Consequence |
|---------------|-------|-------------|
| `aws:PrincipalArn` (assumed role) | Evaluated; matches the role ARN, not the session ARN | `DenyBucketAdmin` runs locally. |
| `aws:userid` (assumed role) | Evaluated correctly (`<RoleId>:<session>`, `StringNotLike`) | The break-glass exception is pinned to the role's unique id locally too. |
| `s3:x-amz-server-side-encryption-aws-kms-key-id` | Evaluated; sees the value the client sent (key id, key ARN, alias ARN or bare `alias/...`, no normalisation) | "Another KMS key is denied" runs locally. |
| `StringNotEqualsIfExists` on that key | NOT honoured: a PUT without the key id header is denied like a mismatch | AWS-only: "a PUT without the header falls back to the bucket default key". `tests/32_bucket_policy.sh` asserts the statement is in the applied policy and prints a `SKIP (Floci)` line. |
| `s3:PutBucket*`, `s3:Put*Configuration`, `s3:DeleteBucket*` in a bucket policy `Deny` | Wildcard actions are evaluated (put-bucket-encryption, -ownership-controls, -acl, -logging, -replication denied by pattern) | Pattern denies are tested behaviourally; no SKIP. |
| `aws:SecureTransport` | Not evaluated | See above. |
| `s3:prefix` on `s3:ListBucketVersions` (identity policy) | NOT evaluated: an allow conditioned on `s3:prefix` never matches, even for the right prefix (the same condition on `s3:ListBucket` works) | AWS-only: "the apply role lists its own stack's versions". `tests/54_state_rollback.sh` asserts the statement and prints a `SKIP (Floci)` line; the versioned get and copy run locally. |

Also AWS-only: on AWS the caller of `make bootstrap` may be an assumed role; the default for
`bucket_admin_principal_arns` looks up the caller's role by name (`data "aws_iam_role"`) to get its ARN
with the path, which the `sts` session ARN drops (SSO roles). Floci's caller is the account root, so
only that branch runs against Floci; `bootstrap/tests/admin.tftest.hcl` covers the assumed-role branch
with overridden data sources.

## Probe output

Run with `make probe` against Floci 2.6.0 (container `hcps3-floci`, `127.0.0.1:4576`):

```text
Emulator: http://127.0.0.1:4576 (account 000000000000), suffix <suffix>
PASS  1 S3 conditional PUT (If-None-Match): second put failed with PreconditionFailed (412)
      state ETag before second apply: "5cec1fc4a1980df35c1442353e7fa212"
      state ETag after second apply:  "5cec1fc4a1980df35c1442353e7fa212"
      second apply exit code: 1
      | 
      | Error: Error acquiring the state lock
      | 
      | Error message: operation error S3: PutObject, https response error
      | StatusCode: 412, RequestID: <uuid>, HostID:
      | <uuid>, api error PreconditionFailed: At least
      | one of the pre-conditions you specified did not hold
      | Lock Info:
      |   ID:        <uuid>
      |   Path:      probe-<suffix>/network/dev/terraform.tfstate
      |   Operation: OperationTypeApply
      |   Who:       user@host
      |   Version:   1.15.9
      |   Created:   <time>
PASS  2 Terraform native S3 lock (use_lockfile): second apply failed with 'Error acquiring the state lock'; state ETag unchanged
PASS  3a Bucket policy: deny PutObject without SSE-KMS: put without SSE denied (AccessDenied)
      control: put with --server-side-encryption aws:kms is allowed
FAIL  3b Bucket policy: deny when aws:SecureTransport is false: put over plain http succeeded: Floci does not evaluate aws:SecureTransport (endpoint is http://127.0.0.1:4576)
      PutObject as read-only role: AccessDenied
      GetObject as read-only role: allowed
PASS  4 IAM enforcement on an assumed role (read-only role): PutObject denied, GetObject allowed
      PutObject app/x: allowed
      PutObject network/x: AccessDenied
PASS  5 Prefix-scoped allow (PutObject only on app/*): app/x allowed, network/x denied (AccessDenied)

Summary
  PASS 1 S3 conditional PUT (If-None-Match)
  PASS 2 Terraform native S3 lock (use_lockfile)
  PASS 3a Bucket policy: deny PutObject without SSE-KMS
  FAIL 3b Bucket policy: deny when aws:SecureTransport is false
  PASS 4 IAM enforcement on an assumed role (read-only role)
  PASS 5 Prefix-scoped allow (PutObject only on app/*)
```
