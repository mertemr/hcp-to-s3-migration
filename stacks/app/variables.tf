variable "region" {
  description = "AWS region."
  type        = string
  default     = "eu-central-1"
}

variable "environment" {
  description = "Environment name (dev, prod). Used in names, tags and the network state key."
  type        = string
}

variable "aws_endpoint" {
  description = "Floci emulator endpoint. Null means real AWS."
  type        = string
  default     = null
}

variable "state_bucket" {
  description = "Bucket that holds the network stack's state (read through terraform_remote_state). Required, no default: S3 bucket names are global, so a default would read whatever bucket of that name exists, possibly someone else's."
  type        = string
}

variable "permissions_boundary_arn" {
  description = "Permissions boundary for the task role. Null (default, local) sets none. Set it when the apply role may only create roles under a boundary (docs/migration-guide.md, section IAM writes in an apply role)."
  type        = string
  default     = null
}

variable "demo_slow_apply" {
  description = "TEST HOOK, leave false. When true, adds a terraform_data whose local-exec sleeps 20 s so tests/42_app_stack.sh can hold the state lock while a second apply is attempted. Apply with false again to remove it."
  type        = bool
  default     = false
}
