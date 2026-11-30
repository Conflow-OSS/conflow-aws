data "aws_iam_policy_document" "assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# --- Execution role -------------------------------------------------------
# Used by the ECS agent (not the container) to pull the image from ECR,
# write container logs to CloudWatch, and fetch Secrets Manager values
# that get injected as env vars before the container starts. The running
# container never assumes this role.

resource "aws_iam_role" "execution" {
  name_prefix        = "${var.name}-exec-"
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "secrets" {
  count = length(var.secrets) > 0 ? 1 : 0

  statement {
    actions = ["secretsmanager:GetSecretValue"]
    resources = distinct([
      for ref in values(var.secrets) :
      join(":", slice(split(":", ref), 0, 7))
    ])
  }
}

resource "aws_iam_role_policy" "secrets" {
  count = length(var.secrets) > 0 ? 1 : 0

  name   = "${var.name}-secrets"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.secrets[0].json
}

resource "aws_iam_role_policy" "execution_extra" {
  count = var.execution_role_policy_json != null ? 1 : 0

  name   = "${var.name}-execution-extra"
  role   = aws_iam_role.execution.id
  policy = var.execution_role_policy_json
}

# --- Task role -------------------------------------------------------------
# Used by the running container's own AWS SDK calls (S3, SQS, etc.).
# Has no ECR pull, no CloudWatch log write, no Secrets Manager access —
# those belong to the execution role above.

resource "aws_iam_role" "task" {
  name_prefix        = "${var.name}-task-"
  assume_role_policy = data.aws_iam_policy_document.assume_role.json
}

resource "aws_iam_role_policy" "extra" {
  count = var.has_task_role_policy ? 1 : 0

  name   = "${var.name}-extra"
  role   = aws_iam_role.task.id
  policy = var.task_role_policy_json
}
