module "rds_postgres" {
  source = "../modules/rds-postgres"

  name       = var.name
  vpc_id     = module.network.vpc_id
  subnet_ids = module.network.private_subnet_ids

  # Only the proxy talks to the instance directly — the API and worker
  # connect through it. See modules/rds-proxy's security group.
  allowed_security_group_ids = [module.rds_proxy.security_group_id]

  instance_class      = var.rds_instance_class
  allocated_storage   = var.rds_allocated_storage
  deletion_protection = var.rds_deletion_protection
  skip_final_snapshot = var.rds_skip_final_snapshot
}

module "rds_proxy" {
  source = "../modules/rds-proxy"

  name       = var.name
  vpc_id     = module.network.vpc_id
  subnet_ids = module.network.private_subnet_ids

  allowed_security_group_ids = [
    module.ecs_service_api.security_group_id,
    module.ecs_service_worker.security_group_id,
  ]

  db_instance_identifier = module.rds_postgres.identifier
  master_user_secret_arn = module.rds_postgres.master_user_secret_arn
}
