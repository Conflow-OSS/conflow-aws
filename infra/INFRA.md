# Infra layer

The `infra/` directory is the **wiring layer**: it instantiates every
module, connects their outputs to each other's inputs, and defines
resources that sit between modules (like the S3 bucket policy that
references both the CDN and object-storage modules). Each `.tf` file
groups resources by concern.

For module-internal details (resource configs, reasoning, trade-offs),
see the `MODULE.md` in each module's directory. This document covers
why each file exists, what it wires, and the decisions made at this
layer.

---

## `locals.tf`

Shared computed values referenced throughout the other files.

### `data.aws_caller_identity.current`

Fetches the current AWS account ID at plan time. Used to generate a
globally unique S3 bucket name without manual coordination.

### Service names

`bff_name`, `api_name`, `worker_name` — all prefixed with `var.name`
(e.g. `conflow-staging-api`). Referenced throughout: ECS service names,
IAM role prefixes, security group names, CloudWatch alarm dimensions.

### `cards_bucket_name`

`${var.name}-cards-${account_id}`. Appending the account ID guarantees
S3 global uniqueness automatically.

### `entrypoint_prelude`

A shell command chain prepended to both the API and worker containers'
entrypoints. Starts with `set -euo pipefail` so any failure (bad
command, unset variable, broken pipe) exits immediately with the error
visible in CloudWatch logs.

Solves three Fargate-specific problems that don't exist in local dev:

1. **Vertex service-account key** — the app expects
   `GOOGLE_APPLICATION_CREDENTIALS` pointing at a file. On Fargate
   there's no mounted volume; the key arrives as a secret-sourced env
   var, so the prelude writes it to `/tmp/vertex-key.json`. *(Planned
   replacement: GCP Workload Identity Federation eliminates the key
   entirely; the prelude would write a credential config JSON instead,
   which contains no secrets.)*
2. **`DATABASE_URL` assembly** — RDS's `manage_master_user_password =
   true` means OpenTofu never sees the password. `DB_PASSWORD` is
   injected from Secrets Manager; the prelude assembles the full
   `postgres://user:pass@host:port/db` connection string.
3. **`REDIS_URL` assembly** — same pattern. The AUTH token is a
   write-only argument (never in state). The prelude assembles
   `rediss://:token@host:port` (`rediss://` for TLS; ioredis enables
   TLS automatically from the scheme).

### `api_command` / `worker_command`

Container `CMD` overrides. `exec` replaces the shell with the Node
process so SIGTERM (from ECS during shutdown/deploy) reaches Node
directly for graceful shutdown, not the intermediate shell. The worker
runs `index-sqs.js` specifically, committing to the SQS + Valkey
pub/sub backend (see `aws-architecture.md`).

### Trade-offs

- **Shell entrypoint** — fragile; a typo breaks the container. A
  dedicated `docker-entrypoint.sh` would be more maintainable.
  `set -euo pipefail` mitigates silent failures but doesn't eliminate
  the fragility.
- **Secrets in env vars** — `DB_PASSWORD`, `REDIS_AUTH_TOKEN`, and
  `VERTEX_SERVICE_ACCOUNT_KEY` are environment variables inside the
  container. Standard for Fargate (each task has an isolated
  filesystem/network namespace), but visible via `/proc/1/environ` if
  the container is compromised. Upgrade path: app-level retrieval from
  Secrets Manager at startup (secrets stay in memory only, never in
  env).
- **`/tmp/vertex-key.json`** — world-readable, persists for the
  container's lifetime. Eliminated once WIF is implemented.

### Where it breaks

- **Prelude references a missing secret** — if ECS fails to inject a
  secret (wrong ARN, deleted secret), `set -u` catches the unset
  variable and the container exits with a clear error in CloudWatch
  logs.
- **Vertex key on disk** — stale if key rotation happens without
  container restart. Not a concern on Fargate (tasks are ephemeral) and
  eliminated by WIF.

---

## `variables.tf`

Every variable the infra module accepts, organized by section. Variables
without defaults must be set in tfvars; variables with defaults can be
overridden per environment.

### Secret variables pattern

All secrets follow the same write-only pattern (see
`modules/elasticache-redis/MODULE.md` for the full explanation):

- **`ephemeral = true`** — value exists only during the apply run; not
  persisted in plan files.
- **`sensitive = true`** — value is redacted from CLI output.
- Paired with a `*_version` counter (e.g. `api_token` +
  `api_token_version`). Because write-only arguments are never stored
  in state, OpenTofu has nothing to diff against. Bumping the version
  number signals "re-apply this secret."

Two version counters cover all secrets:

