module "queue_alerting" {
  source = "../modules/alerting"

  name = "${var.name}-queue-health"

  alarms = [
    {
      name                = "${var.name}-dlq-depth"
      alarm_description   = "Messages have arrived in the dead-letter queue. This means a job failed all of its delivery attempts. Action: inspect the DLQ messages (SQS console or CLI), identify the failing job, fix the root cause, then redrive."
      namespace           = "AWS/SQS"
      metric_name         = "ApproximateNumberOfMessagesVisible"
      dimensions          = { QueueName = "${var.queue_name}-dlq" }
      threshold           = 0
      comparison_operator = "GreaterThanThreshold"
      evaluation_periods  = 1
    },
  ]

  alert_email = var.alert_email
}
