# State rollback test environment (tests/54_state_rollback.sh). Own CIDR, distinct from dev (10.42.0.0/16) and hcpsim (10.43.0.0/16).
environment  = "rbtest"
region       = "eu-central-1"
aws_endpoint = "http://127.0.0.1:4576"
vpc_cidr     = "10.44.0.0/16"
