variable "name" {
  description = "Queue name — must match the app's SQS_QUEUE_URL (derived from this name)."
  type        = string
}

variable "visibility_timeout_seconds" {
  description = <<-EOT
    Must comfortably exceed how long a job can run before the worker's own
    visibility-renewal loop gets a chance to extend it — see
    packages/server/src/worker/index-sqs.ts's VISIBILITY_TIMEOUT_SECONDS /
    VISIBILITY_RENEW_MS, which this should match.
  EOT
  type        = number
  default     = 600
}

variable "max_receive_count" {
  description = "Deliveries (including the first) before a message moves to the DLQ. A redelivery only happens if the worker process itself dies mid-job — see worker/index-sqs.ts's ack-regardless-of-outcome comment — so this is about tolerating a worker crash a few times, not about retrying business-logic failures."
  type        = number
  default     = 5
}
