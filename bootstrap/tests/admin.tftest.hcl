# Default bucket admin when the bootstrap runs as an assumed role. Plan only: nothing is created.
# The caller and its role are overridden: an SSO permission-set role lives under a path that the
# sts session ARN does not show. Run through tests/36_trust_policies.sh.

variables {
  bucket_name                = "hcps3-admin-test"
  aws_endpoint               = "http://127.0.0.1:4576"
  break_glass_principal_arns = ["arn:aws:iam::000000000000:role/oncall"]
}

override_data {
  target = data.aws_caller_identity.current
  values = {
    account_id = "000000000000"
    arn        = "arn:aws:sts::000000000000:assumed-role/AWSReservedSSO_Admin_0123456789abcdef/someone@example.com"
  }
}

override_data {
  target = data.aws_iam_role.caller
  values = {
    arn = "arn:aws:iam::000000000000:role/aws-reserved/sso.amazonaws.com/eu-central-1/AWSReservedSSO_Admin_0123456789abcdef"
  }
}

run "sso_role_keeps_its_path" {
  command = plan

  assert {
    condition     = tolist(local.bucket_admin_arns) == tolist(["arn:aws:iam::000000000000:role/aws-reserved/sso.amazonaws.com/eu-central-1/AWSReservedSSO_Admin_0123456789abcdef"])
    error_message = "the default bucket admin must be the caller's role ARN including its path"
  }

  assert {
    condition     = length(data.aws_iam_role.caller) == 1
    error_message = "the caller role must be looked up when the caller is an assumed role"
  }
}

run "explicit_admins_win" {
  command = plan

  variables {
    bucket_admin_principal_arns = ["arn:aws:iam::000000000000:role/ci/deployer"]
  }

  assert {
    condition     = tolist(local.bucket_admin_arns) == tolist(["arn:aws:iam::000000000000:role/ci/deployer"]) && length(data.aws_iam_role.caller) == 0
    error_message = "bucket_admin_principal_arns must replace the caller default without a role lookup"
  }
}
