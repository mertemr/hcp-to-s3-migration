# Spec Delta

## Purpose

Defines the self-owned S3 backend that replaces HCP Terraform state storage: how state is laid out,
locked, encrypted and who may read, write or delete it.

## ADDED Requirements

### Requirement: Native S3 state locking
Every stack MUST use the `s3` backend with `use_lockfile = true` and no DynamoDB table, so that a
second concurrent operation on the same state key fails to acquire the lock.

#### Scenario: Concurrent apply is blocked
- **WHEN** one `terraform apply` holds the lock on `network/dev/terraform.tfstate` and a second apply starts on the same key
- **THEN** the second apply fails with a state lock error and the state object is unchanged

### Requirement: State key layout
State objects SHALL be stored at `<stack>/<env>/terraform.tfstate`, with bucket, key and region given
by partial configuration in `envs/<env>.s3.tfbackend` and not hard-coded in the stack.

#### Scenario: Stack initialises from env file
- **WHEN** `terraform init -backend-config=envs/dev.s3.tfbackend` runs in `stacks/app`
- **THEN** the state is read from and written to `app/dev/terraform.tfstate`

### Requirement: Encrypted, versioned, private bucket
The state bucket MUST have versioning enabled, SSE-KMS default encryption with a customer-managed key,
and all four public access block settings enabled.

#### Scenario: Bucket configuration check
- **WHEN** the bootstrap stack has been applied and its bucket configuration is read back
- **THEN** versioning is `Enabled`, default encryption is `aws:kms` with the bootstrap KMS key, and every public access block flag is true

### Requirement: Bucket policy rejects insecure writes
The bucket policy MUST deny any request not made over TLS and any `PutObject` that does not request
SSE-KMS encryption.

#### Scenario: Unencrypted PUT rejected
- **WHEN** a principal with write access puts an object without the `aws:kms` server-side encryption header
- **THEN** the request is denied

#### Scenario: Non-TLS request rejected
- **WHEN** a request reaches the bucket with `aws:SecureTransport` false
- **THEN** the request is denied

### Requirement: Least-privilege state roles
Each stack MUST have its own plan role that only reads its own state and the remote states it consumes,
and writes nothing, including `.tflock` objects; each stack's apply role MUST read and write state only
under its own stack prefix.

#### Scenario: Plan role cannot write state
- **WHEN** the `network` plan role attempts to put `network/dev/terraform.tfstate`
- **THEN** the request fails with AccessDenied

#### Scenario: Plan role cannot touch locks
- **WHEN** the `network` plan role attempts to put or delete `network/dev/terraform.tfstate.tflock`
- **THEN** both requests fail with AccessDenied

#### Scenario: Plan role confined to its stack
- **WHEN** the `network` plan role attempts to read `app/dev/terraform.tfstate`
- **THEN** the request fails with AccessDenied

#### Scenario: Apply role confined to its prefix
- **WHEN** the `app` apply role attempts to put `network/dev/terraform.tfstate`
- **THEN** the request fails with AccessDenied

### Requirement: Per-stack CI trust
When GitHub OIDC trust is enabled, each stack's apply role MUST trust only the GitHub environment
`<stack>-apply` of the configured repository, and plan roles MUST trust only pull-request tokens of that repository.

#### Scenario: Other stack's environment rejected
- **WHEN** the rendered trust policy of the `app` apply role is inspected
- **THEN** its only accepted `sub` is `repo:<repo>:environment:app-apply`

### Requirement: Segregated break-glass role
The break-glass role MUST trust only its own configured principals (never the account root by default,
never GitHub), MUST require MFA when enabled, and MUST NOT be allowed to delete the bucket or schedule
deletion of, or change the policy of, the state KMS key.

#### Scenario: Break-glass cannot destroy the key
- **WHEN** the break-glass role calls `kms:ScheduleKeyDeletion` on the state key
- **THEN** the request fails with AccessDenied

#### Scenario: MFA required
- **WHEN** MFA is enabled for break-glass and its rendered trust policy is inspected
- **THEN** it requires `aws:MultiFactorAuthPresent` true

### Requirement: State deletion reserved for break-glass
Deleting a state object version MUST be denied to every principal except a designated break-glass role.

#### Scenario: Apply role cannot delete state
- **WHEN** the apply role calls `DeleteObject` on a `terraform.tfstate` key
- **THEN** the request is denied and the object remains
