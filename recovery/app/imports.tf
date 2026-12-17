# Path B import blocks for stacks/app. scripts/path-b.sh copies this file into the stack as
# imports_recovery.tf, next to recovery.auto.tfvars.json (the IDs found by recovery/discover), and
# removes both after the imports are applied. Not a root module on its own.
# terraform_data.slow_apply is a test hook with count = 0 and has nothing to import.

variable "recovery_ids" {
  description = "Import IDs from recovery/discover (output ids)."
  type = object({
    bucket              = string
    config_parameters   = map(string) # short name -> parameter name, the keys of aws_ssm_parameter.config
    vpc_id_parameter    = string
    api_token_parameter = string
    role_name           = string
    role_policy_id      = string # "<role name>:<policy name>"
  })
}

import {
  to = aws_s3_bucket.artifacts
  id = var.recovery_ids.bucket
}

import {
  to = aws_s3_bucket_versioning.artifacts
  id = var.recovery_ids.bucket
}

import {
  to = aws_s3_bucket_server_side_encryption_configuration.artifacts
  id = var.recovery_ids.bucket
}

import {
  to = aws_s3_bucket_public_access_block.artifacts
  id = var.recovery_ids.bucket
}

# for_each import: one block imports every config parameter, at aws_ssm_parameter.config["log_level"], ...
import {
  for_each = var.recovery_ids.config_parameters
  to       = aws_ssm_parameter.config[each.key]
  id       = each.value
}

import {
  to = aws_ssm_parameter.vpc_id
  id = var.recovery_ids.vpc_id_parameter
}

import {
  to = aws_ssm_parameter.api_token
  id = var.recovery_ids.api_token_parameter
}

import {
  to = aws_iam_role.task
  id = var.recovery_ids.role_name
}

import {
  to = aws_iam_role_policy.task
  id = var.recovery_ids.role_policy_id
}
