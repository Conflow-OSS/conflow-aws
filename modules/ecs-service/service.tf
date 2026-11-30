resource "aws_ecs_service" "this" {
  name            = var.name
  cluster         = var.cluster_name
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.min_count

  dynamic "capacity_provider_strategy" {
    for_each = var.capacity_provider_strategy
    content {
      capacity_provider = capacity_provider_strategy.value.capacity_provider
      base              = capacity_provider_strategy.value.base
      weight            = capacity_provider_strategy.value.weight
    }
  }

  network_configuration {
    subnets          = var.subnet_ids
    security_groups  = [aws_security_group.this.id]
    assign_public_ip = false
  }

  dynamic "load_balancer" {
    for_each = var.load_balancer != null ? [var.load_balancer] : []
    content {
      target_group_arn = load_balancer.value.target_group_arn
      container_name   = var.name
      container_port   = load_balancer.value.container_port
    }
  }

  health_check_grace_period_seconds = var.load_balancer != null ? var.health_check_grace_period_seconds : null

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  dynamic "service_connect_configuration" {
    for_each = var.service_connect != null ? [var.service_connect] : []
    content {
      enabled   = true
      namespace = service_connect_configuration.value.namespace_arn

      # Omitted entirely for a client-only participant (BFF: joins the
      # namespace just to resolve the API's name, exposes nothing of its
      # own). Present only when port_name is set (the API).
      dynamic "service" {
        for_each = service_connect_configuration.value.port_name != null ? [service_connect_configuration.value] : []
        content {
          port_name      = service.value.port_name
          discovery_name = coalesce(service.value.discovery_name, var.name)

          client_alias {
            port     = var.container_port
            dns_name = coalesce(service.value.discovery_name, var.name)
          }

          dynamic "timeout" {
            for_each = (service.value.idle_timeout_seconds != null || service.value.per_request_timeout_seconds != null) ? [1] : []
            content {
              idle_timeout_seconds        = service.value.idle_timeout_seconds
              per_request_timeout_seconds = service.value.per_request_timeout_seconds
            }
          }
        }
      }
    }
  }

  # Application Auto Scaling owns desired_count once aws_appautoscaling_target
  # exists — without this, every `tofu apply` would fight it back to
  # min_count.
  lifecycle {
    ignore_changes = [desired_count]
  }
}
