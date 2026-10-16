module "alerting" {
  source = "../modules/alerting"

  name = "${var.name}-redis-health"

  alarms = [
    {
      name        = "${var.name}-redis-cpu"
      namespace   = "AWS/ElastiCache"
      metric_name = "EngineCPUUtilization"
      # AWS's standard node-naming convention for a replication group's
      # sole node, given num_cache_clusters = 1 — revisit this dimension
      # if that ever changes.
      dimensions          = { CacheClusterId = "${var.name}-001" }
      threshold           = 75
      comparison_operator = "GreaterThanThreshold"
    },
    {
      name                = "${var.name}-redis-memory"
      namespace           = "AWS/ElastiCache"
      metric_name         = "DatabaseMemoryUsagePercentage"
      dimensions          = { CacheClusterId = "${var.name}-001" }
      threshold           = 80
      comparison_operator = "GreaterThanThreshold"
    },
  ]

  slack_channel_id = var.slack_channel_id
  slack_team_id    = var.slack_team_id
}

# A DLQ arrival means a job failed every one of its max_receive_count
# deliveries — worth a human looking at it for a deliberate redrive, not an
# automatic retry. Any value above 0 is worth paging on; there's no "a few
# are fine" threshold for a dead-letter queue.
module "queue_alerting" {
  source = "../modules/alerting"

  name = "${var.name}-queue-health"

  alarms = [
    {
      name                = "${var.name}-dlq-depth"
      namespace           = "AWS/SQS"
      metric_name         = "ApproximateNumberOfMessagesVisible"
      dimensions          = { QueueName = "${var.queue_name}-dlq" }
      threshold           = 0
      comparison_operator = "GreaterThanThreshold"
      evaluation_periods  = 1
    },
  ]

  slack_channel_id = var.slack_channel_id
  slack_team_id    = var.slack_team_id
}
