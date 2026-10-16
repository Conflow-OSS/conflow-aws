module "sqs" {
  source = "../modules/sqs"

  name = var.queue_name
}

data "aws_iam_policy_document" "api_queue_access" {
  statement {
    actions   = ["sqs:SendMessage", "sqs:GetQueueAttributes"]
    resources = [module.sqs.queue_arn]
  }
}

data "aws_iam_policy_document" "worker_queue_access" {
  statement {
    actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"]
    resources = [module.sqs.queue_arn]
  }
}

# ecs-service only takes one task_role_policy_json per service, so the SQS
# grant is merged with the existing cards-bucket grant here rather than
# changing that module's interface.
data "aws_iam_policy_document" "api_task_role" {
  source_policy_documents = [
    data.aws_iam_policy_document.cards_bucket_access.json,
    data.aws_iam_policy_document.api_queue_access.json,
    data.aws_iam_policy_document.ecr_pull_through_cache.json,
  ]
}

data "aws_iam_policy_document" "worker_task_role" {
  source_policy_documents = [
    data.aws_iam_policy_document.cards_bucket_access.json,
    data.aws_iam_policy_document.worker_queue_access.json,
    data.aws_iam_policy_document.ecr_pull_through_cache.json,
  ]
}
