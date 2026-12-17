variable "stack" {
  description = "Stack whose resources are looked up: network or app."
  type        = string

  validation {
    condition     = contains(["network", "app"], var.stack)
    error_message = "stack must be network or app."
  }
}

variable "env" {
  description = "Environment name, matched against the migration-demo:env tag (dev, pbtest, ...)."
  type        = string
}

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
