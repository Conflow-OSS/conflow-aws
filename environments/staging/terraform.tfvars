# Staging: cost-reduced — min 1 task per service, no HA requirement.
# Compare against environments/production/terraform.tfvars, which keeps
# the min-2/multi-AZ shape. Same module code either way.

name     = "conflow-staging"
vpc_cidr = "10.0.0.0/16"

domain_name        = "staging.conflow.onukwilip.me" # REPLACE with the real staging subdomain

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

slack_channel_id = "C0CMFGM7D3P"
slack_team_id    = "T0B00BLU65P"

# Non-secret app config — see packages/server/.env.example for the full
# list this can carry (MODEL_CHANNEL, VERTEX_PROJECT, VERTEX_LOCATION,
# EMBED_MODEL, DEDUP_*, LLM_*, WORKER_CONCURRENCY, and so on).
app_environment = {
  MODEL_CHANNEL    = "vertex"
  MODEL_ID         = "zai-org/glm-5.2-maas"
  VERTEX_PROJECT   = "automation-projects-506112"
  VERTEX_LOCATION  = "global"
  LLM_TIMEOUT_MS   = "1200000"
  LLM_MAX_TOKENS   = "64000"
  REASONING_EFFORT = "high"

  WORKER_CONCURRENCY = "5"
  CARD_BATCH_LIMIT   = "10"
  CARD_IMAGE_FORMAT  = "png"
}
