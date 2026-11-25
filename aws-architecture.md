# AWS Architecture

The current AWS realization of the design in `Architecture.md`, component by
component, with the reasoning behind each choice and what's still
deliberately left open. `IaC.md` is the build plan for actually provisioning
this.

```mermaid
flowchart LR
    U[User] -->|HTTPS| CF[CloudFront + WAF]
    CF -->|secret header| ALB[ALB]
    ALB --> BFF[Fargate — BFF, min 2, multi-AZ]
    BFF -->|Service Connect| API[Fargate — REST API, min 2, multi-AZ]
    API --> PROXY[(RDS Proxy)]
    PROXY --> RDS[(RDS Postgres)]
    API --> SQS[(SQS queue + DLQ)]
    API --> REDIS[(ElastiCache Valkey<br/>pub/sub only, single-AZ)]
    API --> S3EP[S3 Gateway Endpoint]
    WRK[Fargate — Worker<br/>min 1, mixed FARGATE+Spot, multi-AZ] --> SQS
    WRK --> REDIS
    WRK --> PROXY
    WRK --> NAT[NAT Gateway]
    WRK --> S3EP
    NAT --> EXT[Vertex AI / Voyage / Imejis]
    S3EP --> S3[(S3 — private, card images)]
    S3 -->|OAC| CF
    SQS -->|ApproximateNumberOfMessagesVisible| CW[CloudWatch]
    CW -->|target-tracking| WRK
    CW -->|alarm| SNS[SNS]
    SNS --> SLACK[Slack]
```
![Architecture](<assets/Conflow AWS Architecture.drawio.png>)

## Edge: CloudFront + WAF

One CloudFront distribution serves two things: the app itself (default
behavior, proxied to the BFF's ALB, nothing cached — including the SSE
route, which stays open for the duration of a generation run) and the
public card images (`/cards/*`, proxied to a private S3 bucket via Origin
Access Control, cached normally since the keys are content-addressed and
immutable). One distribution rather than two keeps it to one WAF Web ACL,
one certificate, one domain.

The Web ACL carries three rules — a rate-limit rule, and AWS's managed Core
Rule Set and Known Bad Inputs rule groups. It's attached at CloudFront, not
the ALB, for two concrete reasons: CloudFront's own per-ACL request-capacity
ceiling is substantially higher than a regional (ALB-scoped) one, and
**CloudFront doesn't bill its own request/data-transfer fee for anything WAF
blocks at the edge** (a 2024 pricing change) — so blocking bad traffic here
is both more headroom and strictly cheaper than letting it travel all the
way to the ALB first. The ALB's own security group is restricted to
CloudFront's managed prefix list, so the ALB can't be reached by skipping
CloudFront entirely — but a prefix list only proves a request came through
*some* CloudFront distribution, including another AWS customer's, since
prefix lists are shared infrastructure. CloudFront also injects a secret
header on every request it forwards to the ALB origin, and the ALB only
forwards requests carrying it (anything else gets a flat 403), which closes
that specific gap. The header's value is a plain `random_id`, not a secret
anyone needs to know by hand — its only job is proving "this came through
my distribution," not authenticating a person.

AWS Shield Standard — automatic, free, included on CloudFront and the ALB —
handles network/transport-layer DDoS. WAF is a different, narrower thing: it
filters application-layer exploit patterns and request abuse, not volumetric
floods. The two are complementary, not substitutes for each other.

## Web server (BFF)

Fargate, not Lambda — decided deliberately, not by default. The SSE route
holds a connection open for the duration of a generation run (minutes), and
Lambda's request model is a poor fit for that: a standard API Gateway in
front would buffer the entire response or cut it off well under a minute,
and even the Lambda-native streaming path (`streamifyResponse`, Function
URLs only, no API Gateway) bills for the full held-open duration — a real,
ongoing cost that scales with generation volume, whereas Fargate's flat
per-task cost doesn't move regardless of how many connections it's holding.
Min 2 tasks, both AZs, autoscaling to 5, on **both** `ALBRequestCountPerTarget`
and CPU utilization as independent target-tracking policies — not
either/or. The workload is I/O-bound (mostly proxying), so CPU alone would
under-react to a real traffic spike; request count alone would miss a
genuinely CPU-heavy request. Both running together isn't redundant, it's
belt-and-suspenders at effectively no extra cost.

## REST API

No public entry point at all — the BFF is the only thing allowed to reach
it, over **ECS Service Connect** rather than a second (internal) ALB.
Service Connect's own sidecar proxy does real health-aware load balancing
across tasks and publishes a native `RequestCount` CloudWatch metric, which
is what the autoscaling policy tracks — getting the same scaling signal an
internal ALB would give, without paying for a second load balancer. Same
shape otherwise: min 2, both AZs, max 5, CPU + request-count target
tracking, p95/p99 latency alarms.

