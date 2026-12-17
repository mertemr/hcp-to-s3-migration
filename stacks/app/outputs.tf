output "bucket_name" {
  value = aws_s3_bucket.artifacts.id
}

output "parameter_names" {
  description = "SSM parameter names: config entries keyed by name, plus vpc_id and api_token."
  value = merge(
    { for k, p in aws_ssm_parameter.config : k => p.name },
    { vpc_id = aws_ssm_parameter.vpc_id.name, api_token = aws_ssm_parameter.api_token.name },
  )
}

output "role_arn" {
  value = aws_iam_role.task.arn
}

output "consumed_vpc_id" {
  description = "VPC ID read from the network stack's remote state."
  value       = data.terraform_remote_state.network.outputs.vpc_id
}
