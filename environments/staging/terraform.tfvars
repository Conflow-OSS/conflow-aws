# Staging: cost-reduced — min 1 task per service, no HA requirement.
# Compare against environments/production/terraform.tfvars, which keeps
# the min-2/multi-AZ shape. Same module code either way.

name     = "conflow-staging"
vpc_cidr = "10.0.0.0/16"

domain_name        = "staging.conflow.onukwilip.me" # REPLACE with the real staging subdomain
cloudflare_zone_id = "REPLACE_WITH_CLOUDFLARE_ZONE_ID"

# Pulled through ECR's pull-through cache (infra/ecr.tf), not directly from
# GHCR — REPLACE <ACCOUNT_ID> with the real account id and the tag with
# whatever's actually being deployed. Format:
# <ACCOUNT_ID>.dkr.ecr.us-east-1.amazonaws.com/ghcr/<upstream GHCR path>
server_image    = "<ACCOUNT_ID>.dkr.ecr.us-east-1.amazonaws.com/ghcr/conflow-oss/conflow/server:1"
webserver_image = "<ACCOUNT_ID>.dkr.ecr.us-east-1.amazonaws.com/ghcr/conflow-oss/conflow/webserver:1"

bff_min_count = 1
bff_max_count = 2

api_min_count = 1
api_max_count = 2

worker_min_count = 1
worker_max_count = 2

# infra/'s defaults (true/false) are production-oriented — staging gets
# iterated/torn down more often, so these are flipped for easy
# destroy/recreate instead of blocking on deletion_protection.
rds_deletion_protection = false
rds_skip_final_snapshot = true

slack_channel_id = "REPLACE_WITH_SLACK_CHANNEL_ID"
slack_team_id    = "REPLACE_WITH_SLACK_WORKSPACE_ID"

# Non-secret app config — see packages/server/.env.example for the full
# list this can carry (MODEL_CHANNEL, VERTEX_PROJECT, VERTEX_LOCATION,
# EMBED_MODEL, DEDUP_*, LLM_*, WORKER_CONCURRENCY, and so on).
app_environment = {
  MODEL_CHANNEL   = "vertex"
  VERTEX_PROJECT  = "REPLACE_WITH_GCP_PROJECT_ID"
  VERTEX_LOCATION = "global"
}
