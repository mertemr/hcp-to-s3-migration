variable "region" {
  description = "AWS region."
  type        = string
  default     = "eu-central-1"
}

variable "aws_endpoint" {
  description = "Floci emulator endpoint. Null means real AWS."
  type        = string
  default     = null
}
