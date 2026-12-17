# Tasks — hcp-to-s3-migration-demo

**Tier:** critical
**Execution:** subagent
**Verify:** PASS 2026-12-17 (3rd) · make test 88 pass, 0 fail, 3 Floci/AWS-only skips · diff 0 blocker · 0 major · 7 minor fixed (7ee05bc)

## 1. Scaffolding and emulator check

- [x] 1.1 Create repo skeleton per design.md Layout: `.gitignore`, MIT `LICENSE`, `.terraform-version`, `compose.yaml` (Floci pinned by tag and digest), `Makefile` with `up`/`down`/`test`/`lint` targets, README stub; verify `make up` reports Floci healthy and `make down` cleans up → none (scaffolding) · model: haiku
- [x] 1.2 Probe Floci for S3 `If-None-Match` conditional PUT, bucket-policy denial and IAM enforcement on assumed roles; record each result in `docs/emulator-notes.md` and apply the fallback from design.md (MinIO for S3, AWS-only test marking); verify with a probe script whose output is pasted in the notes → Concurrent apply is blocked (feasibility) · model: sonnet

## 2. Supply chain

- [x] 2.1 Write `scripts/install-terraform.sh` (version from `.terraform-version`, SHA256SUMS + GPG check against a pinned fingerprint) and `tests/supply_chain_install.sh` with corrupted-zip and corrupted-signature fixtures; verify both negative tests fail the install and a clean run installs → Bad checksum rejected, Bad signature rejected · model: sonnet
- [x] 2.2 Add `make lock` (five-platform `terraform providers lock` per root module) and `scripts/check-lockfiles.sh`; verify the check passes on generated lock files and fails when one platform is removed → Lock file covers all platforms · model: haiku
- [x] 2.3 Add `make mirror` and the filesystem-mirror CLI config; test init with registry blocked; document in `docs/migration-guide.md#provider-mirror`; verify the offline test passes → Init from mirror offline · model: sonnet

## 3. Bootstrap backend

- [x] 3.1 Build `bootstrap/`: KMS key, versioned bucket, SSE-KMS default, full public access block, local-then-S3 self-migration via `make bootstrap`; test reads the config back → Bucket configuration check · model: sonnet
- [x] 3.2 Add the bucket policy (deny non-TLS, deny PUT without `aws:kms`, deny `DeleteObject` on `*/terraform.tfstate` except break-glass role); tests for each denial → Unencrypted PUT rejected, Non-TLS request rejected, Apply role cannot delete state · model: sonnet
- [x] 3.3 Add plan, per-stack apply and break-glass IAM roles (plan: read state, put/delete `*.tflock` only; apply: read/write its own prefix); tests assume each role via STS → Plan role cannot write state, Apply role confined to its prefix · model: sonnet

- [x] 3.4 Tighten roles per the 2026-12-17 security review: per-stack plan roles (own state + remote-state reads, no lock writes), per-stack apply trust on GitHub environment `<stack>-apply`, break-glass with its own principals, optional MFA (off in local tfvars), no key deletion/key policy/bucket deletion; update tests 32/34 → Plan role cannot write state, Plan role cannot touch locks, Plan role confined to its stack, Other stack's environment rejected, Break-glass cannot destroy the key, MFA required · model: sonnet

## 4. Example stacks

- [x] 4.1 Build `stacks/network` and `envs/{local,aws}/<env>.s3.tfbackend` with `use_lockfile = true`, resources tagged `migration-demo:stack`/`migration-demo:env`; test that state lands at `network/dev/terraform.tfstate` → Stack initialises from env file · model: sonnet
- [x] 4.2 Build `stacks/app` (S3 bucket, SSM parameters including a `for_each` set, IAM role) reading network outputs via `terraform_remote_state`; test two concurrent applies, the second failing on the lock → Concurrent apply is blocked · model: sonnet

## 5. Path A — copy state out of HCP

- [x] 5.1 Write `scripts/simulate-hcp.sh` and `scripts/path-a.sh` (lineage check, `init -reconfigure`, `state push` without `-force`, `plan -refresh-only` drift stop, final `plan -detailed-exitcode`) and `make path-a`; tests for clean run, lineage mismatch and an out-of-band SSM change → Clean migration of a simulated workspace, Lineage mismatch aborts, Out-of-band change detected · model: opus
- [x] 5.2 Write `scripts/path-a-hcp.sh` (TFE API current-state-version download into `path-a.sh`, read-only against HCP, refuses without token/org/workspace); test the no-token refusal makes no network call → No token · model: sonnet
- [x] 5.3 Write `scripts/state-rollback.sh` and `make state-rollback` restoring the previous S3 object version; test after a deliberately bad push → Restore previous version · model: sonnet

## 6. Path B — rebuild state by import

- [x] 6.1 Build `recovery/discover`, `recovery/{network,app}/imports.tf` (including one `for_each` import) and `scripts/path-b.sh`/`make path-b`; tests delete state, recover, then run again → Lost state recovered, Import is idempotent · model: opus
- [x] 6.2 Build `examples/generate-config` (SSM parameter with an import block only) and its make target; test that `generated.tf` is written and the follow-up plan is clean → Generate and adopt · model: sonnet