- **`api_token_version`** — for `api_token` alone (rotated
  independently since it's the internal BFF-to-API auth).
- **`external_credentials_version`** — for the batch of external API
  keys (`voyage_api_key`, `imejis_api_key`,
  `vertex_service_account_key`, `redis_auth_token`). Grouped because
  they're stored in a single Secrets Manager secret (see `secrets.tf`).
- **`github_pat_version`** — for `github_pat` + `github_username` (ECR
  pull-through cache auth).

### Notable defaults

| Variable | Default | Why |
|----------|---------|-----|
| `bff_cpu` / `bff_memory` | 256 / 512 | BFF is a lightweight proxy + static file server |
| `api_cpu` / `api_memory` | 256 / 512 | API is I/O bound (DB queries, queue enqueue), not CPU bound |
| `worker_cpu` / `worker_memory` | 512 / 1024 | Worker does heavier work (LLM calls, image rendering) |
| `worker_min_count` | 1 | Always one worker running (the on-demand base in the capacity strategy) |
| `rds_instance_class` | `db.t4g.micro` | Smallest Graviton instance; sufficient for staging |
| `rds_deletion_protection` | `true` | Safe default; staging overrides to `false` |
| `rds_skip_final_snapshot` | `false` | Safe default; staging overrides to `true` |
| `waf_challenge_limit` / `waf_block_limit` | 200 / 400 | See `modules/waf/MODULE.md` for threshold rationale |

### `app_environment`

A `map(string)` for non-secret app config (`MODEL_CHANNEL`, `MODEL_ID`,
`VERTEX_PROJECT`, `VERTEX_LOCATION`, `LLM_TIMEOUT_MS`, etc.). These
stay as plain env vars (not Secrets Manager) because they're not
sensitive and changing them doesn't require a secret rotation cycle.

### `vertex_service_account_key`

Marked with a note referencing the planned WIF replacement. Once WIF is
implemented, this variable and its version counter are removed entirely.

### Trade-offs

- **Grouped secret rotation** — `external_credentials_version` rotates
  all four external keys at once, even if only one changed. Simpler
  than four separate counters, but means an unnecessary re-apply for
  unchanged secrets. Acceptable because re-applying an unchanged
  write-only value is a no-op on the AWS side.
- **No validation blocks** — no `validation {}` on any variable.
  Invalid values (e.g. `az_count = 0`, `bff_cpu = 100`) are caught by
  the AWS API at apply time, not at plan time. Adding validations would
  give earlier feedback.

---

## `versions.tf`

Declares the three providers this layer needs, with no version
constraints (pinned in each environment's root `versions.tf` only, so
there's one source of truth).

- **`aws`** with `configuration_aliases = [aws.us_east_1]` — the
  default AWS provider handles the main region; the alias is passed
  through to `modules/dns` (ACM certificates must be in `us-east-1`)
  and `modules/cdn` → `modules/waf` (CloudFront-scoped WAF ACLs must
  be in `us-east-1`). Every layer in the chain declares the alias.
- **`cloudflare`** — used directly in `infra/cdn.tf` for the
  domain-to-CloudFront CNAME, and passed through to `modules/dns` for
  the certificate validation CNAME.
- **`random`** — used in `infra/secrets.tf` for generating the secret
  header value (the CloudFront-to-ALB proof-of-origin header).

---

## `network.tf`

Instantiates `modules/network`. Pure pass-through: `var.name`,
`var.vpc_cidr`, `var.az_count`, `var.single_nat_gateway` are forwarded
directly. No resources or wiring at this layer.

The module's outputs (`vpc_id`, `public_subnet_ids`,
`private_subnet_ids`) are consumed by almost every other file in
`infra/`: ALB (public subnets), ECS services (private subnets), RDS
(private subnets), ElastiCache (private subnets), RDS Proxy (private
subnets).

See `modules/network/MODULE.md` for VPC, subnet, NAT, and S3 endpoint
details.

---

## `secrets.tf`

Two Secrets Manager secrets, split by reader, not one shared secret.

### `aws_secretsmanager_secret.api_token` + version

The BFF-to-API bearer token. Read by both the BFF and API containers
(injected as `API_TOKEN` env var by ECS).

- **`secret_string_wo`** — write-only argument. The value is sent to
  the Secrets Manager API but never stored in OpenTofu state.
- **`secret_string_wo_version`** — the rotation signal. Bump
  `api_token_version` in tfvars to re-apply.
- Separate from the external credentials because it rotates on a
  different cadence (internal auth token, not an external API key) and
  because only the BFF and API need it, not the worker.

### `aws_secretsmanager_secret.external_api_credentials` + version

A single JSON blob containing four keys:

| Key | Consumer | Purpose |
|-----|----------|---------|
| `VOYAGE_API_KEY` | API + Worker | Voyage embedding model |
| `IMEJIS_API_KEY` | Worker | Imejis card image generation |
| `VERTEX_SERVICE_ACCOUNT_KEY` | API + Worker | GCP Vertex AI (replaced by WIF later) |
| `REDIS_AUTH_TOKEN` | API + Worker | ElastiCache Valkey AUTH |

Grouped into one secret because:

1. They share the same readers (API and worker containers).
2. Secrets Manager charges per secret ($0.40/month each), not per key
   inside a JSON blob.
3. They share one version counter (`external_credentials_version`),
   keeping the rotation interface simple.

ECS injects individual keys from this JSON blob using the
`secret_name:json_key` syntax in the task definition's `secrets` block
(see `ecs-service-api.tf` and `ecs-service-worker.tf`).

### Why write-only instead of out-of-band `put-secret-value`?

The original plan (in `IaC.md`) was to create empty secrets with
OpenTofu and populate them out-of-band via `aws secretsmanager
put-secret-value`. Write-only arguments (OpenTofu 1.11+) replaced this:
the value flows through `tofu apply` like any other attribute but is
never written to state or plan files. This keeps secret management in
the same `tofu apply` workflow instead of a separate manual step.

### Trade-offs

- **JSON blob grouping** — rotating one key re-applies all four. A
  no-op on the AWS side for unchanged values, but means you can't
  verify which specific key changed from the Secrets Manager version
  history (the whole blob is replaced).
- **`VERTEX_SERVICE_ACCOUNT_KEY` is temporary** — once WIF is
  implemented, this key is removed from the blob and
  `vertex_service_account_key` is removed from `variables.tf`.

### Where it breaks

- **Secret deletion outside OpenTofu** — if someone deletes a secret
  via the AWS console, the next `tofu apply` fails because the secret
  resource still exists in state. Fix: `tofu state rm` the orphaned
  resource, then re-apply to recreate.
- **Version counter not bumped** — if the secret value changes in
  tfvars but the version counter is not bumped, OpenTofu sees no diff
  and skips the apply. The old value stays in Secrets Manager.

---

## `alb.tf`

Creates the ALB and the secret header that proves requests came through
this specific CloudFront distribution.

### `data.aws_ec2_managed_prefix_list.cloudfront`

Looks up AWS's managed prefix list of all CloudFront edge IP ranges.
Used in the ALB's security group ingress to allow traffic only from
CloudFront, not the public internet. But this alone isn't enough: it
proves the request came through *some* CloudFront distribution (any AWS
customer's), not necessarily ours.

### `random_id.alb_required_header`

A 32-byte random hex value generated once at first apply and stored in
state. Combined with the header name `X-Conflow-Origin-Verify` in the
`alb_required_header` local.

This value is safe in state because: (1) the state backend requires
assuming the OpenTofu IAM role, which only specific IAM principals are
allowed to assume; (2) the S3 backend uses native OpenTofu state
encryption with a KMS key, so even with `s3:GetObject` permission on
the bucket, the file is ciphertext without the KMS decryption key;
(3) S3 server-side encryption (SSE) adds a further at-rest layer on
disk. Three layers: IAM restricts who can reach the file, state
encryption makes the file content opaque, and SSE covers the physical
storage.

This is not a credential (nothing with legitimate access needs to know
it); it's a shared value between the ALB listener rule (which checks
for it) and the CloudFront origin config (which injects it on every
forwarded request).

### `module.alb`

Instantiates `modules/alb` with:

- **`internal = false`** — the ALB is internet-facing (public subnets).
  CloudFront connects to it over the public internet, not via VPC
  peering or PrivateLink. The security group + secret header ensure
  only this CloudFront distribution can reach it.
- **`allowed_prefix_list_ids`** — the CloudFront managed prefix list.
  No CIDR-based ingress.
- **`required_header`** — the secret header object. The module's
  listener rule checks for this header and returns 403 for requests
  without it.
- **One target group (`bff`)** — routes to the BFF's Fargate tasks on
  `bff_container_port` (default 4000). Health check on `/` (the SPA's
  `index.html`).
- **One listener (HTTP:80)** — CloudFront connects on HTTP (see
  `modules/cdn/MODULE.md` for why `origin_protocol_policy = "http-only"`
  is safe). No HTTPS listener on the ALB because TLS terminates at
  CloudFront.

### Trade-offs

- **Health check on `/`** — returns the SPA's `index.html`, which
  always succeeds if the BFF is running. A dedicated `/healthz`
  endpoint that checks downstream connectivity (can the BFF reach the
  API?) would be more precise, but `/` is sufficient for "is the
  process alive."
- **Secret header in state** — the random value is in the state file,
  but protected by three layers (IAM role assumption, OpenTofu state
  encryption, S3 SSE). Acceptable for a proof-of-origin header.

### Where it breaks

- **Header rotation** — changing the header requires coordinated
  updates to both the ALB listener rule and the CloudFront origin
  config in the same apply. A `random_id` only regenerates if tainted
  or if `byte_length` changes, so rotation is a manual
  `tofu taint random_id.alb_required_header` followed by `tofu apply`.

---

## `cluster.tf`

Instantiates `modules/ecs-cluster`. Pure pass-through: only `var.name`
is forwarded.

### What the module creates

One ECS cluster shared by all three services (BFF, API, worker). The
module registers both `FARGATE` and `FARGATE_SPOT` as capacity
providers on the cluster, but sets no cluster-level default strategy.
Each service picks its own mix via `capacity_provider_strategy` in
`modules/ecs-service` (e.g. the worker uses base=1 on-demand + weight=4
Spot; the BFF and API run pure on-demand).

Container Insights is enabled by default (`enable_container_insights =
true`), which sends per-task CPU, memory, network, and storage metrics
to CloudWatch at 1-minute granularity. This is the data source for the
ECS alarms defined in `alerting.tf`.

### Why one cluster, not three

ECS clusters are a logical grouping, not a resource boundary. Services
in the same cluster share nothing at runtime (each task gets its own
Fargate VM). A single cluster keeps the ECS console, CloudWatch
dashboards, and IAM policies simpler — one cluster ARN to reference
everywhere instead of three.

### Trade-offs

- **Container Insights cost** — charges per monitored task per month.
  Acceptable for staging (few tasks); worth reviewing at scale if the
  worker autoscales to many concurrent tasks.
- **No cluster-level default strategy** — if a future service omits
  `capacity_provider_strategy`, ECS falls back to FARGATE (on-demand).
  Acceptable because every service module sets the strategy explicitly.

See `modules/ecs-cluster/MODULE.md` for resource-level details.

---

## `dns.tf`

Instantiates `modules/dns` with the `us-east-1` provider alias,
`var.domain_name`, and `var.cloudflare_zone_id`.

### What it wires

The module's single output (`certificate_arn`) flows into `modules/cdn`
via `cdn.tf`. The provider pass-through chain
(`environments/staging/main.tf` → `infra/` → `modules/dns`) is
required because ACM certificates consumed by CloudFront must be in
`us-east-1`, regardless of the stack's main region.

No resources are defined at this layer — the module handles everything
(certificate request, Cloudflare validation CNAME, validation waiter).

The domain-to-CloudFront CNAME (`staging.conflow.app → d111xyz.
cloudfront.net`) lives in `cdn.tf`, not here. This avoids a circular
dependency:

1. `modules/dns` outputs `certificate_arn`.
2. `modules/cdn` consumes `certificate_arn` to create the CloudFront
   distribution.
3. The CNAME record needs `distribution_domain_name`, which is an
   output of `modules/cdn`.

If the CNAME were inside `modules/dns`, then `modules/dns` would need
an input from `modules/cdn` (the distribution domain), while
`modules/cdn` already needs an input from `modules/dns` (the
certificate ARN). OpenTofu cannot resolve this: module A depends on
module B's output, and module B depends on module A's output — neither
can plan first. Placing the CNAME at the infra layer, where both
outputs are already available, breaks the cycle.

See `modules/dns/MODULE.md` for the certificate lifecycle, provider
chain diagram, and why the validation records must never be deleted.

---

## `ecr.tf`

Sets up an ECR pull-through cache for GHCR (GitHub Container Registry).
No module — these resources live directly in the infra layer because
they're a one-off wiring concern, not a reusable pattern.

### Why a pull-through cache exists

The original plan was to pull the app image directly from GHCR's public
registry. Two problems with that:

1. **NAT cost** — Fargate tasks run in private subnets, so every image
   pull routes through the NAT gateway. NAT charges $0.045/GB of data
   processed. Every task startup (new deploy, scaling event, Spot
   replacement) pulls the full image. With a ~200–400MB image across
   three services, this adds up fast, especially the worker which
   scales horizontally and uses Spot (replacements are frequent).

2. **Rate limits** — GHCR applies anonymous pull rate limits (similar
   to Docker Hub's 100 pulls/6h for unauthenticated users). Even with
   authentication, high-frequency pulls from the same IP (the NAT
   gateway's) risk hitting limits during rapid scaling events.

The pull-through cache solves both: ECR fetches the image once from
GHCR and caches it locally. Every subsequent pull is served from ECR.

This works together with the **S3 Gateway VPC Endpoint** in
`modules/network/endpoints.tf`. ECR stores image layers in S3
internally. The gateway endpoint routes ECR's S3 traffic directly from
the private subnets to S3 over AWS's internal network, bypassing NAT
entirely. So the data path for a cached image pull is:
`Fargate task → ECR API (via NAT, tiny metadata) → S3 (via gateway
endpoint, bulk layer data, free)`. The expensive blob transfers never
touch NAT.

### `aws_secretsmanager_secret.ghcr_credentials` + version

GHCR requires authentication for pull-through caching, even for public
images (unlike ECR Public, Quay, or the Kubernetes registry). The
secret stores a `{username, accessToken}` JSON blob — AWS's required
format, not a Conflow convention.

- **`name = "ecr-pullthroughcache/ghcr"`** — AWS requires this exact
  `ecr-pullthroughcache/` prefix. The ECR console only shows secrets
  under it, and the pull-through cache rule expects a secret there.
- **`secret_string_wo` + `secret_string_wo_version`** — same write-only
  pattern as `secrets.tf`. The GitHub PAT is never stored in state.
  Bump `github_pat_version` in tfvars to rotate.

### `aws_ecr_pull_through_cache_rule.ghcr`

Maps the `ghcr` repository prefix to `ghcr.io`. When ECS pulls
`<account>.dkr.ecr.<region>.amazonaws.com/ghcr/<org>/<image>:<tag>`,
ECR checks its cache first; on a miss, it authenticates to GHCR with
the secret above, fetches the image, and stores it locally.

### `data.aws_iam_policy_document.ecr_pull_through_cache`

The two IAM actions the pull-through cache needs beyond what
`AmazonECSTaskExecutionRolePolicy` already grants:

- **`ecr:CreateRepository`** — the first pull auto-creates the cached
  repository under `ghcr/*`.
- **`ecr:BatchImportUpstreamImage`** — the actual fetch from GHCR into
  the local cache.

Scoped to `arn:aws:ecr:*:<account>:repository/ghcr/*` so the role can
only create/import within the pull-through prefix. This policy is
attached to each service's **execution role** (via
`execution_role_policy_json`), not the task role, because
`CreateRepository` and `BatchImportUpstreamImage` are exercised by the
ECS agent during image pull, not by the running container.

### Trade-offs

- **PAT-based auth** — a GitHub PAT (classic or fine-grained) with
  `read:packages` scope. Must be rotated manually before expiry. A
  GitHub App installation token would auto-rotate but adds complexity
  for a single pull-through rule.
- **No lifecycle policy** — cached images accumulate indefinitely in
  ECR. Adding an `aws_ecr_lifecycle_policy` on the `ghcr/*`
  repositories to expire untagged or old images would control storage
  costs.

### Where it breaks

- **PAT expires** — if the GitHub PAT expires without rotation, the
  first pull after the ECR cache evicts the image fails. Existing
  cached images continue to work until ECR's own cache expires them.
- **Secret deletion** — same risk as `secrets.tf`: deleting the secret
  outside OpenTofu leaves a dangling reference in the cache rule.

---

## `ecs-service-api.tf`

Instantiates `modules/ecs-service` for the API server.

### Image and entrypoint

Uses `var.server_image` (the same image as the worker — both are built
from `packages/server/Dockerfile`) with `local.api_command` as the
command override. The command runs the entrypoint prelude (see
`locals.tf`) then `exec`s into `node dist/api/server.js`.

### Networking

Runs in private subnets. Not fronted by the ALB directly — instead
exposed to the BFF via **Service Connect** (`port_name = "api"`), which
registers the service under its name in the Cloud Map namespace so the
BFF can reach it at `http://<api-name>:<port>`. Only the BFF's security
group is allowed in (`ingress_security_group_ids`).

Service Connect was chosen over an internal ALB because the API has
exactly one caller (the BFF). 

An internal ALB would add ~$16–22/month
(the fixed hourly cost alone is ~$16.43/month in us-east-1) for load balancing that ECS already handles via the service's
built-in task placement and health checks. 

Service Connect gives
service-to-service DNS resolution, automatic retries, and per-request
metrics (RequestCount, HTTPCode_Target_*) at no additional cost — it
runs as an Envoy sidecar inside the existing Fargate task.

### Autoscaling

Two target-tracking policies run simultaneously:

1. **CPU at 60%** — catches compute-bound load.
2. **Service Connect `RequestCount`** at 1000 — catches request-heavy
   load even when CPU stays low (I/O-bound endpoints like DB queries).

Both fire independently; whichever wants more tasks wins. This is
intentional, not redundant — CPU alone would miss I/O-heavy traffic,
and request count alone would miss CPU-heavy operations.

### Secrets

Six secrets injected by the execution role at container start:

| Env var | Source | Purpose |
|---------|--------|---------|
| `API_TOKEN` | `api_token` secret | BFF-to-API bearer auth |
| `DB_PASSWORD` | RDS managed secret (`:password::`) | Assembled into `DATABASE_URL` by prelude |
| `VOYAGE_API_KEY` | External credentials blob | Voyage embedding model |
| `IMEJIS_API_KEY` | External credentials blob | Imejis card rendering |
| `VERTEX_SERVICE_ACCOUNT_KEY` | External credentials blob | GCP Vertex AI (temporary, replaced by WIF) |
| `REDIS_AUTH_TOKEN` | External credentials blob | ElastiCache AUTH |

The `:key::` suffix syntax tells ECS to extract a specific JSON key
from the secret, so each env var gets only its own value, not the
entire blob.

### Environment variables

Non-secret config merged from `var.app_environment` (model IDs, Vertex
project/location, timeouts) plus service-specific values:

- **`API_HOST = "0.0.0.0"`** — overrides the app's default
  `127.0.0.1`. Required because Service Connect's sidecar proxy
  connects to the container from outside, not from localhost.
- **`JOB_BACKEND = "sqs"` + `SQS_QUEUE_URL`** — commits to the SQS
  backend.
- **`DB_HOST` = proxy endpoint** — the API connects through RDS Proxy,
  not directly to the RDS instance.
- **`IMAGE_STORE = "minio"` + S3 config** — the app's
  `MinioImageStore` works with any S3-compatible backend. `S3_PUBLIC_READ
  = "false"` because the bucket is private behind CloudFront OAC.

### IAM (task role)

`task_role_policy_json` merges two policies from `queue.tf`:

- **`cards_bucket_access`** — `s3:PutObject`, `s3:GetObject`,
  `s3:DeleteObject` on the cards bucket.
- **`api_queue_access`** — `sqs:SendMessage`,
  `sqs:GetQueueAttributes` on the job queue.

The pull-through cache policy is on the **execution role** (via
`execution_role_policy_json`), not merged here.

### Trade-offs

- **Single target group, no direct ALB** — the API is only reachable
  via Service Connect from the BFF. If a future need arises for direct
  API access (e.g. webhooks from external services), it would need its
  own ALB target group or a separate listener rule.
- **`IMAGE_STORE = "minio"`** — depends on the pending
  `MinioImageStore` fix for optional credentials and correct path
  handling (see `IaC.md`).

See `modules/ecs-service/MODULE.md` for the service module's internals
(task definition, security group, autoscaling resources).

---

## `ecs-service-bff.tf`

Instantiates `modules/ecs-service` for the BFF (backend-for-frontend)
web server.

### Image and entrypoint

Uses `var.webserver_image` — a separate image from the API/worker,
built from `packages/web/Dockerfile`. No command override (`command`
defaults to null), so the image's own `CMD` runs.

### Networking

Runs in private subnets behind the ALB (`load_balancer` points at the
`bff` target group from `alb.tf`). Only the ALB's security group is
allowed in. The BFF joins the Service Connect namespace as a
**client-only** participant (no `port_name`): it doesn't expose itself
to other services, it only needs to resolve the API's name to forward
`/api/*` requests.

### How the BFF routes requests

The BFF is an Express server (`packages/web/server/index.ts`) that
does two things:

1. **`/api/*` → API service** — proxied to `BACKEND_URL` (the API's
   Service Connect address). `/api/health` maps to `/health`;
   everything else under `/api/*` maps to `/v1/*`.
2. **Everything else → static files** — serves the React build from
   `dist/`, with SPA fallback (any non-file request returns
   `index.html`).

This is why CloudFront's default `/*` cache behavior works: static
assets (JS, CSS, images) are cacheable at the edge, and `/api/*` is
excluded by its own no-cache behavior.

### Autoscaling

Two target-tracking policies, same pattern as the API:

1. **CPU at 60%** — catches compute-bound load (unlikely for a proxy,
   but covers edge cases like SSR if added later).
2. **ALB request count at 1000** — the primary scaling signal. Uses
   `resource_label` to scope to this specific target group.

### Secrets

One secret: `API_TOKEN` — the bearer token the BFF sends on every
proxied request to the API. Must match the API's own copy exactly.

### Environment variables

Minimal — only two:

- **`PORT`** — the container port the Express server listens on.
- **`BACKEND_URL`** — `http://<api-service-name>:<api-port>`,
  assembled from the API service module's `service_name` output and
  `var.api_container_port`. This is the Service Connect DNS name, not
  an ALB endpoint.

No `app_environment` merge — the BFF doesn't need model IDs, Vertex
config, or any other app-level settings. It's a pure proxy + static
server.

### IAM

No task role policy — the BFF's running container makes no AWS SDK
calls (it proxies to the API, it doesn't talk to S3/SQS/RDS directly).
The pull-through cache policy is on the execution role only.

### Trade-offs

- **Health check on `/`** — returns `index.html`, which succeeds if
  the BFF process is alive. A `/healthz` endpoint that also checks the
  API (is `BACKEND_URL` reachable?) would be more precise, but `/`
  answers the question the ALB actually needs: "can this task serve
  traffic?"

See `modules/ecs-service/MODULE.md` for the service module's internals.

---

## `ecs-service-worker.tf`

Instantiates `modules/ecs-service` for the background job worker.

### Image and entrypoint

Same image as the API (`var.server_image`), different command:
`local.worker_command` runs the entrypoint prelude then `exec`s into
`node dist/worker/index-sqs.js` — the SQS + Valkey pub/sub backend
specifically, not the BullMQ backend.

### Capacity provider strategy

The only service that uses Spot:

```
FARGATE      → base = 1, weight = 1  (guaranteed floor)
FARGATE_SPOT → base = 0, weight = 4  (the rest, ~80%)
```

`base = 1` on FARGATE guarantees at least one on-demand task stays up
even during a Spot capacity crunch. Fargate does not auto-replace
interrupted Spot tasks with on-demand — without the base, a Spot
drought leaves the worker at zero capacity.

Spot is safe here because the job handler is idempotent and resumable.
A Spot reclamation is the same class of event as a queue redelivery:
the claim+lease model and per-step checkpointing handle both. If that
app-layer resumability ever regresses, Spot stops being safe.

### `stop_timeout = 30`

Explicitly set to Fargate's platform default (30s). The worker's own
`SHUTDOWN_GRACE_MS` is 10s — on SIGTERM, it finishes the current
checkpoint, stops polling SQS, and exits. The 20s buffer covers edge
cases (slow checkpoint write, long GC pause).

### `container_port = 3000`

The worker runs no HTTP server. The ecs-service module requires a port
value, and this is harmless because `ingress_security_group_ids` is
empty — nothing can reach it.

### Networking

No `load_balancer`, no `service_connect`, no `ingress_security_group_ids`.
The worker only initiates outbound connections (Postgres via RDS Proxy,
Redis, Vertex AI, Voyage, Imejis). It never receives any.

### Autoscaling

One target-tracking policy:

- **SQS `ApproximateNumberOfMessagesVisible`** at target value 5 —
  scales on queue depth. This is a native CloudWatch metric published
  by SQS, not a custom Lambda poller. When messages back up beyond 5
  per task, Application Auto Scaling adds tasks; when the queue drains,
  it scales back to `min_count`.

No CPU-based policy — the worker's workload is I/O-bound (LLM API
calls, DB writes), not CPU-bound. Queue depth is the accurate signal.

### Secrets and environment

Same set as the API minus `API_TOKEN` (the worker doesn't authenticate
to the API). Same S3, DB, Redis, and SQS config. See `ecs-service-api.tf`
for the per-variable explanations.

### IAM (task role)

`task_role_policy_json` merges two policies from `queue.tf`:

- **`cards_bucket_access`** — S3 operations on the cards bucket.
- **`worker_queue_access`** — `sqs:ReceiveMessage`,
  `sqs:DeleteMessage`, `sqs:ChangeMessageVisibility`,
  `sqs:GetQueueAttributes`. Note: `SendMessage` is absent (only the
  API enqueues jobs).

### Trade-offs

- **Single autoscaling metric** — queue depth alone. If the worker
  starts doing CPU-heavy work (e.g. local image processing instead of
  Imejis), adding a CPU target-tracking policy would prevent overload.
- **No Service Connect** — the worker can't be health-checked by other
  services. Worker health is inferred from queue drain rate and the
  ECS task health status (running / stopped).
- **Spot dependency on app-layer resumability** — documented above.
  The infra is correct only as long as the app's claim+lease model
  holds.

See `modules/ecs-service/MODULE.md` for the service module's internals.

---

## `cdn.tf`

The edge layer: WAF, CloudFront, and the public DNS record. Three
resources, all wired at this layer to avoid module-to-module coupling.

### `module.waf`

Instantiates `modules/waf` with the `us-east-1` provider alias
(CloudFront-scoped WAF ACLs must be in `us-east-1`). Passes
`var.waf_challenge_limit` and `var.waf_block_limit` for the two-tier
rate limiting thresholds. The module's single output (`web_acl_arn`)
feeds into `module.cdn`.

### `module.cdn`

Instantiates `modules/cdn`. Wires together outputs from four other
files:

| Input | Source | Purpose |
|-------|--------|---------|
| `certificate_arn` | `module.dns` (from `dns.tf`) | HTTPS on the distribution |
| `alb_dns_name` | `module.alb` (from `alb.tf`) | Origin for `/*` and `/api/*` |
| `alb_required_header` | `local.alb_required_header` (from `alb.tf`) | Secret header injected on forwarded requests |
| `bucket_regional_domain_name` | `module.cards_bucket` (from `storage.tf`) | Origin for `/cards/*` |
| `web_acl_arn` | `module.waf` (above) | WAF association |

This is the most heavily cross-referenced module in the infra layer —
it consumes outputs from DNS, ALB, storage, and WAF. Keeping WAF as a
separate module call here (not nested inside `modules/cdn`) is the
decoupling fix: modules never import each other, the infra layer wires
them via variables.

### `cloudflare_dns_record.app`

The public CNAME that routes `var.domain_name` (e.g.
`staging.conflow.app`) to the CloudFront distribution's domain name.

Deliberately a standalone resource here, not inside `modules/dns` or
`modules/cdn`, to avoid a circular dependency:

- If placed in `modules/dns`: the module would need
  `distribution_domain_name` from `modules/cdn` as an input, but
  `modules/cdn` already needs `certificate_arn` from `modules/dns`.
  Neither module can plan first — `dns` waits on `cdn`'s output, `cdn`
  waits on `dns`'s output.
- If placed in `modules/cdn`: the module would own both the
  distribution and its DNS record, but it would need
  `var.cloudflare_zone_id` and the Cloudflare provider, pulling DNS
  concerns into what should be a pure CDN module.

At the infra layer, both `module.cdn.distribution_domain_name` and
`var.cloudflare_zone_id` are already available, so the CNAME can
reference them without introducing any inter-module dependency.

`proxied = false` — Cloudflare serves as a pure DNS resolver.
CloudFront + AWS WAF handle edge caching, TLS, and rate limiting.
`ttl = 300` (5 minutes) is a reasonable balance: fast enough for a
DNS-level failover if the distribution changes, low enough to not
flood Cloudflare's resolver cache.

### Trade-offs

- **WAF and CDN in the same file** — both are edge concerns and the
  WAF output feeds directly into CDN, so they're co-located. If WAF
  grows more complex (additional rule groups, IP sets), it may warrant
  its own `waf.tf` file at this layer.
- **Cloudflare unproxied** — no Cloudflare DDoS protection in the
  path. AWS WAF is the only edge defence. Acceptable for a
  single-stack architecture, but means there's no second layer to fall
  back on if CloudFront has issues.

See `modules/cdn/MODULE.md` for cache behaviors, origin config, and the
secret header mechanism. See `modules/waf/MODULE.md` for the two-tier
rate limiting rules.

---

## `database.tf`

The database layer: RDS Postgres, RDS Proxy, and database health
alarms. Three module calls that form a chain:
`API/Worker → RDS Proxy → RDS Postgres`.

### `module.rds_postgres`

Instantiates `modules/rds-postgres`. Security group ingress is locked
to `module.rds_proxy.security_group_id` only — the API and worker
cannot reach the instance directly, they must go through the proxy.

Passes through the sizing and lifecycle variables (`instance_class`,
`allocated_storage`, `max_allocated_storage`, `deletion_protection`,
`skip_final_snapshot`) so each environment can override them in tfvars.

Outputs consumed by other resources:

- **`identifier`** — used in alarm dimensions and by the proxy.
- **`master_user_secret_arn`** — the RDS-managed password in Secrets
  Manager, consumed by the proxy for authentication and by the API/
  worker containers (injected as `DB_PASSWORD`).
- **`port`**, **`database_name`** — passed as env vars to API/worker
  for `DATABASE_URL` assembly in the entrypoint prelude.

### `module.rds_alerting`

Instantiates `modules/alerting` with six CloudWatch alarms covering
the main RDS failure modes:

| Alarm | Metric | Threshold | Signal |
|-------|--------|-----------|--------|
| CPU | `CPUUtilization` | > 80% | Slow queries or undersized instance |
| Freeable memory | `FreeableMemory` | < ~122 MB | Connection growth or memory-heavy queries |
| Free storage | `FreeStorageSpace` | < ~1.86 GB | Data growth hitting autoscaling ceiling |
| Read latency | `ReadLatency` | > 20ms avg | Missing indexes or full table scans |
| Write latency | `WriteLatency` | > 20ms avg | Lock contention or heavy batch writes |
| Connections | `DatabaseConnections` | > 80 | Connection leak or proxy under pressure |

Each alarm's `alarm_description` includes a specific action to take
(which metric to check in Performance Insights, which tfvar to change),
so the on-call engineer seeing the Slack notification knows what to do
without reading this doc first.

### `module.rds_proxy`

Instantiates `modules/rds-proxy`. Two security groups are allowed in:
the API and the worker. The BFF is excluded — it talks to the API over
Service Connect, never directly to the database.

Wires:

- **`db_instance_identifier`** — which RDS instance to proxy.
- **`master_user_secret_arn`** — the proxy authenticates to RDS using
  the same managed secret. No separate proxy credentials to maintain.

The proxy's `endpoint` output is what the API and worker receive as
`DB_HOST` — they never see the instance's own endpoint.

### Trade-offs

- **No proxy alarms** — `module.rds_alerting` monitors the RDS
  instance, not the proxy. RDS Proxy emits its own CloudWatch metrics
  (`ClientConnections`, `DatabaseConnections`,
  `QueryDatabaseResponseLatency`). Adding proxy-specific alarms would
  catch connection pooling issues that the instance-level alarms miss.
- **Six alarms in one alerting module** — all share the same SNS topic.
  Slack notification routing is handled by the shared chatbot config in
  `chatbot.tf`. If database alarms become noisy, splitting into
  separate alerting instances (critical vs. warning) would route
  through different SNS topics and could target different Slack
  channels.

See `modules/rds-postgres/MODULE.md` for instance config and the
managed-password pattern. See `modules/rds-proxy/MODULE.md` for
connection pooling, IAM auth, and security group chaining.

---

## `queue.tf`

The job queue module and the IAM policies that grant the API and worker
their respective access to it.

### `module.sqs`

Instantiates `modules/sqs` with `var.queue_name`. The module creates
the main queue and its DLQ internally. Pure pass-through — no
additional wiring at this layer.

### IAM policy documents

Two separate policies, split by the principle of least privilege:

- **`api_queue_access`** — `sqs:SendMessage` +
  `sqs:GetQueueAttributes`. The API can only enqueue jobs and check
  queue status. It cannot receive, delete, or modify visibility.
- **`worker_queue_access`** — `sqs:ReceiveMessage`,
  `sqs:DeleteMessage`, `sqs:ChangeMessageVisibility`,
  `sqs:GetQueueAttributes`. The worker can poll, delete on completion,
  and extend visibility (the renewal loop), but cannot enqueue.

Both are scoped to the main queue's ARN only — neither can touch the
DLQ programmatically (DLQ redrive is a manual console/CLI operation).

### Merged task role policies

The ecs-service module accepts one `task_role_policy_json` per service.
Rather than changing that interface to accept a list, the SQS policies
are merged with the S3 cards-bucket policy (from `storage.tf`) using
`source_policy_documents`:

- **`api_task_role`** = `cards_bucket_access` + `api_queue_access`
- **`worker_task_role`** = `cards_bucket_access` + `worker_queue_access`

This is the central place where per-service task-role permissions are
assembled. If a new AWS service permission is needed (e.g. a future
Bedrock call), it gets merged here.

See `modules/sqs/MODULE.md` for queue config, the delete-on-failure
rationale, and the visibility timeout renewal flow.

---

## `redis.tf`

Instantiates `modules/elasticache-redis`. Single module call, no
additional resources at this layer.

### Wiring

- **Security groups** — only the API and worker are allowed in. The
  BFF is excluded (it doesn't use Redis; SSE pub/sub is handled by the
  API).
- **`node_type`** — passed through from `var.redis_node_type` so each
  environment can size independently.
- **`auth_token_wo` + `auth_token_wo_version`** — write-only AUTH
  token. Uses `var.external_credentials_version` as its version
  counter (grouped rotation with the other external credentials; see
  `variables.tf`).

### Role in the architecture

Redis is **pub/sub only** in this stack — it relays SSE events from the
worker (job progress) to the API (which streams them to the client).
The job queue is SQS, not Redis. This is why the module uses
`noeviction` as its eviction policy: there's no cached data to evict,
and evicting a pub/sub channel subscription would silently break the
SSE relay.

### `module.redis_alerting`

Instantiates `modules/alerting` with two CloudWatch alarms for manual
scaling decisions:

| Alarm | Metric | Threshold | Signal |
|-------|--------|-----------|--------|
| CPU | `EngineCPUUtilization` | > 80% | Hot pub/sub channels or unexpected connection growth |
| Memory | `DatabaseMemoryUsagePercentage` | > 80% | Unexpected key growth or large pub/sub backlogs |

Both use `EngineCPUUtilization` (not `CPUUtilization`) for CPU because
`EngineCPUUtilization` measures only the Valkey engine thread, while
`CPUUtilization` averages across all vCPUs (which masks single-threaded
bottlenecks on multi-vCPU nodes). Each alarm description includes
the specific tfvar to change (`redis_node_type`).

### Trade-offs

- **Vertical scaling is manual** — the alarms notify via Slack/email,
  but scaling up requires a human to change `redis_node_type` in tfvars
  and run `tofu apply`. No autoscaling equivalent exists for
  ElastiCache node types (unlike RDS storage autoscaling).
- **No connection count alarm** — `CurrConnections` is not monitored.
  With only two callers (API + worker) behind a fixed task count range,
  connection count is predictable. Worth adding if the service count
  grows.

See `modules/elasticache-redis/MODULE.md` for the replication group
config, the write-only auth token pattern, and the noeviction
rationale.

---

## `alerting.tf`

Queue health alarms. The DLQ alarm is the only alerting module defined
in this file — RDS and Redis alerting live alongside their respective
modules in `database.tf` and `redis.tf`.

### `module.queue_alerting`

Instantiates `modules/alerting` with one alarm:

| Alarm | Metric | Threshold | Signal |
|-------|--------|-----------|--------|
| DLQ depth | `ApproximateNumberOfMessagesVisible` | > 0 | A job exhausted all delivery attempts |

Any value above 0 means a job failed every one of its
`max_receive_count` deliveries and was moved to the dead-letter queue.

There is no "a few are fine" threshold for a DLQ — each message
represents a job that the system gave up on and needs human
investigation. 

The alarm evaluates in a single period
(`evaluation_periods = 1`) so notification is immediate.

The alarm description tells the on-call engineer the exact action:
inspect the DLQ messages, identify the failing job, fix the root cause,
then redrive.

---

## `chatbot.tf`

The Slack notification channel. One `modules/chatbot-slack` instance
wiring all alerting SNS topics to a single Slack channel.

### `module.chatbot_alerts`

Instantiates `modules/chatbot-slack` with all three SNS topic ARNs
(from `rds_alerting`, `redis_alerting`, and `queue_alerting`). 

AWS
Chatbot (Amazon Q Developer in chat applications) requires one
configuration per Slack channel per account, so all topics that target
the same channel must be listed in one config rather than creating
separate configs per alerting module.

This architecture separates the notification target (which Slack
channel receives alerts) from the alarm definition (what triggers and
at what threshold). 

The alerting modules create SNS topics and
CloudWatch alarms; this module subscribes a Slack channel to those
topics. 

To split by severity later (e.g. critical database alarms to
one channel, warning-level queue alarms to another), add another
`chatbot-slack` instance pointing to a different `slack_channel_id`
and reassign the topic ARNs.

### Trade-offs

- **All alarms in one channel** — no severity separation. As the
  number of alarms grows, noisy alerts (warnings) can bury critical
  ones. Splitting into separate channels per severity is a tfvars
  change plus one more module instance.
- **Email + Slack** — `alert_email` in each alerting module provides
  a redundant email notification path (requires manual SNS subscription
  confirmation on first apply). 
  Both channels receive all alarms at the
  same severity level.

---

## `service-connect.tf`

A single resource: `aws_service_discovery_http_namespace`. This is the
Cloud Map HTTP namespace that ECS Service Connect uses for
service-to-service DNS resolution.

Shared by two services:

- **API** (server) — registers itself under its service name so the
  BFF can resolve it at `http://<api-name>:<port>`.
- **BFF** (client-only) — joins the namespace to resolve the API's
  name, but exposes nothing of its own.

The worker does not participate — it has no Service Connect config
because nothing calls it and it doesn't call other ECS services
(it reaches Postgres, Redis, and external APIs directly).

This resource lives in its own file (not in `ecs-service-api.tf` or
`ecs-service-bff.tf`) because it's shared state referenced by both
services. The namespace ARN is passed to both via their
`service_connect.namespace_arn` input.

---

## `storage.tf`

The S3 cards bucket, its CloudFront OAC bucket policy, and the IAM
policy that grants the API and worker object-level access.

### `module.cards_bucket`

Instantiates `modules/object-storage` with `local.cards_bucket_name`
(which includes the account ID for global uniqueness). The module
creates a private bucket with public access fully blocked. No
lifecycle rules, no versioning — card images are immutable
(write-once, never updated), so versioning would only add storage
cost.

### `data.aws_iam_policy_document.cards_bucket_policy` + `aws_s3_bucket_policy.cards`

The OAC (Origin Access Control) bucket policy. Allows CloudFront to
`s3:GetObject` on objects in the bucket, scoped to this specific
distribution via `AWS:SourceArn`.

This policy lives here, not inside `modules/cdn` or
`modules/object-storage`, to avoid a circular dependency:

1. `modules/object-storage` outputs `bucket_regional_domain_name`.
2. `modules/cdn` consumes that output to create the CloudFront `/cards/*`
   origin.
3. The bucket policy needs `distribution_arn`, which is an output of
   `modules/cdn`, to scope the OAC condition (`AWS:SourceArn`).

If the bucket policy were inside `modules/object-storage`, the module
would need `distribution_arn` from `modules/cdn` as an input. But
`modules/cdn` already needs `bucket_regional_domain_name` from
`modules/object-storage`. Neither module can plan first — `cdn` waits
on `object-storage`'s output, `object-storage` waits on `cdn`'s output.

If the bucket policy were inside `modules/cdn`, the CDN module would
need `bucket_id` and `bucket_arn` as additional inputs just to attach a
policy to a resource it doesn't own, blurring module responsibility.

At the infra layer, both `module.cards_bucket.bucket_arn` and
`module.cdn.distribution_arn` are already available, so the policy can
reference them without introducing any inter-module dependency.

### `data.aws_iam_policy_document.cards_bucket_access`

The IAM policy granting `s3:GetObject`, `s3:PutObject`,
`s3:DeleteObject` on the bucket's objects. Shared by the API and
worker task roles (merged into their combined policies in `queue.tf`).

This replaces S3 access keys entirely — the app's `MinioImageStore`
uses the AWS SDK's default credential chain, which picks up the ECS
task role automatically. No `S3_ACCESS_KEY` / `S3_SECRET_KEY` env vars
to manage or rotate.

### Trade-offs

- **No `s3:ListBucket`** — the task role can get, put, and delete
  individual objects but cannot list the bucket contents. Sufficient
  for the current usage (the app knows the key it wants). If a future
  feature needs to list cards (e.g. cleanup of orphaned images), this
  permission would need to be added.
- **No bucket-level alarms** — S3 request metrics
  (`NumberOfObjects`, `BucketSizeBytes`, `4xxErrors`, `5xxErrors`) are
  available but not monitored. Worth adding if storage costs or error
  rates become a concern.

See `modules/object-storage/MODULE.md` for the bucket config, public
access block, and the OAC access flow diagram.

---

## `outputs.tf`

Values surfaced to the calling environment
(`environments/staging/main.tf`) for reference after `tofu apply`.
None are sensitive.

| Output | Source | Why it's useful |
|--------|--------|-----------------|
| `alb_dns_name` | `module.alb` | The ALB's public hostname; useful for debugging requests that bypass CloudFront |
| `distribution_domain_name` | `module.cdn` | The `d111xyz.cloudfront.net` hostname; confirms the distribution exists and helps verify DNS propagation |
| `app_url` | `var.domain_name` | The public `https://` URL; a convenience so `tofu output app_url` gives a clickable link |
| `rds_proxy_endpoint` | `module.rds_proxy` | The proxy's hostname; useful for manual `psql` sessions through an SSM tunnel |
| `redis_primary_endpoint` | `module.redis` | The Valkey primary's hostname; useful for manual `redis-cli` sessions through an SSM tunnel |
| `cards_bucket_name` | `local.cards_bucket_name` | The bucket name (includes account ID); needed for `aws s3` CLI commands during debugging |

| `migration_config` | `migration.tf` | Cluster, task definition, subnets, security group, log group, and region — consumed by `scripts/run-migration.sh` |

No secrets appear in outputs. Database and Redis credentials are only
accessible via Secrets Manager; connection URLs are assembled at
container start (see `locals.tf`).

---

## `migration.tf`

A standalone Fargate task definition for running database migrations on
demand via `aws ecs run-task`. 

Not an ECS Service — there is no
long-running process, no desired count, no autoscaling.

### Why a standalone task definition

Migrations are a one-off operation that runs at deploy time (or on
demand), not a continuously running service. 

An ECS Service would add
unnecessary complexity (health checks, desired count management, service
discovery) for something that starts, runs `node dist/cli.js migrate`,
and exits.

`aws ecs run-task` is the standard Fargate pattern for one-off jobs. 

It
launches a single task from the task definition, waits for it to
complete, and reports the exit code. 

The wrapper script
(`scripts/run-migration.sh`) automates this.

### Image and command

Uses `var.server_image` (the same image as the API and worker). The
migration CLI (`node dist/cli.js migrate`) is already baked into the
server image — no separate build needed. 

The command assembles
`DATABASE_URL` from environment variables and secrets using the same
pattern as `locals.tf`'s entrypoint prelude, but only the database
portion (no Vertex key, no Redis URL).

### Networking

Runs in private subnets with a dedicated security group that allows
egress only — no inbound traffic (nothing calls a migration task). 

The
security group is added to `module.rds_proxy`'s
`allowed_security_group_ids` so the task can reach the database through
the proxy.

### IAM

Two roles, following the same pattern as `modules/ecs-service/iam.tf`:

- **Execution role** — `AmazonECSTaskExecutionRolePolicy` (base),
  `secretsmanager:GetSecretValue` on the RDS managed secret (for
  `DB_PASSWORD` injection), and the ECR pull-through cache policy (for
  `ecr:CreateRepository` + `ecr:BatchImportUpstreamImage`).
- **Task role** — empty. The migration CLI only talks to Postgres; it
  makes no AWS SDK calls at runtime.

### Sizing

256 CPU / 512 MiB memory — the smallest Fargate configuration.

Migrations are I/O bound (DDL statements, index creation), not CPU
bound. 

If a future migration involves a large data backfill, increase
these values in the task definition.

### Trade-offs

- **No automatic trigger** — migrations must be run manually via the
  wrapper script. A CI/CD pipeline step that runs the script after
  `tofu apply` would automate this, but adds coupling between the infra
  deploy and the app deploy.
- **No rollback** — the migration CLI runs forward only. Rolling back
  requires a manual `down` migration or restoring from a snapshot.
- **Shared image** — the migration task pulls the full server image
  even though it only needs the CLI. A dedicated migration image would
  be smaller and faster to pull, but adds a build step.

### Where it breaks

- **Migration hangs** — if the CLI hangs (e.g. waiting for a lock), the
  Fargate task runs until manually stopped or until the ECS task timeout
  (the default is no timeout). The wrapper script blocks on `aws ecs
  wait tasks-stopped`, so the operator sees it stall.
- **Concurrent runs** — nothing prevents two `run-task` calls from
  running the same migration simultaneously. The migration CLI should
  use advisory locks (`pg_advisory_lock`) to prevent this; if it
  doesn't, concurrent runs can corrupt the migration state.
