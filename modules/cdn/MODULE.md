# Module: cdn

## Purpose

A CloudFront distribution with two origins and three cache behaviours:
the BFF's ALB (static React assets + dynamic API traffic, split by path)
and the private S3 cards bucket (immutable images via OAC). Acts as the
single entry point for all public traffic, terminating TLS and enforcing
HTTPS. The WAF web ACL is passed in as a variable (wired from
`modules/waf` at the `infra/` layer), not nested inside this module.

## Architecture

```
                      ┌──────────────────────────────────────────┐
Browser ──► HTTPS ──► │  CloudFront (WAF attached via web_acl_arn) │
                      │                                          │
                      │  default: /*      ───► ALB (BFF static)  │  cached 6h
                      │  ordered: /api/*  ───► ALB (BFF proxy)   │  not cached
                      │  ordered: /cards/* ───► S3 (OAC)         │  cached (immutable)
                      └──────────────────────────────────────────┘
```

The BFF (`packages/web/server/index.ts`) serves two things through the
same ALB origin:

1. **Static assets** — the Vite React build (`dist/`) plus the SPA
   fallback (`index.html` for any path that isn't `/api/*` or a real
   file). These are the same for every viewer, so CloudFront caches them
   with a 6-hour TTL.
2. **`/api/*` proxy** — forwarded to the backend API via
   `http-proxy-middleware`. `/api/health` maps to `/health`, everything
   else under `/api` maps to `/v1/*`. Auth tokens, SSE streams, cookies,
   and query strings must all pass through, so this path is not cached.

## Resources

### AWS-managed cache / origin-request policies (data sources)

| Policy | Used by | Effect |
|--------|---------|--------|
| `Managed-CachingDisabled` | `/api/*` behaviour | No caching; every request reaches the ALB |
| `Managed-AllViewer` | `/api/*` behaviour | Forwards all viewer headers, query strings, and cookies to the origin |
| `Managed-CachingOptimized` | `/cards/*` behaviour | Standard caching with gzip/Brotli, keyed on URL path |

### `aws_cloudfront_cache_policy.static_6h`

A custom cache policy for the default (static assets) behaviour:

- **`default_ttl = 21600`** (6 hours) — how long CloudFront serves a
  cached response before checking the origin again.
- **`max_ttl = 86400`** (24 hours) — upper bound if the origin sends a
  `Cache-Control: max-age` header longer than 24h.
- **`min_ttl = 0`** — the origin can opt out of caching for specific
  responses by sending `Cache-Control: no-cache`.
- **No cookies, headers, or query strings in the cache key** — the
  static bundle is identical for every viewer. Including these would
  fragment the cache and reduce hit rate.

After a BFF container redeploy, new files are served once the TTL
expires. For immediate updates, run a CloudFront invalidation on `/*`.

### `aws_cloudfront_distribution.this` (distribution.tf)

Two origins, three cache behaviours.

#### ALB origin

- **`origin_protocol_policy = "http-only"`** — CloudFront connects to
  the ALB over plain HTTP. Traffic stays within AWS's network, encrypted
  at the Nitro hardware level. HTTPS for this internal hop would require
  managing a certificate on the ALB with no security benefit.
- **`custom_header` (the secret header)** — injected on every request
  CloudFront forwards to the ALB. The ALB's listener rule checks for
  this header and rejects requests without it. Proves requests came
  through *this specific* distribution, preventing direct ALB access
  that would bypass the WAF.

#### S3 origin (`/cards/*`)

- **`origin_access_control_id`** — ties this origin to the OAC.
  CloudFront signs every S3 request with SigV4. The bucket policy in
  `infra/storage.tf` only allows `s3:GetObject` from this distribution's
  ARN.

#### Default cache behaviour (`/*` — static assets)

- **`allowed_methods = ["GET", "HEAD"]`** — static files are read-only.
- **`cache_policy_id = static_6h`** — the custom 6-hour cache policy
  defined above.
- **`viewer_protocol_policy = "redirect-to-https"`** — HTTP is 301
  redirected.

#### Ordered cache behaviour (`/api/*` — dynamic)

- **`allowed_methods` includes all verbs** — POST, PUT, PATCH, DELETE
  needed for backend API routes.
- **`cache_policy_id = CachingDisabled`** — dynamic content, never
  cached.
- **`origin_request_policy_id = AllViewer`** — all headers, cookies,
  and query strings forwarded. Required for auth tokens, SSE, etc.

#### Ordered cache behaviour (`/cards/*` — images)

- **`allowed_methods = ["GET", "HEAD"]`** — read-only.
- **`cache_policy_id = CachingOptimized`** — standard CloudFront
  caching. Card image keys are content-addressed and immutable.
- **`function_association` (viewer-request)** — runs the
  `strip-cards-prefix` CloudFront Function on every request. See
  "URI prefix stripping" below.

#### Viewer certificate

- **`ssl_support_method = "sni-only"`** — free, all modern browsers.
- **`minimum_protocol_version = "TLSv1.2_2021"`** — most restrictive
  TLS policy CloudFront offers.

