#!/usr/bin/env bash
#
# One-time (and safe to re-run) bootstrap for the Conflow AWS account:
#   1. S3 bucket for OpenTofu state files
#   2. DynamoDB table for state locking
#   3. KMS key for OpenTofu native state encryption
#   4. GitHub OIDC Identity Provider (for keyless CI/CD auth)
#   5. IAM deployer role (assumed by your IAM user locally, and by
#      GitHub Actions via OIDC — no long-lived access keys anywhere)
#
# Deliberately plain AWS CLI, not OpenTofu — see IaC.md's Toolchain section
# for why. Every step checks whether its resource already exists first, so
# running this twice is always safe.
#
# Usage:
#   ./bootstrap.sh \
#     --bucket-name conflow-tofu-state \
#     --region us-east-1 \
#     --iam-user-arn arn:aws:iam::123456789012:user/prince \
#     --github-repo Conflow-OSS/conflow-aws \
#     [--role-name conflow-tofu-deployer] \
#     [--table-name conflow-tofu-locks] \
#     [--kms-alias conflow-tofu-state-key] \
#     [--profile <aws-profile>]
#
# Requires: the AWS CLI, configured with credentials that have permission
# to create IAM roles, OIDC providers, S3 buckets, DynamoDB tables, and
# KMS keys. Run from an IAM user with sufficient privileges (the user
# that will later assume the deployer role).

set -euo pipefail

export AWS_PAGER=""

TABLE_NAME="conflow-tofu-locks"
KMS_ALIAS="conflow-tofu-state-key"
ROLE_NAME="conflow-tofu-deployer"
PROFILE=""
BUCKET_NAME=""
REGION=""
IAM_USER_ARN=""
GITHUB_REPO=""

usage() {
  echo "Usage: $0 --bucket-name <name> --region <aws-region> --iam-user-arn <arn> --github-repo <owner/repo> [--role-name <name>] [--table-name <name>] [--kms-alias <name>] [--profile <aws-profile>]"
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bucket-name) BUCKET_NAME="$2"; shift 2 ;;
    --region) REGION="$2"; shift 2 ;;
    --iam-user-arn) IAM_USER_ARN="$2"; shift 2 ;;
    --github-repo) GITHUB_REPO="$2"; shift 2 ;;
    --role-name) ROLE_NAME="$2"; shift 2 ;;
    --table-name) TABLE_NAME="$2"; shift 2 ;;
    --kms-alias) KMS_ALIAS="$2"; shift 2 ;;
    --profile) PROFILE="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "Unknown argument: $1"; usage ;;
  esac
done

[[ -z "$BUCKET_NAME" ]] && { echo "Error: --bucket-name is required"; usage; }
[[ -z "$REGION" ]] && { echo "Error: --region is required"; usage; }
[[ -z "$IAM_USER_ARN" ]] && { echo "Error: --iam-user-arn is required"; usage; }
[[ -z "$GITHUB_REPO" ]] && { echo "Error: --github-repo is required (e.g. Conflow-OSS/conflow-aws)"; usage; }

AWS=(aws --region "$REGION")
[[ -n "$PROFILE" ]] && AWS+=(--profile "$PROFILE")

ACCOUNT_ID=$("${AWS[@]}" sts get-caller-identity --query 'Account' --output text)
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "== Conflow AWS bootstrap =="
echo "Account:    $ACCOUNT_ID"
echo "Region:     $REGION"
echo "Bucket:     $BUCKET_NAME"
echo "Table:      $TABLE_NAME"
echo "KMS alias:  $KMS_ALIAS"
echo "Role:       $ROLE_NAME"
echo "IAM user:   $IAM_USER_ARN"
echo "GitHub repo: $GITHUB_REPO"
echo

# --- S3 bucket for state ---------------------------------------------------

if "${AWS[@]}" s3api head-bucket --bucket "$BUCKET_NAME" 2>/dev/null; then
  echo "[s3] bucket $BUCKET_NAME already exists — skipping create"
else
  echo "[s3] creating bucket $BUCKET_NAME"
  if [[ "$REGION" == "us-east-1" ]]; then
    # us-east-1 is the one region that rejects an explicit LocationConstraint.
    "${AWS[@]}" s3api create-bucket --bucket "$BUCKET_NAME"
  else
    "${AWS[@]}" s3api create-bucket \
      --bucket "$BUCKET_NAME" \
      --create-bucket-configuration "LocationConstraint=$REGION"
  fi
