resource "aws_secretsmanager_secret" "ghcr_credentials" {
  name = "ecr-pullthroughcache/ghcr"
}

resource "aws_secretsmanager_secret_version" "ghcr_credentials" {
  secret_id = aws_secretsmanager_secret.ghcr_credentials.id
  secret_string_wo = jsonencode({
    username    = var.github_username
    accessToken = var.github_pat
  })
  secret_string_wo_version = var.github_pat_version
}

resource "aws_ecr_pull_through_cache_rule" "ghcr" {
  ecr_repository_prefix = "ghcr"
  upstream_registry_url = "ghcr.io"
  credential_arn        = aws_secretsmanager_secret.ghcr_credentials.arn
}

data "aws_iam_policy_document" "ecr_pull_through_cache" {
  statement {
    actions   = ["ecr:CreateRepository", "ecr:BatchImportUpstreamImage"]
    resources = ["arn:aws:ecr:*:${data.aws_caller_identity.current.account_id}:repository/ghcr/*"]
  }
}
