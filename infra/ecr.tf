# AWS requires this exact "ecr-pullthroughcache/" name prefix — the ECR
# console only shows secrets with it, and the pull-through cache rule
# itself expects a secret under this prefix. GHCR requires authentication
# for pull-through caching even for public images (unlike ECR
# Public/Quay/the Kubernetes registry) — confirmed against AWS's own docs,
# not assumed. The secret's JSON shape (username/accessToken) is also
# AWS's own required format for this, not a Conflow convention.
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

# Public images (GHCR) pulled through a private ECR cache instead of
# directly — avoids NAT egress and anonymous-pull rate limiting on every
# task start. ECR fetches and caches on first pull; every later pull is
# served from ECR itself. See IaC.md's Container registry section.
resource "aws_ecr_pull_through_cache_rule" "ghcr" {
  ecr_repository_prefix = "ghcr"
  upstream_registry_url = "ghcr.io"
  credential_arn        = aws_secretsmanager_secret.ghcr_credentials.arn
}

# ecr:GetAuthorizationToken/BatchGetImage/GetDownloadUrlForLayer already
# come from AmazonECSTaskExecutionRolePolicy (attached to every service's
# role — see modules/ecs-service/iam.tf). These two are the
# pull-through-cache-specific additions: the first pull through this rule
# auto-creates the cached repository, and BatchImportUpstreamImage is what
# actually fetches the image from GHCR into it.
data "aws_iam_policy_document" "ecr_pull_through_cache" {
  statement {
    actions   = ["ecr:CreateRepository", "ecr:BatchImportUpstreamImage"]
    resources = ["arn:aws:ecr:*:${data.aws_caller_identity.current.account_id}:repository/ghcr/*"]
  }
}