fi

echo "[s3] enabling versioning (state history + recovery from a bad apply)"
"${AWS[@]}" s3api put-bucket-versioning \
  --bucket "$BUCKET_NAME" \
  --versioning-configuration Status=Enabled

echo "[s3] enabling default encryption (SSE-S3)"
"${AWS[@]}" s3api put-bucket-encryption \
  --bucket "$BUCKET_NAME" \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

echo "[s3] blocking all public access"
"${AWS[@]}" s3api put-public-access-block \
  --bucket "$BUCKET_NAME" \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo "[s3] tagging bucket"
"${AWS[@]}" s3api put-bucket-tagging \
  --bucket "$BUCKET_NAME" \
  --tagging 'TagSet=[{Key=product,Value=conflow},{Key=purpose,Value=opentofu-state-backend}]'

# --- DynamoDB lock table -----------------------------------------------------

if "${AWS[@]}" dynamodb describe-table --table-name "$TABLE_NAME" >/dev/null 2>&1; then
  echo "[dynamodb] table $TABLE_NAME already exists — skipping create"
else
  echo "[dynamodb] creating lock table $TABLE_NAME"
  "${AWS[@]}" dynamodb create-table \
    --table-name "$TABLE_NAME" \
    --attribute-definitions AttributeName=LockID,AttributeType=S \
    --key-schema AttributeName=LockID,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST \
    --tags Key=product,Value=conflow Key=purpose,Value=opentofu-state-lock

  echo "[dynamodb] waiting for table to become active"
  "${AWS[@]}" dynamodb wait table-exists --table-name "$TABLE_NAME"
fi

# --- KMS key for OpenTofu state encryption -----------------------------------
# This key encrypts the state file content *before* it reaches S3, via
# OpenTofu's native `encryption {}` block (1.10+). Without it, anyone with
# s3:GetObject on the bucket can read the plaintext state (S3 SSE-S3 decrypts
# transparently on read). With it, bucket access alone is not enough — the
# caller also needs kms:Decrypt on this key.

KMS_ALIAS_FULL="alias/$KMS_ALIAS"
KMS_KEY_ID=""

if KMS_KEY_ID=$("${AWS[@]}" kms describe-key --key-id "$KMS_ALIAS_FULL" --query 'KeyMetadata.KeyId' --output text 2>/dev/null); then
  echo "[kms] key $KMS_ALIAS_FULL already exists (key id: $KMS_KEY_ID) — skipping create"
else
  echo "[kms] creating symmetric encryption key"
  KMS_KEY_ID=$("${AWS[@]}" kms create-key \
    --description "OpenTofu state encryption for Conflow" \
    --key-spec SYMMETRIC_DEFAULT \
    --key-usage ENCRYPT_DECRYPT \
    --tags TagKey=product,TagValue=conflow TagKey=purpose,TagValue=opentofu-state-encryption \
    --query 'KeyMetadata.KeyId' \
    --output text)

  echo "[kms] creating alias $KMS_ALIAS_FULL -> $KMS_KEY_ID"
  "${AWS[@]}" kms create-alias \
    --alias-name "$KMS_ALIAS_FULL" \
    --target-key-id "$KMS_KEY_ID"
fi

# --- GitHub OIDC Identity Provider -------------------------------------------
# One per AWS account, shared by all repos. GitHub Actions presents an OIDC
# token signed by this issuer; AWS STS validates the signature using the
# thumbprint, then lets the caller assume a role whose trust policy allows
# the provider. This is the AWS equivalent of GCP Workload Identity
# Federation with a GitHub identity provider.

OIDC_URL="https://token.actions.githubusercontent.com"
OIDC_PROVIDER_ARN="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"

if "${AWS[@]}" iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_PROVIDER_ARN" >/dev/null 2>&1; then
  echo "[oidc] GitHub OIDC provider already exists — skipping create"
else
  echo "[oidc] creating GitHub OIDC Identity Provider"

  THUMBPRINT=$("${AWS[@]}" iam create-open-id-connect-provider \
    --url "$OIDC_URL" \
    --client-id-list "sts.amazonaws.com" \
    --thumbprint-list "ffffffffffffffffffffffffffffffffffffffff" \
    --tags Key=product,Value=conflow Key=purpose,Value=github-actions-oidc \
    --query 'OpenIDConnectProviderArn' \
    --output text)

  echo "[oidc] created: $THUMBPRINT"
