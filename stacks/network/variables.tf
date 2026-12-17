variable "region" {
  description = "AWS region."
  type        = string
  default     = "eu-central-1"
}

variable "environment" {
  description = "Environment name (dev, prod). Used in tags."
  type        = string
}

variable "aws_endpoint" {
  description = "Floci emulator endpoint. Null means real AWS."
  type        = string
  default     = null
}

variable "vpc_cidr" {
  description = "CIDR block of the VPC. Subnets are carved out of it."
  type        = string
  default     = "10.42.0.0/16"
}
