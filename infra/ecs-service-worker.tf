module "ecs_service_worker" {
  source = "../modules/ecs-service"

  name         = local.worker_name
  cluster_name = module.ecs_cluster.cluster_name
  vpc_id       = module.network.vpc_id
  subnet_ids   = module.network.private_subnet_ids

  image   = var.server_image
  command = local.worker_command
  # Fargate does not replace unavailable Spot capacity with on-demand on
  # its own, so base = 1 on FARGATE guarantees at least one task stays up
  # even during a Spot capacity crunch; the remaining weight is Spot,
  # safe because the job handler is idempotent/resumable — see
  # aws-architecture.md.
  capacity_provider_strategy = [
    { capacity_provider = "FARGATE", base = 1, weight = 1 },
    { capacity_provider = "FARGATE_SPOT", base = 0, weight = 4 },
  ]
  # Fargate's own platform default (30s) is already comfortably above the
  # worker's own SHUTDOWN_GRACE_MS (10s) — set explicitly so that's a
  # deliberate fact, not an implicit one.
  stop_timeout = 30
  # Not actually listened on (the worker runs no HTTP server) — ecs-service
  # requires some value, and this is harmless since nothing is ever
  # allowed to reach it (ingress_security_group_ids stays empty below).
  container_port = 3000
  cpu            = var.worker_cpu
  memory         = var.worker_memory

  min_count = var.worker_min_count
  max_count = var.worker_max_count

  # No load_balancer, no service_connect, no ingress — the worker only
  # ever initiates connections (Postgres, Redis, Vertex/Voyage/Imejis), it
  # never receives any.

  autoscaling_metrics = [
    {
      type         = "custom_cloudwatch"
      target_value = 5
      customized_metric = {
        metric_name = "ApproximateNumberOfMessagesVisible"
        namespace   = "AWS/SQS"
        statistic   = "Average"
        dimensions = {
          QueueName = var.queue_name
        }
      }
    },
  ]

  secrets = {
    DB_PASSWORD                = "${module.rds_postgres.master_user_secret_arn}:password::"
    VOYAGE_API_KEY             = "${aws_secretsmanager_secret.external_api_credentials.arn}:VOYAGE_API_KEY::"
    IMEJIS_API_KEY             = "${aws_secretsmanager_secret.external_api_credentials.arn}:IMEJIS_API_KEY::"
    VERTEX_SERVICE_ACCOUNT_KEY = "${aws_secretsmanager_secret.external_api_credentials.arn}:VERTEX_SERVICE_ACCOUNT_KEY::"
    REDIS_AUTH_TOKEN           = "${aws_secretsmanager_secret.external_api_credentials.arn}:REDIS_AUTH_TOKEN::"
  }

  environment = merge(var.app_environment, {
    JOB_BACKEND   = "sqs"
    SQS_QUEUE_URL = module.sqs.queue_url

    DB_HOST = module.rds_proxy.endpoint
    DB_PORT = tostring(module.rds_postgres.port)
    DB_NAME = module.rds_postgres.database_name
    DB_USER = "conflow"

    # REDIS_URL itself is assembled at container start — see the API
    # service's identical note above.
    REDIS_HOST = module.redis.primary_endpoint
    REDIS_PORT = tostring(module.redis.port)

    IMAGE_STORE         = "minio" # see the API's own note on this — same pending MinioImageStore fix assumed
    S3_BUCKET           = local.cards_bucket_name
    S3_PUBLIC_URL_BASE  = "https://${var.domain_name}/cards"
    S3_FORCE_PATH_STYLE = "false"
    S3_PUBLIC_READ      = "false"
  })

  has_task_role_policy        = true
  task_role_policy_json      = data.aws_iam_policy_document.worker_task_role.json
  execution_role_policy_json = data.aws_iam_policy_document.ecr_pull_through_cache.json
}
