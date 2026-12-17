locals {
  # AZ suffix -> subnet CIDR. A map (not a list) so each subnet has a stable address,
  # aws_subnet.private["a"], which a later for_each import can target.
  subnets = {
    a = cidrsubnet(var.vpc_cidr, 8, 1)
    b = cidrsubnet(var.vpc_cidr, 8, 2)
  }
}

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "hcps3-${var.environment}" }
}

resource "aws_subnet" "private" {
  for_each = local.subnets

  vpc_id            = aws_vpc.main.id
  cidr_block        = each.value
  availability_zone = "${var.region}${each.key}"

  tags = { Name = "hcps3-${var.environment}-${each.key}" }
}

# No ingress rules. Egress is limited to the VPC itself; nothing is open to 0.0.0.0/0.
resource "aws_security_group" "internal" {
  name        = "hcps3-${var.environment}-internal"
  description = "Internal traffic only"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "hcps3-${var.environment}-internal" }
}

resource "aws_vpc_security_group_egress_rule" "vpc_only" {
  security_group_id = aws_security_group.internal.id
  description       = "Egress to the VPC only"
  ip_protocol       = "-1"
  cidr_ipv4         = var.vpc_cidr
}