fi

# --- IAM deployer role -------------------------------------------------------
# Assumed by:
#   1. Your IAM user locally (via aws sts assume-role / CLI profile)
#   2. GitHub Actions via OIDC (keyless, no stored secrets)
#
# The trust policy allows both principals. The GitHub condition restricts
# to this specific repo; branch-level restrictions go in the permission
# policy or workflow-level conditions.

ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ROLE_NAME}"

if "${AWS[@]}" iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  echo "[iam] role $ROLE_NAME already exists — updating trust policy"
else
  echo "[iam] creating role $ROLE_NAME"
fi

export IAM_USER_ARN OIDC_PROVIDER_ARN GITHUB_REPO
TRUST_POLICY=$(envsubst < "$SCRIPT_DIR/trust-policy.json")

if "${AWS[@]}" iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  "${AWS[@]}" iam update-assume-role-policy \
    --role-name "$ROLE_NAME" \
    --policy-document "$TRUST_POLICY"
else
  "${AWS[@]}" iam create-role \
    --role-name "$ROLE_NAME" \
    --assume-role-policy-document "$TRUST_POLICY" \
    --description "OpenTofu deployer for Conflow - assumed locally and by GitHub Actions" \
    --tags Key=product,Value=conflow Key=purpose,Value=opentofu-deployer
fi

echo "[iam] trust policy set (IAM user + GitHub OIDC for $GITHUB_REPO)"

# --- Deployer permission policy ----------------------------------------------
# Scoped to exactly the services this stack touches. IAM role/policy actions
# are restricted to the conflow-* prefix so this doesn't become
# AdministratorAccess in disguise.

POLICY_NAME="${ROLE_NAME}-permissions"

export BUCKET_NAME REGION ACCOUNT_ID TABLE_NAME KMS_ALIAS_FULL
DEPLOYER_POLICY=$(envsubst < "$SCRIPT_DIR/deployer-policy.json")

EXISTING_POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"

if "${AWS[@]}" iam get-policy --policy-arn "$EXISTING_POLICY_ARN" >/dev/null 2>&1; then
  echo "[iam] permission policy $POLICY_NAME already exists — creating new version"
  VERSIONS=$("${AWS[@]}" iam list-policy-versions --policy-arn "$EXISTING_POLICY_ARN" --query 'Versions[?!IsDefaultVersion].VersionId' --output text)
  for V in $VERSIONS; do
    "${AWS[@]}" iam delete-policy-version --policy-arn "$EXISTING_POLICY_ARN" --version-id "$V"
  done
  "${AWS[@]}" iam create-policy-version \
    --policy-arn "$EXISTING_POLICY_ARN" \
    --policy-document "$DEPLOYER_POLICY" \
    --set-as-default
else
  echo "[iam] creating permission policy $POLICY_NAME"
  "${AWS[@]}" iam create-policy \
    --policy-name "$POLICY_NAME" \
    --policy-document "$DEPLOYER_POLICY" \
    --description "Permissions for the Conflow OpenTofu deployer role" \
    --tags Key=product,Value=conflow Key=purpose,Value=opentofu-deployer
fi

echo "[iam] attaching permission policy to role"
"${AWS[@]}" iam attach-role-policy \
  --role-name "$ROLE_NAME" \
  --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"

echo
echo "Done. Put these in each environment's backend.tf:"
echo "  bucket         = \"$BUCKET_NAME\""
echo "  dynamodb_table = \"$TABLE_NAME\""
echo "  region         = \"$REGION\""
echo
echo "And in each environment's backend.tf encryption block:"
echo "  kms_key_id = \"$KMS_KEY_ID\""
echo "  region     = \"$REGION\""
echo
echo "Deployer role ARN (for CLI profile + GitHub Actions):"
echo "  $ROLE_ARN"
echo
echo "Local AWS CLI profile (~/.aws/config):"
echo "  [profile conflow-tofu-deployer]"
echo "  role_arn = $ROLE_ARN"
echo "  source_profile = <your-iam-user-profile>"
echo "  region = $REGION"
echo
echo "GitHub Actions (in workflow YAML):"
echo "  - uses: aws-actions/configure-aws-credentials@v4"
echo "    with:"
echo "      role-to-assume: $ROLE_ARN"
echo "      aws-region: $REGION"
