output "identifier" {
  description = "Used by modules/rds-proxy to register this instance as its target."
  value       = aws_db_instance.this.identifier
}

output "endpoint" {
  description = "Direct instance endpoint — not what the app should connect to. See modules/rds-proxy's endpoint output."
  value       = aws_db_instance.this.address
}

output "port" {
  value = aws_db_instance.this.port
}

output "database_name" {
  value = aws_db_instance.this.db_name
}

output "security_group_id" {
  value = aws_security_group.this.id
}

output "master_user_secret_arn" {
  description = "AWS-managed Secrets Manager secret holding the master password — see IaC.md's Secrets & IAM section."
  value       = aws_db_instance.this.master_user_secret[0].secret_arn
}