## Worker

Fargate, min 1 task (not 2 — a worker gap just delays queue processing, it
isn't user-facing downtime the way a BFF/API gap would be), spread across
AZs rather than pinned to one. **Mixed capacity provider strategy**, not
100% Spot: `{FARGATE, base=1, weight=1}` + `{FARGATE_SPOT, base=0,
weight=4}`. Fargate does not automatically replace unavailable Spot
capacity with on-demand, so a Spot-only strategy has no floor at all — the
`base = 1` on-demand slot guarantees at least one task survives a Spot
capacity crunch, while the rest stays mostly Spot for cost. Spot is only a
safe choice here at all *because* the generation job handler is already
resumable and idempotent (see `Architecture.md`) — a Spot reclamation is
functionally the same event as the job redelivery that originally
motivated building that resumability (SQS's visibility timeout now, same
role BullMQ's stalled-job detection played before), and both are handled
the same way: an atomic claim + lease (not a held lock — see "Resolved"
below) stops a redelivered job from racing a still-running one, and
per-step checkpointing means a genuinely-interrupted job resumes instead of
restarting.

Autoscaling tracks `AWS/SQS`'s `ApproximateNumberOfMessagesVisible` — a
native CloudWatch metric SQS publishes for free, no Lambda or custom metric
needed the way the original Redis/BullMQ design required (see "Resolved"
below).

## Data layer

**RDS Postgres + RDS Proxy**, not Aurora Serverless v2 — a reversal from
the original choice, not the original choice refined. Aurora Serverless v2
won the first comparison specifically for scale-to-zero. That stopped being
the deciding factor once RDS Proxy entered the picture: the connection-pool
pressure research that motivated adding a proxy (so the API/worker's own
pool doesn't exhaust the database's connection limit under a traffic
surge) needs a stable backend regardless — RDS Proxy pools connections to
a target that's actually there, it has nothing to offer a scaled-to-zero
database. With scale-to-zero off the table, plain RDS is simply cheaper for
a provisioned instance (no Aurora compute/IO premium), and RDS Proxy works
identically with either engine — so there's no remaining reason to pay
Aurora's premium here. The app's `DB_HOST` now points at the proxy's
endpoint; `manage_master_user_password` still means Terraform never sees
the real password either way.

**ElastiCache for Valkey**, not Redis OSS — a choice made during
implementation. ElastiCache caps Redis OSS at version 7.1 going forward
(7.2+ is Valkey-only), AWS now steers every new deployment toward Valkey
(cheaper, actively developed), and it's a wire-protocol-compatible fork of
Redis 7.2 — the app's `ioredis` client is unaffected either way. Classic
replication group (cluster mode disabled), **not** ElastiCache Serverless —
Serverless's fixed `maxmemory-policy` would be incompatible with a
BullMQ-backed deployment (not this one — see "Resolved" below), which
specifically requires `noeviction`. Single node, no read replica,
single-AZ — a deliberate, revisit-later trade-off, not a blind spot (see
"Pending decisions"). Now carries **AUTH** too (`auth_token_wo`, write-only,
never stored in state) and is used for job progress/completion pub/sub
only, not queue data — SQS carries the job messages themselves.

**S3**, private, fronted by CloudFront via Origin Access Control rather than
a public bucket. The images themselves are meant to be public (they're
shared on LinkedIn), but the bucket being public and the *objects* being
reachable are different things — a public bucket is an open door for
whatever gets added to it later by accident, not just what's in it today,
and OAC costs nothing extra given CloudFront's already in the picture.
API and worker both reach S3 over the **S3 Gateway VPC Endpoint** rather
than the NAT Gateway — free, and keeps that traffic off NAT's metered data
processing entirely.

**One NAT Gateway**, single-AZ, shared by both the worker's and the API's
outbound calls to Vertex AI, Voyage, and Imejis (the API calls these
directly too, for its synchronous edit/single-card routes — not just the
worker). The standard HA pattern is one NAT per AZ; this plan accepts the
single-NAT trade-off (cross-AZ data-transfer cost for tasks in the other AZ,
and a shared-fate outage if that one AZ has a problem) for the cost saving,
reasoning that the worker's jobs are already designed to be retryable rather
than time-critical.

## Secrets & IAM

Secrets split by who needs to read them, not consolidated for convenience:
one secret holding only the BFF→API bearer token, readable only by the
BFF's task role; a second secret holding the external model/embedding/card
API credentials (Voyage, Imejis, Vertex AI) plus the Redis AUTH token
(joined once AUTH was wired up — same "API + worker" shape already fit
it), readable by the API's and worker's task roles; a third, AWS-mandated
secret (`ecr-pullthroughcache/ghcr`) holding a GitHub PAT, read by ECR
itself at image-pull time, not by any app-layer role at all. The BFF has
no IAM path to the LLM/embedding credentials at all — it never calls those
services, so it has no reason to be able to read them, even though it
shares the same VPC as everything that does. Full reasoning and the
Vertex-AI-specific credential question (static service account key vs.
Workload Identity Federation with AWS) is in `IaC.md`.

## Monitoring and alerting

ElastiCache CPU and memory feed CloudWatch alarms into an SNS topic, which
posts to Slack (via AWS Chatbot, no custom code). A second alerting group
watches the SQS DLQ's depth — any message arriving there means a job
failed every delivery attempt, worth a human looking at it for a
deliberate redrive rather than a silent auto-retry. Scaling Redis itself in
response to its own alarms is a **manual** action for now, not automated —
see "Pending decisions."

## Resolved

### Redis/BullMQ → SQS + Valkey pub/sub for the job queue

**Originally deferred ("stay on Redis + BullMQ, to avoid reworking the
existing flow"), later reversed.** The app itself gained a
`JOB_BACKEND=bullmq|sqs` switch, so the codebase stays queue-agnostic (a
laptop or another cloud can still run plain Redis/BullMQ) — but this AWS
deployment commits to SQS + Valkey pub/sub only, not both backends side by
side. What this bought, concretely: the queue-depth Lambda and its
CloudWatch-bridging code disappeared entirely, since SQS publishes
`ApproximateNumberOfMessagesVisible` natively; a DLQ with
`maxReceiveCount` gives real retry-then-dead-letter behavior the Redis
queue never had; and the connection-pooling research that motivated moving
off Aurora Serverless v2 (see Data layer above) applies the same pressure
to a held BullMQ connection that it does to the database — SQS has no
equivalent problem, since there's no persistent connection to hold open at
all. What it cost: no SQS equivalent of BullMQ's `QueueEvents` push
notifications, so job events are now relayed over a plain Valkey pub/sub
channel the worker publishes to directly (`worker/index-sqs.ts`) — a
little more app code than "swap the transport," but still a thin adapter
around the same `handleJob()` business logic BullMQ used.

### The duplicate-work window from a connection drop

**Closed.** The Postgres advisory lock that used to protect a generation
run from running twice concurrently was scoped to its own database
connection staying alive — a connection drop specific to that session
could, in principle, let a second attempt start before the first noticed,
and more immediately, an advisory lock held for a whole run's lifetime is
incompatible with RDS Proxy's connection pooling in the first place.
Replaced with an atomic claim + lease (`claimed_at`/`claimed_by` columns
on `runs`, periodic heartbeat renewal, a random per-attempt token so a
stray renewal from an attempt that's since lost the claim can't overwrite
a legitimate new owner's) — no held connection, works correctly behind
RDS Proxy, and an attempt that loses its claim mid-run stops at its next
checkpoint instead of continuing to burn work, without ever marking the
run `failed` for what's really just a handoff to another attempt.

### Aurora's 1 ACU ceiling

**Moot.** Aurora Serverless v2 is gone (see Data layer above) — plain RDS
has no ACU ceiling to revisit. Its own sizing (instance class, allocated
storage, RDS Proxy's connection-pool config) is a new, separate "revisit
with real usage data" item — see `IaC.md`'s Known gaps.

## Pending decisions

### ElastiCache Multi-AZ

Deferred. A single node with no replica means a node failure doesn't just
cost availability — any run still sitting at `queued` with nothing yet
pulling it is silently stuck until the node's replaced. Adding one replica
with automatic failover is cheap relative to the rest of this stack; revisit
once it's worth the added cost, or sooner if the single-node risk actually
bites.

### Redis vertical scaling

Manual for now (CloudWatch alarm → Slack → a human resizes the node), not
automated. ElastiCache has no alarm-triggered vertical-resize equivalent to
an EC2 ASG regardless — "Auto Scaling" in ElastiCache only applies to
cluster-mode-enabled deployments and only adds/removes shards or replicas,
never changes a node's instance type automatically. Building that
automation (a Lambda watching CloudWatch, calling `ModifyReplicationGroup`)
is a real future option if manual response ever proves too slow in
practice — not attempted yet since Redis's actual load here (job
progress/completion pub/sub, not cache or queue traffic) is small and
unlikely to need it soon.
