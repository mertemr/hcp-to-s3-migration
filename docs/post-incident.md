# Post-incident checklist

What to do after moving off HCP Terraform, or while it is still in use, following HashiCorp's
security bulletin [HCSEC-2026-64](https://discuss.hashicorp.com/t/hcsec-2026-64-security-update-regarding-hashicorp-ci-systems-updated-december-15-2026/78844)
(updated 2026-12-15). Items marked as this guide's precaution go beyond what the bulletin asks.

## What the bulletin says

- 2026-12-05: HashiCorp identified potentially malicious activity in its CI systems.
- 2026-12-09: HashiCorp announced unauthorized access within the HCP Terraform environment and suspended HCP Terraform.
- 2026-12-15: HCP Terraform was fully restored. Auto-apply was turned off on all workspaces, and
  customers must re-enable it at their discretion.
- Audit log retention was extended back to 2026-11-26, until 2026-12-28.
- HashiCorp advised customers to review activity logs for the indicators of compromise below, pin
  dependencies with lock files, use official distribution channels, and temporarily avoid automated
  upgrades of Terraform and providers.
- HashiCorp reported no evidence that published releases or its signing key were compromised.

Read the bulletin itself for anything newer; this page does not repeat more than the above.

### Indicators of compromise

Defanged here so that they cannot be clicked or resolved by accident. Replace `[.]` with `.` when you
search for them.

| Type | Value |
|------|-------|
| IP address | 154.192.25[.]245 |
| IP address | 32.197.127[.]15 |
| IP address | 84.75.40[.]249 |
| Domain | euploading[.]com |
| Domain | app.lhr[.]life |

## Checklist

### 1. Export HCP audit logs before 2026-12-28

Retention was extended only until 2026-12-28, so export the organisation's audit trail before then and
store it somewhere you control (an S3 bucket with versioning, access limited to the security team).
The window that matters starts on 2026-11-26. Export with the HCP Terraform audit trails API or the
UI, whichever your plan offers, and check that the earliest record in the export is on or before 2026-11-26.

### 2. Revoke and reissue tokens

- Revoke and reissue HCP user tokens, team tokens and organization tokens.
- Remove `TF_TOKEN_*` and `TF_API_TOKEN` style values from CI secrets, environment files and developer
  shells.
- Delete `~/.terraform.d/credentials.tfrc.json` on developer machines (`terraform logout` does this
  for the default host).
- Check for the same tokens in other places that call the HCP API: scripts, `tfe` provider
  configurations, third-party integrations.

Once a stack uses the S3 backend, nothing in its pipeline needs an HCP token. A token that is still in use
after the migration is a finding.

### 3. Rotate cloud credentials stored as HCP workspace variables

**HashiCorp did not ask customers to do this; this guide recommends it as a precaution because those
values lived in the affected environment.**

List the workspace variables and variable sets that hold cloud credentials (AWS access keys, service
principal secrets, API keys for other providers, database passwords). Rotate each one at its source,
then update whatever now uses it. Dynamic credentials issued through OIDC need no rotation, but check
which trust relationships point at HCP Terraform and remove those you no longer use. Do the rotation
after the audit log export in item 1, so that the old activity is still attributable.

### 4. Search CloudTrail for the indicators

Search every account that HCP Terraform workspaces could reach, from 2026-11-26 onward. CloudTrail
records the source IP address of each API call, so the IP addresses can be searched directly.

For the table definition, use the CloudTrail table that AWS documents for Athena ("Querying AWS
CloudTrail logs" in the Athena user guide); it creates `cloudtrail_logs` with the column
`sourceipaddress`. Partition projection avoids scanning the whole bucket. In the query, use the
plain values, not the defanged ones.

```sql
SELECT eventtime, eventsource, eventname, useridentity.arn AS principal, sourceipaddress, awsregion
FROM cloudtrail_logs
WHERE sourceipaddress IN ('154.192.25.245', '32.197.127.15', '84.75.40.249')
  AND eventtime >= '2026-11-26T00:00:00Z'
ORDER BY eventtime;
```

An empty result means these addresses did not call the AWS APIs recorded in that trail; it does not
cover accounts or regions without a trail, or S3 data events if you do not log them.

CloudTrail has no DNS data, so the two domains cannot be found there. Search DNS logs instead:
Route 53 Resolver query logs, or VPC DNS logs if you ship them to S3. With Resolver query logs in an
Athena table `resolver_query_logs` (see "Querying Amazon Route 53 Resolver query logs" in the Athena
user guide), the column `query_name` holds the name with a trailing dot:

```sql
SELECT query_timestamp, vpc_id, srcaddr, query_name, query_type, rcode
FROM resolver_query_logs
WHERE (lower(query_name) LIKE '%euploading.com%' OR lower(query_name) LIKE '%app.lhr.life%')
  AND query_timestamp >= '2026-11-26T00:00:00Z'
ORDER BY query_timestamp;
```

If DNS query logging was not on during the window, you cannot rule these domains out; say so in your
notes instead of reporting a clean result. Also search any proxy, firewall or CI runner logs you have.

### 5. Review HCP run history and state versions

For the window 2026-11-26 to 2026-12-15, list runs and state versions for every workspace. Look for
runs nobody on the team started, applies you did not approve, runs from unfamiliar sources, changed
workspace variables, new or changed run tasks and notification targets, and state versions with no
matching run. Compare against your own change records. The audit log from item 1 shows who changed
workspace settings and variables.

### 6. Decide auto-apply deliberately, per workspace

HashiCorp turned auto-apply off on all workspaces and left it to you to turn it back on. For each
workspace that remains in HCP, decide whether to re-enable it, and write the decision down. A stack
that moved to S3 has no auto-apply only if its GitHub environment is set up fully: deployment
branches limited to `main` (the OIDC claim for an environment does not include the branch, so this
is what keeps a pull request job out), required reviewers with self-review prevented. Reviewers
approve the job before its plan exists, so they should read the pull request's plan before merging
(see [CI with GitHub OIDC](migration-guide.md#ci-with-github-oidc)).

### 7. Pin and verify the toolchain

- Provider and Terraform versions are pinned and verified: see the lock files, `make lock` and
  `scripts/check-lockfiles.sh`, and read the lock file diff in every dependency pull request
  ([migration guide](migration-guide.md#provider-mirror)).
- Terraform is installed by `scripts/install-terraform.sh`, which checks the SHA-256 sum and the GPG
  signature of the official release, instead of a third-party action or a package from an unknown mirror.
- Renovate proposes updates only after approval and never merges them
  ([Dependency updates](migration-guide.md#dependency-updates)), which follows the advice to avoid
  automated upgrades for now.

### 8. Remove or archive what HCP managed

If you managed HCP itself with the `tfe` provider (workspaces, teams, variables, tokens), remove or
archive those resources once their workspaces have moved, and delete their state deliberately: run a
destroy against HCP, or `terraform state rm` them with the decision recorded. Deleting the code
alone leaves the HCP objects, and their state, behind. Delete the old workspaces only after a
good state is in S3 and a plan there reports no changes.
