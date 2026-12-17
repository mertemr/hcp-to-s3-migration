# Path B test environment (tests/60_path_b.sh). Own CIDR, distinct from dev (10.42.0.0/16), hcpsim (10.43.0.0/16) and rbtest (10.44.0.0/16).
environment  = "pbtest"
region       = "eu-central-1"
aws_endpoint = "http://127.0.0.1:4576"
vpc_cidr     = "10.45.0.0/16"
