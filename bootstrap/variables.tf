variable "region" {
  description = "AWS region for the state bucket and KMS key."
  type        = string
  default     = "eu-central-1"
}

variable "environment" {
  description = "Environment label used for tags and the KMS alias."
  type        = string
  default     = "local"
}

variable "bucket_name" {
  description = "Globally unique name of the Terraform state bucket."
  type        = string
}

variable "aws_endpoint" {
  description = "Emulator endpoint (for example http://127.0.0.1:4576). Leave null for real AWS."
  type        = string
  default     = null
}

variable "break_glass_role_name" {
  description = "Name of the break-glass IAM role, the only principal allowed to delete state objects. The role itself is created next to the other roles."
  type        = string
  default     = "hcps3-break-glass"
}
