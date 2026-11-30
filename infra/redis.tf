module "redis" {
  source = "../modules/elasticache-redis"

  name       = var.name
  vpc_id     = module.network.vpc_id
  subnet_ids = module.network.private_subnet_ids

  allowed_security_group_ids = {
    api    = module.ecs_service_api.security_group_id
    worker = module.ecs_service_worker.security_group_id
  }

  node_type = var.redis_node_type

  auth_token_wo         = var.redis_auth_token
  auth_token_wo_version = var.external_credentials_version
}

module "redis_alerting" {
  source = "../modules/alerting"

  name = "${var.name}-redis-health"

  alarms = [
    {
      name                = "${var.name}-redis-cpu"
      alarm_description   = "ElastiCache engine CPU is high. Action: check for hot pub/sub channels or unexpected connection growth; if sustained, scale up the node type (redis_node_type in tfvars)."
      namespace           = "AWS/ElastiCache"
      metric_name         = "EngineCPUUtilization"
      dimensions          = { ReplicationGroupId = module.redis.replication_group_id }
      threshold           = 80
      comparison_operator = "GreaterThanThreshold"
    },
    {
      name                = "${var.name}-redis-memory"
      alarm_description   = "ElastiCache memory usage is high. Action: check for unexpected key growth or large pub/sub backlogs; if sustained, scale up the node type (redis_node_type in tfvars)."
      namespace           = "AWS/ElastiCache"
      metric_name         = "DatabaseMemoryUsagePercentage"
      dimensions          = { ReplicationGroupId = module.redis.replication_group_id }
      threshold           = 80
      comparison_operator = "GreaterThanThreshold"
    },
  ]

  alert_email = var.alert_email
}
