output "app_url" {
  value = module.infra.app_url
}

output "alb_dns_name" {
  value = module.infra.alb_dns_name
}

output "distribution_domain_name" {
  value = module.infra.distribution_domain_name
}

output "rds_proxy_endpoint" {
  value = module.infra.rds_proxy_endpoint
}

output "redis_primary_endpoint" {
  value = module.infra.redis_primary_endpoint
}

output "cards_bucket_name" {
  value = module.infra.cards_bucket_name
}

output "migration_config" {
  description = "Values needed by scripts/run-migration.sh."
  value       = module.infra.migration_config
}
