# Standalone Fargate task definition for running database migrations.

locals {
  migrate_name = "${var.name}-migrate"
}

data "aws_region" "current" {}

# --- Logging ---------------------------------------------------------------

resource "aws_cloudwatch_log_group" "migration" {
  name              = "/ecs/${local.migrate_name}"
  retention_in_days = 30
}

# --- IAM -------------------------------------------------------------------

data "aws_iam_policy_document" "migration_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "migration_execution" {
  name_prefix        = "${local.migrate_name}-exec-"
  assume_role_policy = data.aws_iam_policy_document.migration_assume_role.json
}

resource "aws_iam_role_policy_attachment" "migration_execution" {
  role       = aws_iam_role.migration_execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "migration_secrets" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [module.rds_postgres.master_user_secret_arn]
  }
}

resource "aws_iam_role_policy" "migration_secrets" {
  name   = "${local.migrate_name}-secrets"
  role   = aws_iam_role.migration_execution.id
  policy = data.aws_iam_policy_document.migration_secrets.json
}

resource "aws_iam_role_policy" "migration_ecr" {
  name   = "${local.migrate_name}-ecr"
  role   = aws_iam_role.migration_execution.id
  policy = data.aws_iam_policy_document.ecr_pull_through_cache.json
}

resource "aws_iam_role" "migration_task" {
  name_prefix        = "${local.migrate_name}-task-"
  assume_role_policy = data.aws_iam_policy_document.migration_assume_role.json
}

# --- Networking ------------------------------------------------------------

resource "aws_security_group" "migration" {
  name_prefix = "${local.migrate_name}-"
  description = "Migration task, egress only, no inbound traffic."
  vpc_id      = module.network.vpc_id

  tags = { Name = local.migrate_name }

  lifecycle { create_before_destroy = true }
}

resource "aws_vpc_security_group_egress_rule" "migration_all" {
  security_group_id = aws_security_group.migration.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# --- Task definition -------------------------------------------------------

resource "aws_ecs_task_definition" "migration" {
  family                   = local.migrate_name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.migration_execution.arn
  task_role_arn            = aws_iam_role.migration_task.arn

  container_definitions = jsonencode([
    {
      name  = local.migrate_name
      image = var.server_image
      command = [
        "sh", "-c",
        "set -euo pipefail; export DATABASE_URL=\"postgres://$DB_USER:$DB_PASSWORD@$DB_HOST:$DB_PORT/$DB_NAME?sslmode=require\" && exec node dist/cli.js migrate",
      ]

      environment = [
        { name = "DB_HOST", value = module.rds_proxy.endpoint },
        { name = "DB_PORT", value = tostring(module.rds_postgres.port) },
        { name = "DB_NAME", value = module.rds_postgres.database_name },
        { name = "DB_USER", value = "conflow" },
      ]

      secrets = [
        {
          name      = "DB_PASSWORD"
          valueFrom = "${module.rds_postgres.master_user_secret_arn}:password::"
        },
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.migration.name
          "awslogs-region"        = data.aws_region.current.region
          "awslogs-stream-prefix" = local.migrate_name
        }
      }
    }
  ])
}

# --- Outputs for scripts/run-migration.sh ----------------------------------

output "migration_config" {
  description = "Values needed by scripts/run-migration.sh."
  value = {
    cluster         = module.ecs_cluster.cluster_name
    task_definition = aws_ecs_task_definition.migration.family
    subnets         = join(",", module.network.private_subnet_ids)
    security_group  = aws_security_group.migration.id
    log_group       = aws_cloudwatch_log_group.migration.name
    region          = data.aws_region.current.region
  }
}
