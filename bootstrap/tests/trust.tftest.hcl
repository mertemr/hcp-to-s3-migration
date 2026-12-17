# Rendered trust policies with GitHub OIDC and MFA enabled. Plan only: nothing is created.
# Run through tests/36_trust_policies.sh (needs Floci for the provider's account lookup).

variables {
  bucket_name                = "hcps3-trust-test"
  aws_endpoint               = "http://127.0.0.1:4576"
  github_repository          = "example/repo"
  github_oidc_provider_arn   = "arn:aws:iam::000000000000:oidc-provider/token.actions.githubusercontent.com"
  break_glass_principal_arns = ["arn:aws:iam::000000000000:role/oncall"]
  break_glass_require_mfa    = true
}

run "trust_policies" {
  command = plan

  # Apply role: the only accepted sub is the stack's own environment, matched exactly.
  assert {
    condition = [
      for c in [
        for s in jsondecode(data.aws_iam_policy_document.trust_apply["app"].json).Statement : s
        if s.Action == "sts:AssumeRoleWithWebIdentity"
      ][0].Condition.StringEquals : c
    ] == ["sts.amazonaws.com", "repo:example/repo:environment:app-apply"]
    error_message = "app apply trust must accept only repo:example/repo:environment:app-apply"
  }

  assert {
    condition = alltrue([
      for st, d in data.aws_iam_policy_document.trust_apply :
      !strcontains(d.json, "StringLike") && !strcontains(d.json, "*") && strcontains(d.json, "environment:${st}-apply")
    ])
    error_message = "apply trust must use StringEquals with the stack's own environment and no wildcard"
  }

  assert {
    condition     = !strcontains(data.aws_iam_policy_document.trust_apply["app"].json, "network-apply")
    error_message = "app apply trust must not mention the network environment"
  }

  # Plan role: pull requests of the repository only.
  assert {
    condition = [
      for s in jsondecode(data.aws_iam_policy_document.trust_plan.json).Statement : s.Condition.StringEquals["token.actions.githubusercontent.com:sub"]
      if s.Action == "sts:AssumeRoleWithWebIdentity"
    ] == ["repo:example/repo:pull_request"]
    error_message = "plan trust must accept only repo:example/repo:pull_request"
  }

  # Break-glass: own principals, never GitHub, MFA required.
  assert {
    condition     = !strcontains(data.aws_iam_policy_document.trust_break_glass.json, "githubusercontent") && !strcontains(data.aws_iam_policy_document.trust_break_glass.json, "WebIdentity")
    error_message = "break-glass trust must not accept GitHub"
  }

  assert {
    condition     = jsondecode(data.aws_iam_policy_document.trust_break_glass.json).Statement[0].Principal.AWS == "arn:aws:iam::000000000000:role/oncall"
    error_message = "break-glass trust must name only break_glass_principal_arns"
  }

  assert {
    condition     = jsondecode(data.aws_iam_policy_document.trust_break_glass.json).Statement[0].Condition.Bool["aws:MultiFactorAuthPresent"] == "true"
    error_message = "break-glass trust must require aws:MultiFactorAuthPresent"
  }
}

run "mfa_optional" {
  command = plan

  variables {
    break_glass_require_mfa = false
  }

  assert {
    condition     = !strcontains(data.aws_iam_policy_document.trust_break_glass.json, "MultiFactorAuthPresent")
    error_message = "MFA condition must be absent when break_glass_require_mfa is false"
  }
}

run "break_glass_needs_principals" {
  command = plan

  variables {
    break_glass_principal_arns = []
  }

  expect_failures = [var.break_glass_principal_arns]
}
