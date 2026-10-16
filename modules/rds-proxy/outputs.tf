output "endpoint" {
  description = "What the app's DB_HOST should point at — not the instance's own endpoint."
  value       = aws_db_proxy.this.endpoint
}

output "security_group_id" {
  value = aws_security_group.this.id
}
