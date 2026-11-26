# Module: object-storage

## Purpose

A private S3 bucket for card images. Nothing can read from it directly;
public access is served exclusively through CloudFront's Origin Access
Control (OAC). The API and worker write to it via IAM task-role
credentials (no access keys), and the OAC bucket policy that grants
CloudFront read access lives in `infra/storage.tf`, not in this module,
to avoid a circular dependency with `modules/cdn`.

## Why the OAC policy is not here

Both `modules/object-storage` and `modules/cdn` would need each other's
outputs if the bucket policy were defined inside either module:

- The bucket policy needs the CloudFront distribution's ARN (from
  `modules/cdn`).
- The CDN origin config needs the bucket's regional domain name (from
  this module).

Putting the policy in either module creates a cycle. Instead,
`infra/storage.tf` assembles both sides from the two modules' outputs,
keeping each module independently reusable.

## Resources

### `aws_s3_bucket.this` (bucket.tf)

The bucket. Deliberately minimal: just a name. All behaviour
(encryption, versioning, access controls) is split into dedicated
sub-resources below, following AWS's recommended pattern of one
`aws_s3_bucket_*` resource per concern.

### `aws_s3_bucket_versioning.this` (bucket.tf)

Object versioning, off by default (`var.versioning_enabled = false`).
When enabled, every overwrite keeps the previous version, allowing
recovery of replaced images. Adds storage cost proportional to the
number of overwrites.

### `aws_s3_bucket_server_side_encryption_configuration.this` (security.tf)

Server-side encryption with **SSE-S3 (`AES256`)**: AWS-managed keys,
automatic, no KMS costs, no key management. Every object written to the
bucket is encrypted at rest.

### `aws_s3_bucket_public_access_block.this` (security.tf)

All four public-access toggles set to `true`:

| Setting | Effect |
|---------|--------|
| `block_public_acls` | Rejects PUT requests that include a public ACL |
| `block_public_policy` | Rejects bucket policies that grant public access |
| `ignore_public_acls` | Ignores any existing public ACLs on the bucket |
| `restrict_public_buckets` | Restricts cross-account access to the bucket |

This is defence-in-depth. The card images are meant to be publicly
viewable, but only through CloudFront's OAC. Even if someone
misconfigures a bucket policy to grant public access, the public access
block prevents it from taking effect.

## How images reach the public (wired in `infra/storage.tf`)

```
                                    ┌────────────────────┐
  User browser ──► CloudFront ──►   │  S3 bucket (private)│
                   (OAC signed)     └────────────────────┘
                                           ▲
                                           │ s3:PutObject
                                    ┌──────┴─────────────┐
                                    │  API / Worker task  │
                                    │  (IAM task role)    │
                                    └────────────────────┘
```

Two IAM policy documents are assembled at the `infra/` layer:

1. **OAC bucket policy** (`aws_s3_bucket_policy.cards`) — allows
   `s3:GetObject` from `cloudfront.amazonaws.com`, scoped to this
   specific distribution's ARN via a `StringEquals` condition on
   `AWS:SourceArn`. No other CloudFront distribution (or any other
   principal) can read from the bucket.

2. **Task-role policy** (`data.aws_iam_policy_document.cards_bucket_access`)
   — allows `s3:GetObject`, `s3:PutObject`, `s3:DeleteObject` on bucket
   objects. Attached to the API's and worker's task roles via
   `task_role_policy_json`. This replaces `S3_ACCESS_KEY` /
   `S3_SECRET_KEY` entirely on AWS. The app's `MinioImageStore` falls
   back to the SDK's default credential chain (which picks up the task
   role on Fargate) when those env vars are unset.

## Outputs

- **`bucket_id`** — the bucket name. Used by `infra/storage.tf` to
  attach the bucket policy.
- **`bucket_arn`** — used in both the OAC policy (scoping `GetObject` to
  this bucket's objects) and the task-role policy (scoping write access).
- **`bucket_regional_domain_name`** — the bucket's region-specific
  hostname (e.g. `conflow-staging-cards.s3.eu-west-1.amazonaws.com`).
  Used by `modules/cdn` as the CloudFront origin domain. The regional
  form avoids the temporary redirect that the global `s3.amazonaws.com`
  endpoint returns for buckets outside `us-east-1`.

## Variables

- **`name`** — must be globally unique across all of AWS. Should include
  the environment and something unique (e.g.
  `conflow-staging-cards`).
- **`versioning_enabled`** — defaults to `false`. Enable for production
  if card images cannot be re-rendered and overwrite recovery is needed.

## Trade-offs accepted

- **No lifecycle rules** — old card images are never automatically
  deleted or transitioned to cheaper storage classes (Infrequent Access,
  Glacier). Fine while the bucket is small. Worth adding if storage
  costs grow.
- **No versioning by default** — overwritten images are gone. Acceptable
  because card images are generated by the worker and can be re-rendered
  from the database content.
- **SSE-S3, not SSE-KMS** — no customer-managed key. Simpler and no KMS
  costs, but no key rotation control or audit trail of which principal
  decrypted which object.
- **OAC policy lives outside the module** — this module is simpler and
  reusable, but understanding the full access model requires reading
  `infra/storage.tf` alongside it.

## Where it breaks / how to improve

- **No CORS configuration** — if the frontend ever needs to fetch images
  directly from S3 (bypassing CloudFront, e.g. during local
  development), CORS headers would need to be added. Currently not
  needed because all image URLs go through CloudFront.
- **No cross-region replication** — single-region bucket. Replication to
  another region would protect against a regional S3 outage but adds
  cost and complexity disproportionate to the current workload.
- **Bucket name collision** — S3 bucket names are globally unique. If
  the chosen name is already taken by another AWS account, creation
  fails. Including an account ID or random suffix in the name avoids
  this.
- **No intelligent-tiering** — all objects stay in S3 Standard. For
  images that are rarely accessed after the first few days,
  S3 Intelligent-Tiering would automatically move them to cheaper access
  tiers with no retrieval penalty.
