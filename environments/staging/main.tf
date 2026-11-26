module "infra" {
  source = "../../infra"
  providers = {
    aws.us_east_1 = aws.us_east_1
  }

  name               = var.name
  vpc_cidr           = var.vpc_cidr
  az_count           = var.az_count
  single_nat_gateway = var.single_nat_gateway

  domain_name        = var.domain_name
  cloudflare_zone_id = var.cloudflare_zone_id

  server_image    = var.server_image
  webserver_image = var.webserver_image

  bff_container_port = var.bff_container_port
  api_container_port = var.api_container_port

  bff_min_count = var.bff_min_count
  bff_max_count = var.bff_max_count
  bff_cpu       = var.bff_cpu
  bff_memory    = var.bff_memory

  api_min_count = var.api_min_count
  api_max_count = var.api_max_count
  api_cpu       = var.api_cpu
  api_memory    = var.api_memory

  worker_min_count = var.worker_min_count
  worker_max_count = var.worker_max_count
  worker_cpu       = var.worker_cpu
  worker_memory    = var.worker_memory

  rds_instance_class        = var.rds_instance_class
  rds_allocated_storage     = var.rds_allocated_storage
  rds_max_allocated_storage = var.rds_max_allocated_storage
  rds_deletion_protection   = var.rds_deletion_protection
  rds_skip_final_snapshot   = var.rds_skip_final_snapshot

  redis_node_type = var.redis_node_type

  waf_challenge_limit = var.waf_challenge_limit
  waf_block_limit     = var.waf_block_limit

  alert_email      = var.alert_email
  slack_channel_id = var.slack_channel_id
  slack_team_id    = var.slack_team_id

  queue_name = var.queue_name

  app_environment = var.app_environment

  api_token         = var.api_token
  api_token_version = var.api_token_version

  voyage_api_key             = var.voyage_api_key
  imejis_api_key             = var.imejis_api_key
  vertex_service_account_key = var.vertex_service_account_key
  redis_auth_token           = var.redis_auth_token

  external_credentials_version = var.external_credentials_version

  github_username    = var.github_username
  github_pat         = var.github_pat
  github_pat_version = var.github_pat_version
}
