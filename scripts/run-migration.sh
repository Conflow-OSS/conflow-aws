#!/usr/bin/env bash
set -euo pipefail

# Run the database migration as a one-off Fargate task and stream its logs.
#
# Usage:
#   cd environments/staging   # (or whichever env)
#   ../scripts/run-migration.sh [--profile AWS_PROFILE]
#
# Reads cluster, task definition, subnets, security group, log group and
# region from `tofu output -json migration_config`. Pass --profile to
# forward an AWS CLI profile (e.g. --profile prince).

PROFILE_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) PROFILE_ARGS=(--profile "$2"); shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

echo "Reading migration config from tofu output..."
CONFIG=$(tofu output -json migration_config)

CLUSTER=$(echo "$CONFIG"         | jq -r '.cluster')
TASK_DEF=$(echo "$CONFIG"        | jq -r '.task_definition')
SUBNETS=$(echo "$CONFIG"         | jq -r '.subnets')
SECURITY_GROUP=$(echo "$CONFIG"  | jq -r '.security_group')
LOG_GROUP=$(echo "$CONFIG"       | jq -r '.log_group')
REGION=$(echo "$CONFIG"          | jq -r '.region')

echo "Checking for already-running migration tasks..."
RUNNING=$(aws ecs list-tasks \
  "${PROFILE_ARGS[@]}" \
  --region "$REGION" \
  --cluster "$CLUSTER" \
  --family "$TASK_DEF" \
  --desired-status RUNNING \
  --query 'taskArns' \
  --output json)

RUNNING_COUNT=$(echo "$RUNNING" | jq 'length')
if [[ "$RUNNING_COUNT" -gt 0 ]]; then
  echo "ERROR: A migration task is already running:" >&2
  echo "$RUNNING" | jq -r '.[]' >&2
  echo "Wait for it to finish or stop it manually before retrying." >&2
  exit 1
fi

echo "Launching migration task..."
echo "  cluster:    $CLUSTER"
echo "  task-def:   $TASK_DEF"
echo "  subnets:    $SUBNETS"
echo "  sg:         $SECURITY_GROUP"

TASK_ARN=$(aws ecs run-task \
  "${PROFILE_ARGS[@]}" \
  --region "$REGION" \
  --cluster "$CLUSTER" \
  --task-definition "$TASK_DEF" \
  --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[${SUBNETS}],securityGroups=[$SECURITY_GROUP],assignPublicIp=DISABLED}" \
  --query 'tasks[0].taskArn' \
  --output text)

if [[ "$TASK_ARN" == "None" || -z "$TASK_ARN" ]]; then
  echo "ERROR: run-task returned no task ARN." >&2
  exit 1
fi

TASK_ID="${TASK_ARN##*/}"
echo "Task started: $TASK_ID"
echo "Waiting for task to stop..."

aws ecs wait tasks-stopped \
  "${PROFILE_ARGS[@]}" \
  --region "$REGION" \
  --cluster "$CLUSTER" \
  --tasks "$TASK_ARN"

echo ""
echo "=== Migration logs ==="
# Log stream name follows the awslogs-stream-prefix pattern:
#   <prefix>/<container-name>/<task-id>
LOG_STREAM="${TASK_DEF}/${TASK_DEF}/${TASK_ID}"

aws logs get-log-events \
  "${PROFILE_ARGS[@]}" \
  --region "$REGION" \
  --log-group-name "$LOG_GROUP" \
  --log-stream-name "$LOG_STREAM" \
  --query 'events[].message' \
  --output text 2>/dev/null || echo "(no logs found — check CloudWatch manually)"

echo ""
echo "=== Task result ==="
EXIT_CODE=$(aws ecs describe-tasks \
  "${PROFILE_ARGS[@]}" \
  --region "$REGION" \
  --cluster "$CLUSTER" \
  --tasks "$TASK_ARN" \
  --query 'tasks[0].containers[0].exitCode' \
  --output text)

STOP_REASON=$(aws ecs describe-tasks \
  "${PROFILE_ARGS[@]}" \
  --region "$REGION" \
  --cluster "$CLUSTER" \
  --tasks "$TASK_ARN" \
  --query 'tasks[0].stoppedReason' \
  --output text)

echo "Exit code:    $EXIT_CODE"
echo "Stop reason:  $STOP_REASON"

if [[ "$EXIT_CODE" == "0" ]]; then
  echo "Migration succeeded."
  exit 0
else
  echo "Migration FAILED." >&2
  exit 1
fi
