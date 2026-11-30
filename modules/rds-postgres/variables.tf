variable "name" {
  description = "Instance identifier, e.g. \"conflow-staging\"."
  type        = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  description = "Private subnets, at least 2 AZs, for the DB subnet group."
  type        = list(string)
}

variable "allowed_security_group_ids" {
  description = "Security groups allowed to reach Postgres on 5432 — RDS Proxy's own security group, not the API's/worker's directly (they talk to the proxy, not the instance). Keyed by a static name so for_each keys are known at plan time."
  type        = map(string)
}

variable "instance_class" {
  description = "Provisioned instance size, e.g. \"db.t4g.micro\". No scale-to-zero on plain RDS — see aws-architecture.md for why Aurora Serverless v2's deciding advantage went away once RDS Proxy entered the picture."
  type        = string
  default     = "db.t4g.micro"
}

variable "allocated_storage" {
  description = "Initial gp3 storage, in GiB."
  type        = number
  default     = 20
}

variable "max_allocated_storage" {
  description = "Upper limit for storage autoscaling, in GiB. RDS automatically scales storage up when free space drops below 10%; it never scales back down. Once this ceiling is reached, scaling stops and the free-storage alarm fires, requiring a human to approve a higher limit. Set equal to allocated_storage to disable autoscaling."
  type        = number
  default     = 50
}

variable "engine_version" {
  description = "RDS PostgreSQL engine version. 18.4 confirmed as RDS's latest supported PostgreSQL minor as of 2026-10 — pgvector 0.8.1 is supported from 18.1 onward. Verify no newer minor exists before applying if this plan sits unused for a while."
  type        = string
  default     = "18.4"
}

variable "username" {
  type    = string
  default = "conflow"
}

variable "deletion_protection" {
  description = "Blocks accidental `tofu destroy`/console deletion. Should be true for production."
  type        = bool
  default     = true
}

variable "skip_final_snapshot" {
  description = "true skips the final snapshot on destroy (faster teardown — fine for staging). Should be false for production."
  type        = bool
  default     = false
}

variable "apply_immediately" {
  description = "false queues changes for the next maintenance window instead of applying them right away."
  type        = bool
  default     = false
}
