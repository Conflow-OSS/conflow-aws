variable "name" {
  description = "Proxy identifier, e.g. \"conflow-staging\"."
  type        = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  description = "Private subnets, at least 2 AZs, for the proxy itself."
  type        = list(string)
}

variable "allowed_security_group_ids" {
  description = "Security groups allowed to reach the proxy on 5432 — the API's and worker's task SGs. Keyed by a static name so for_each keys are known at plan time. The underlying RDS instance, in turn, only accepts connections from this proxy's own security group (see modules/rds-postgres), not from these directly."
  type        = map(string)
}

variable "db_instance_identifier" {
  description = "The RDS instance this proxy targets — modules/rds-postgres's identifier output."
  type        = string
}

variable "master_user_secret_arn" {
  description = "The RDS instance's AWS-managed master-password secret ARN — modules/rds-postgres's master_user_secret_arn output. The proxy authenticates to the real DB with it; the app still connects to the proxy using that same username/password, just at the proxy's endpoint instead of the instance's."
  type        = string
}