- [x] 6.3 Write `scripts/audit-state-keys.sh` + `make audit` (backend keys found in code via `key` in backend blocks and `scripts/tf.sh` convention vs `list-objects-v2 *.tfstate`); tests with a declared-but-missing key and an orphan object on Floci → Unapplied root found, Orphaned state found, Clean migration · model: sonnet

## 7. CI and dependency updates

- [x] 7.1 Write `.github/workflows/ci.yml`: install via `install-terraform.sh`, `fmt -check`, `validate`, tflint, `init -lockfile=readonly`, lock-file `git diff --exit-code`, `scripts/check-action-pins.sh`, e2e `make test` with Floci service; tests feed a tampered lock file and an unpinned action → Tampered hash fails init, Lock file not rewritten in CI, Unpinned action detected · model: sonnet
- [x] 7.2 Write `examples/github-actions/deploy.yml` (OIDC, per-stack plan role with `-lock=false` on PRs, per-stack apply role in environment `<stack>-apply` on main, actions SHA-pinned) and `renovate.json` (terraform, provider and action updates, no automerge, approval required); verify with a grep test for static keys and a Renovate config validation run → No static credentials, Plan uses the read-only role, Apply bound to its environment, Provider bump not automerged · model: sonnet

## 8. Documentation

- [x] 8.1 Write `docs/migration-guide.md`: Path A/B walkthroughs, HCP concept mapping table (workspace, variables, sensitive variables → SSM/Secrets Manager, variable sets, run triggers, remote runs, state versions), return-to-HCP section; verify every command block matches a make target or script that the tests run → Sensitive variable has a home, Reverse path documented · model: sonnet
- [x] 8.2 Write `docs/post-incident.md`: token revocation, `TF_TOKEN_*` removal, credential rotation labelled as this guide's precaution, audit-log export before 2026-12-28, auto-apply decision, defanged IOC list from HCSEC-2026-64 and Athena CloudTrail queries; verify each IOC against the bulletin → Precaution labelled, Query covers every IOC · model: sonnet
- [x] 8.3 Write the README: incident section citing HCSEC-2026-64 with dates "as of 2026-12-15", quickstart, repo map, security section summary, untested-against-real-HCP note; verify by running the quickstart verbatim on a fresh clone → Every incident claim is sourced, Fresh clone · model: sonnet

- [x] 8.4 Write `docs/common-pitfalls.md` (generic choices and pitfalls with why/detect/fix) and `scripts/check-private-identifiers.sh` reading a gitignored `.private-denylist`; verify the check fails on a planted term and passes on the repo → No private identifiers, Gap has a remedy · model: sonnet

## 9. Publish

- [ ] 9.1 After `/craft:prove` passes: create the public GitHub repository `hcp-to-s3-migration` with `gh` under the identity `craft:ship` selects, push `main`, confirm CI runs green on GitHub → none (publication step, approved by the user on 2026-12-17) · model: haiku

## Workflow follow-up

- Run `/craft:prove` (tier critical: scenarios plus an independent diff read) before 9.1.
- Archive the change after prove passes.

## Convergence

- [x] C.1 Stack roles cannot plan/apply infrastructure on real AWS (state-only permissions; no doc step) → No static credentials / Apply bound to its environment · model: sonnet
- [x] C.2 No `envs/aws/<stack>.<env>.tfvars` examples; `environment` required and `state_bucket` defaults to the local bucket name (global S3 names) → Stack initialises from env file · model: sonnet
- [x] C.3 Rollback needs `s3:GetObjectVersion`/`s3:ListBucketVersions` the apply role lacks; guide claims apply role suffices → Restore previous version · model: sonnet
- [x] C.4 Default bucket-admin ARN drops the role path (SSO roles) and the policy may land before versioning/encryption → Bucket configuration check · model: sonnet
- [x] C.5 `bootstrap.sh aws` after a local run can `-force-copy` the emulator state onto real state, then auto-approves → Bucket configuration check · model: sonnet
- [x] C.6 Apply gating overstated: no deployment-branch restriction / prevent-self-review in the guide; reviewers approve before a plan exists → Apply bound to its environment · model: sonnet
- [x] C.7 `bootstrap.sh` shares `bootstrap/terraform.tfstate` across targets: a failed real-AWS first apply followed by a local bootstrap can migrate/delete the real state → Bucket configuration check · model: sonnet
- [x] C.8 `examples/iam/app-apply.json` cannot manage a pre-existing task role without a boundary (denies PutRolePermissionsBoundary; boundary condition fails on unbounded roles) → Apply bound to its environment · model: sonnet
- [x] C.9 `DenyForeignState` is a prefix denylist; a stack outside `var.stacks`, a changed bootstrap key or a root-level state stays readable; test 34 never exercises the deny with a broad policy attached → Plan role confined to its stack · model: sonnet
- [x] C.10 Workflow tfvars fallback omits `permissions_boundary_arn`, so app CreateRole fails under `app-apply.json` → Apply bound to its environment · model: haiku
