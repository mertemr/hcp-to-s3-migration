# Infrastructure permissions of the plan and apply roles. Plan only: nothing is created.
# Run through tests/36_trust_policies.sh (needs Floci for the provider's account lookup).

variables {
  bucket_name                = "hcps3-policies-test"
  aws_endpoint               = "http://127.0.0.1:4576"
  break_glass_principal_arns = ["arn:aws:iam::000000000000:role/oncall"]
}

run "defaults" {
  command = plan

  variables {
    stack_environments = ["dev", "prod"]
  }

  # Plan roles: no managed policy by default, a scoped inline read policy per demo stack.
  assert {
    condition     = length(aws_iam_role_policy_attachment.plan) == 0
    error_message = "plan roles must get no managed policy unless plan_policy_arns names one"
  }

  assert {
    condition = (
      aws_iam_role_policy.plan_infra["network"].role == "hcps3-plan-network" &&
      aws_iam_role_policy.plan_infra["app"].role == "hcps3-plan-app"
    )
    error_message = "each demo plan role must get its infra-read policy"
  }

  assert {
    condition = (
      jsondecode(data.aws_iam_policy_document.plan_infra["network"].json).Statement[0].Action == "ec2:Describe*" &&
      length(jsondecode(data.aws_iam_policy_document.plan_infra["network"].json).Statement) == 1
    )
    error_message = "network plan role must only describe EC2"
  }

  # App: SSM reads and kms:Decrypt scoped to /hcps3-<env>/app/* of the listed environments, decrypt
  # only via SSM and only for those parameters.
  assert {
    condition = alltrue([
      for st in jsondecode(data.aws_iam_policy_document.plan_infra["app"].json).Statement :
      st.Sid != "DecryptParametersViaSsm" || (
        st.Condition.StringEquals["kms:ViaService"] == "ssm.eu-central-1.amazonaws.com" &&
        st.Condition.ArnLike["kms:EncryptionContext:PARAMETER_ARN"] == [
          "arn:aws:ssm:eu-central-1:000000000000:parameter/hcps3-dev/app/*",
          "arn:aws:ssm:eu-central-1:000000000000:parameter/hcps3-prod/app/*",
        ]
      )
    ])
    error_message = "app plan role decrypt must be bound to SSM and the per-env parameter ARNs"
  }

  assert {
    condition     = !strcontains(data.aws_iam_policy_document.plan_infra["app"].json, "hcps3-*")
    error_message = "app plan reads must name each environment, never hcps3-*"
  }

  # Apply roles: nothing by default; infrastructure permissions are granted explicitly.
  assert {
    condition     = length(aws_iam_role_policy_attachment.apply) == 0
    error_message = "apply roles must get no infrastructure policy unless apply_policy_arns names one"
  }
}

run "explicit_policies" {
  command = plan

  variables {
    plan_policy_arns = { network = ["arn:aws:iam::000000000000:policy/net-read"] }
    apply_policy_arns = {
      network = ["arn:aws:iam::000000000000:policy/net-apply"]
      app     = ["arn:aws:iam::000000000000:policy/app-apply", "arn:aws:iam::000000000000:policy/app-extra"]
    }
  }

  assert {
    condition = (
      keys(aws_iam_role_policy_attachment.plan) == ["network|arn:aws:iam::000000000000:policy/net-read"] &&
      aws_iam_role_policy_attachment.plan["network|arn:aws:iam::000000000000:policy/net-read"].role == "hcps3-plan-network"
    )
    error_message = "plan_policy_arns must attach to that stack's plan role only"
  }

  assert {
    condition = (
      length(aws_iam_role_policy_attachment.apply) == 3 &&
      aws_iam_role_policy_attachment.apply["network|arn:aws:iam::000000000000:policy/net-apply"].role == "hcps3-apply-network" &&
      aws_iam_role_policy_attachment.apply["app|arn:aws:iam::000000000000:policy/app-apply"].role == "hcps3-apply-app" &&
      aws_iam_role_policy_attachment.apply["app|arn:aws:iam::000000000000:policy/app-extra"].role == "hcps3-apply-app"
    )
    error_message = "apply_policy_arns must attach each policy to that stack's apply role only"
  }
}

run "unknown_stack_rejected" {
  command = plan

  variables {
    apply_policy_arns = { database = ["arn:aws:iam::000000000000:policy/x"] }
  }

  expect_failures = [var.apply_policy_arns]
}
