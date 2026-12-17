output "bucket_name" {
  description = "Name of the Terraform state bucket."
  value       = aws_s3_bucket.state.id
}

output "kms_key_arn" {
  description = "ARN of the KMS key that encrypts the state bucket."
  value       = aws_kms_key.state.arn
}

output "kms_alias" {
  description = "Alias of the state KMS key (used as kms_key_id in backend configs)."
  value       = aws_kms_alias.state.name
}

output "plan_role_arns" {
  description = "Stack => ARN of its read-only plan role."
  value       = { for s, r in aws_iam_role.plan : s => r.arn }
}

output "apply_role_arns" {
  description = "Stack => ARN of its apply role."
  value       = { for s, r in aws_iam_role.apply : s => r.arn }
}

output "break_glass_role_arn" {
  description = "ARN of the break-glass role."
  value       = aws_iam_role.break_glass.arn
}