### `aws_cloudfront_function.strip_cards_prefix` (functions.tf)

A lightweight CloudFront Function (viewer-request stage) that strips the
`/cards` prefix from the URI before CloudFront forwards the request to
the S3 origin.

The `/cards/*` cache behaviour matches browser requests like
`/cards/design-templates/abc.png`, but the S3 object key is just
`design-templates/abc.png` (no `cards/` prefix). 

Without this function,
CloudFront would ask S3 for key `cards/design-templates/abc.png`, which
does not exist, returning a 403.

The alternative was prefixing every S3 key with `cards/` in the app
code, but that couples the app's storage layout to CloudFront's URL
routing (the CDN path pattern leaks into object keys). 

The function
keeps that mapping in the infra layer where it belongs.

Runs on every request to `/cards/*` (including cache hits, since
viewer-request fires before the cache lookup). 

Each invocation is a few
microseconds of string replacement. Cost: free tier covers 2 million
invocations/month; beyond that, $0.10 per million.

### `aws_cloudfront_origin_access_control.cards` (origin-access-control.tf)

Signs every request from CloudFront to S3:

- **`signing_behavior = "always"`** — no unsigned pass-through.
- **`signing_protocol = "sigv4"`** — AWS Signature Version 4.

## Why the WAF is not nested here

Previously, `modules/cdn` contained a `module "waf"` call to
`../waf`. This created tight coupling: the CDN module depended on the
WAF module's internal structure, and the `us-east-1` provider alias had
to be threaded through just to reach the nested call.

Now the WAF is instantiated independently at the `infra/` layer
(`infra/cdn.tf`), and its `web_acl_arn` output is passed into this
module as a plain variable. Benefits:

- **No module-to-module imports** — each module depends only on
  variables, not on another module's source.
- **Simpler provider chain** — the CDN module no longer needs a
  `us-east-1` provider alias (CloudFront is a global service, managed
  through any regional provider).
- **Reusable independently** — either module can be used without the
  other.

## Outputs

- **`distribution_arn`** — consumed by `infra/storage.tf` for the S3
  bucket policy's `AWS:SourceArn` condition.
- **`distribution_domain_name`** — the `d111xyz.cloudfront.net`
  hostname, used by `infra/cdn.tf` to create the Cloudflare CNAME.
- **`oac_id`** — the OAC resource's ID. Referenced internally; exported
  for potential future use.

## Variables

- **`web_acl_arn`** — the WAF web ACL ARN, wired from `modules/waf` at
  the `infra/` layer. Must be in `us-east-1` (a CloudFront requirement).
- **`alb_required_header`** — `{ name, value }` object matching the
  ALB's listener rule. If they drift, all CloudFront-to-ALB requests
  get 403s.
- **`bucket_regional_domain_name`** — the bucket's region-specific
  hostname, avoiding the redirect that the global endpoint returns
  outside `us-east-1`.
- **`cards_path_pattern`** — defaults to `/cards/*`.
- **`api_path_pattern`** — defaults to `/api/*`. Determines which
  requests bypass the static cache and go uncached to the BFF's proxy.

## Trade-offs accepted

- **6-hour static cache TTL** — a deploy does not instantly reach all
  viewers. Run `aws cloudfront create-invalidation --paths "/*"` after
  deploy for immediate propagation. The TTL balances edge-cache hit rate
  against deploy-to-visible latency.
- **No custom error pages** — CloudFront returns default error pages.
- **No `Cache-Control` enforcement on card images** — `CachingOptimized`
  respects whatever header the objects carry. Setting
  `Cache-Control: public, max-age=31536000, immutable` on uploads would
  maximize edge-cache lifetime for content-addressed images.
- **CloudFront Function for URI rewrite** — adds a per-request cost
  ($0.10/million after the 2M/month free tier) to keep the app's S3 key
  structure decoupled from CloudFront's URL path pattern. 
  
  The
  alternative (prefixing keys with `cards/` in app code) would be
  zero-cost but couples the open-source codebase to this specific CDN
  routing layout.
- **No geo-restriction** — `restriction_type = "none"`.

## Where it breaks / how to improve

- **Secret header rotation** — the ALB and CloudFront both reference
  the same header value. Rotating requires updating both simultaneously,
  or briefly accepting both old and new values. No graceful rotation
  mechanism exists.
- **No CloudFront access logging** — enabling request logs (to S3)
  gives visibility into cache hit ratios, request patterns, and abuse.
- **No origin failover** — if the ALB is unhealthy, CloudFront returns
  errors. An origin group with a static "maintenance" S3 page would
  improve availability.
- **No CloudWatch alarms** — `Requests`, `4xxErrorRate`,
  `5xxErrorRate`, and `CacheHitRate` metrics are available. Worth wiring
  into `modules/alerting`.
- **SPA fallback caching** — the BFF returns `index.html` for
  unrecognised paths (React Router's client-side routing). With the 6h
  cache, a new SPA route that did not exist before deploy will work
  (CloudFront caches `index.html` and React Router handles the path),
  but if the new deploy changes `index.html` itself, viewers see the
  old one until the TTL expires or an invalidation runs.
