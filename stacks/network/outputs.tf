output "vpc_id" {
  value = aws_vpc.main.id
}

output "subnet_ids" {
  description = "Subnet IDs keyed by AZ suffix."
  value       = { for k, s in aws_subnet.private : k => s.id }
}

output "security_group_id" {
  value = aws_security_group.internal.id
}
