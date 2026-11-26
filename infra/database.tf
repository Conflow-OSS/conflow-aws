module "rds_postgres" {
  source = "../modules/rds-postgres"

  name       = var.name
  vpc_id     = module.network.vpc_id
  subnet_ids = module.network.private_subnet_ids

  # Only the proxy talks to the instance directly — the API and worker
  # connect through it. See modules/rds-proxy's security group.
  allowed_security_group_ids = [module.rds_proxy.security_group_id]

  instance_class        = var.rds_instance_class
  allocated_storage     = var.rds_allocated_storage
  max_allocated_storage = var.rds_max_allocated_storage
  deletion_protection   = var.rds_deletion_protection
  skip_final_snapshot   = var.rds_skip_final_snapshot
}

module "rds_alerting" {
  source = "../modules/alerting"

  name = "${var.name}-rds-health"

  alarms = [
    {
      name                = "${var.name}-rds-cpu"
      alarm_description   = "RDS CPU utilisation is high. Action: check slow queries in Performance Insights; if sustained, scale up the instance class (rds_instance_class in tfvars)."
      namespace           = "AWS/RDS"
      metric_name         = "CPUUtilization"
      dimensions          = { DBInstanceIdentifier = module.rds_postgres.identifier }
      threshold           = 80
      comparison_operator = "GreaterThanThreshold"
    },
    {
      name                = "${var.name}-rds-freeable-memory"
      alarm_description   = "RDS freeable memory is low. Action: check for connection count growth or memory-heavy queries in Performance Insights; if sustained, scale up the instance class (rds_instance_class in tfvars)."
      namespace           = "AWS/RDS"
      metric_name         = "FreeableMemory"
      dimensions          = { DBInstanceIdentifier = module.rds_postgres.identifier }
      threshold           = 128000000
      comparison_operator = "LessThanThreshold"
      statistic           = "Minimum"
    },
    {
      name                = "${var.name}-rds-free-storage"
      alarm_description   = "RDS free storage is low. If storage autoscaling is enabled, it may have reached its ceiling (rds_max_allocated_storage). Action: raise rds_max_allocated_storage in tfvars, or investigate unexpected data growth."
      namespace           = "AWS/RDS"
      metric_name         = "FreeStorageSpace"
      dimensions          = { DBInstanceIdentifier = module.rds_postgres.identifier }
      threshold           = 2000000000
      comparison_operator = "LessThanThreshold"
      statistic           = "Minimum"
    },
    {
      name                = "${var.name}-rds-read-latency"
      alarm_description   = "RDS average read latency is elevated. Action: check for missing indexes or full table scans in Performance Insights; if the workload is legitimate, consider scaling up the instance class or adding read replicas."
      namespace           = "AWS/RDS"
      metric_name         = "ReadLatency"
      dimensions          = { DBInstanceIdentifier = module.rds_postgres.identifier }
      threshold           = 0.02
      comparison_operator = "GreaterThanThreshold"
    },
    {
      name                = "${var.name}-rds-write-latency"
      alarm_description   = "RDS average write latency is elevated. Action: check for lock contention or heavy batch writes in Performance Insights; if storage throughput is the bottleneck, consider provisioned IOPS (io2) or scaling up the instance class."
      namespace           = "AWS/RDS"
      metric_name         = "WriteLatency"
      dimensions          = { DBInstanceIdentifier = module.rds_postgres.identifier }
      threshold           = 0.02
      comparison_operator = "GreaterThanThreshold"
    },
    {
      name                = "${var.name}-rds-connections"
      alarm_description   = "RDS connection count is high. Action: check for connection leaks in the app or RDS Proxy misconfiguration; the proxy should be pooling connections, so a high count here may indicate the proxy itself is under pressure."
      namespace           = "AWS/RDS"
      metric_name         = "DatabaseConnections"
      dimensions          = { DBInstanceIdentifier = module.rds_postgres.identifier }
      threshold           = 80
      comparison_operator = "GreaterThanThreshold"
    },
  ]

  alert_email      = var.alert_email
  slack_channel_id = var.slack_channel_id
  slack_team_id    = var.slack_team_id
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
