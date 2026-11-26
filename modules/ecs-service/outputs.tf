output "service_name" {
  value = aws_ecs_service.this.name
}

output "security_group_id" {
  value = aws_security_group.this.id
}

output "execution_role_arn" {
  description = "The ECS agent's role — image pull, log writes, secrets fetch. Not assumed by the running container."
  value       = aws_iam_role.execution.arn
}

output "task_role_arn" {
  description = "The running container's role — only the service-specific permissions it needs at runtime (S3, SQS, etc.)."
  value       = aws_iam_role.task.arn
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.this.name
}
