# Module: waf

## Purpose

A WAFv2 Web ACL scoped to CloudFront, with four rules: a two-tier
rate-limit (challenge then block) and two AWS Managed Rule Groups (Core
Rule Set + Known Bad Inputs). Attached to the CloudFront distribution
via its `web_acl_id` attribute.

## Why `us-east-1`?

CloudFront-scoped (`scope = "CLOUDFRONT"`) Web ACLs must be created in
`us-east-1`, regardless of the stack's main region. This is an AWS hard
constraint. The module requires a `us-east-1`-aliased provider, passed
through from every layer above it.

## How it attaches to CloudFront

The distribution references this ACL via its own `web_acl_id` attribute
(which accepts an ARN despite the name). This is **not** via
`aws_wafv2_web_acl_association`, which is for regional-scope ACLs only
(ALB, API Gateway, AppSync).

## Resources

### `aws_wafv2_web_acl.this` (web-acl.tf)

The Web ACL. `default_action { allow {} }` means requests that pass all
four rules without being blocked are allowed through.

### Two-tier rate limiting

Rate limiting uses a 60-second sliding window (`evaluation_window_sec =
60`) with two escalating tiers, both keyed on source IP:

| Priority | Rule | Threshold | Action | Purpose |
|----------|------|-----------|--------|---------|
| 1 | `rate-challenge` | 200 req/60s | `challenge` | Silent JS challenge: bots fail, real browsers solve invisibly |
| 2 | `rate-block` | 400 req/60s | `block` (429 + `Retry-After: 60`) | Hard stop for anything still hammering after passing the challenge |

**Why two tiers instead of one?**

A single block rule forces a choice: set the threshold low and risk
blocking legitimate users, or set it high and let bots through. The
challenge tier solves this by filtering automated traffic at a low
threshold (200 req/60s, ~3.3 req/s) without affecting real users. The
block tier at 2x the challenge threshold (400 req/60s) is a safety net
for anything that passes the JS challenge and keeps going.

**Why these thresholds?**

Legitimate heavy usage of Conflow (browsing posts, starting runs,
monitoring SSE progress) produces roughly 50-150 API requests per
minute. The challenge tier at 200/60s gives ~30-300% headroom above
real usage. The block tier at 400/60s is unreachable by any single
legitimate user.

Note: static assets cached at CloudFront's edge don't reach the WAF at
all (cache hits are served before WAF evaluation), so the React bundle
does not inflate per-IP request counts.

**Why `challenge`, not `captcha`?**

The challenge tier exists to block automated traffic and weak bots (no
JS runtime, no valid browser fingerprint). 

For strong bots with valid
browser fingerprints, or legitimate users overwhelming the server, the
temporary block at 400 req/60s is sufficient: requests are rejected
with a 429 until the client IP's count drops below the threshold in its
sliding window (~60s or less), then access resumes automatically.

A captcha tier would have been useful if the goal were to catch strong
bots while slowing down (but not blocking) legitimate user traffic. 

But,
the block rule already achieves the "slow down" effect by temporarily
throttling requests until the window renews. 

Where captcha would add
real value is in front of a time-based ban rule (e.g. ban the client IP
for 1 hour if it exceeds 450 req/60s): the captcha at a lower
threshold (e.g. 350 req/60s) would give strong bots a chance to fail
the puzzle and get caught before the extended ban fires, while letting
real users solve it and continue. 

However, AWS WAF does not natively
support time-based bans (rate-based rules unblock automatically when
the count drops), so that three-tier pattern would require Lambda + IP
set infrastructure, which is not needed for the current stage.

#### Rule 1: `rate-challenge` (priority 1)

- **`challenge {}`** — issues a silent JS challenge. If the client
  solves it, the request proceeds. If not (bots, scripts without a JS
  runtime), the request is blocked with a 202 challenge page.
- **`evaluation_window_sec = 60`** — 1-minute sliding window.
- Evaluated first so automated traffic is caught cheaply before the
  more expensive managed rule groups run.

#### Rule 2: `rate-block` (priority 2)

- **`block { custom_response { response_code = 429 } }`** — returns a
  429 (Too Many Requests) instead of the default 403, with a
  `Retry-After: 60` header. The 429 is distinguishable from a managed
  rule group's 403 in client logs, making it clear the block was
  rate-based.
- **`evaluation_window_sec = 60`** — same 1-minute window.
- Only reachable by IPs that passed the JS challenge tier (real
  browsers or sophisticated bots with JS runtimes) and are still
  exceeding the threshold.

### `action` vs `override_action`

| Rule type | Attribute | Why |
|-----------|-----------|-----|
| Custom rule (rate-challenge, rate-block) | `action` | You define what happens |
| Managed rule group (CRS, KBI) | `override_action` | The group's rules already have their own actions; you choose whether to honour them (`none {}`) or override all to count-only (`count {}`) |

### AWS Managed Rule Groups

#### Rule 3: `aws-common-rule-set` (priority 3)

- **`AWSManagedRulesCommonRuleSet`** — AWS's Core Rule Set (CRS).
  Covers OWASP Top 10: SQL injection, XSS, path traversal, remote file
  inclusion, request size constraints.
- **`override_action { none {} }`** — use each rule's own action as-is
  (mostly Block). Switch to `count {}` for dry-run testing.
- **`SizeRestrictions_BODY` overridden to count** — the default rule
  blocks request bodies larger than 8 KB, which rejects legitimate file
  uploads. 
  
  The app's own Express body-size middleware enforces the real
  limit.
- **`CrossSiteScripting_BODY` conditionally overridden to count** — only
  when `xss_body_excluded_paths` is non-empty. 
  
  Binary content in
  multipart file uploads (images, PDFs) contains byte patterns that
  trigger the XSS body rule as false positives. 
  
  The override switches
  the rule to count mode (log + label, no block), and a separate
  re-block rule (priority 5) restores blocking on all paths except the
  excluded ones. 
  
  See "XSS body exclusion" below.

#### Rule 4: `aws-known-bad-inputs` (priority 4)

- **`AWSManagedRulesKnownBadInputsRuleSet`** — blocks requests with
  known malicious patterns: Log4j/JNDI exploit strings, Java
  deserialization payloads, known backdoor signatures.
- Same `override_action { none {} }`.

### `visibility_config` (on each rule and the ACL)

- **`cloudwatch_metrics_enabled = true`** — each rule emits its own
  CloudWatch metric (AllowedRequests, BlockedRequests,
  ChallengedRequests, CountedRequests).
- **`sampled_requests_enabled = true`** — AWS stores a sample of recent
  requests matching each rule (~3 hours retention), viewable in the WAF
  console. Primary tool for debugging false positives.
- **`metric_name`** — prefixed with `var.name` for per-environment
  uniqueness.

## XSS body exclusion

File upload endpoints accept multipart/form-data with binary content
(images, PDFs). 

Binary data can contain byte sequences that look like
XSS patterns (`<script>`, `javascript:`, `onerror=`) to the
`CrossSiteScripting_BODY` rule, causing false positives that block
legitimate uploads.

The fix uses a label-based re-block pattern instead of disabling XSS
body scanning entirely:

1. `CrossSiteScripting_BODY` is overridden to `count` mode. It still
   inspects every request body and, on a match, attaches the label
   `awswaf:managed:aws:core-rule-set:CrossSiteScripting_Body` to the
   request, but it does not block.
2. A regex pattern set (`xss-excluded-paths`) holds the URI prefixes of
   upload endpoints (e.g. `/api/design-templates`).
3. A custom rule (`xss-body-reblock`, priority 5) re-blocks any request
   that carries the XSS label **unless** its URI matches the excluded
   pattern set.

The result: XSS body protection stays active on every endpoint except
the listed upload paths. 

The excluded paths rely on the app's own
defenses (input validation, output encoding, CSP headers).

This entire mechanism is conditional on `xss_body_excluded_paths` being
non-empty. 

When the list is empty, `CrossSiteScripting_BODY` runs in
its default block mode and no extra resources are created.

### Trade-offs

- **Excluded paths lose WAF-level XSS body scanning** — the app's own
  input sanitization and output encoding are the defense on those paths.
  
  If the app has an XSS vulnerability on an excluded endpoint, the WAF
  will not catch it. 
  
  The long-term alternative is presigned URL uploads:
  the client uploads files directly to S3 (bypassing the API and WAF
  entirely), then sends only the S3 key back to the API as a small JSON
  request that WAF can scan without false positives.
- **Label accuracy** — the label key
  (`awswaf:managed:aws:core-rule-set:CrossSiteScripting_Body`) is based
  on AWS's documented label format. 
  
  If AWS changes the label in a
  managed rule group update, the re-block rule would stop matching and
  XSS body scanning would become count-only everywhere. 
  
  Sampled requests
  would reveal the mismatch.
- **Regex pattern set** — adds one extra resource. The patterns are
  prefix-based (`^/api/design-templates`), so `/api/design-templates`
  and `/api/design-templates/123` are both excluded.

## Metrics and tuning

The thresholds (200/400) are starting values based on estimated
legitimate usage. They should be validated against real traffic.

### What's already collecting data

1. **WAF CloudWatch metrics** — `AllowedRequests`,
   `BlockedRequests`, `ChallengedRequests` per rule per minute. Shows
   how often each tier fires.
2. **WAF sampled requests** — a sample of requests matching each rule,
   with source IP, URI, headers. Limited to ~3 hours retention.

### Recommended next step: WAF logging

Enable WAF logging (to S3 or CloudWatch Logs) once the app receives
real traffic. This gives every evaluated request with source IP, URI,
action taken, and rule matched. From this you can query:

- Average requests/IP/minute (to validate thresholds)
- p95 request rate per IP (to find the legitimate ceiling)
- Top IPs by volume (to identify patterns)
- Challenge pass/fail ratio (to measure bot filtering effectiveness)

Cost: ~$0.60/million log entries to CloudWatch Logs, cheaper to S3.

### CloudFront access logs (complementary)

CloudFront access logs (also not yet enabled) show total traffic,
cache hit/miss ratios, and geographic distribution. Together with WAF
logs, they give a complete picture of traffic patterns.

## Outputs

- **`web_acl_arn`** — consumed by the CloudFront distribution's
  `web_acl_id`.

### Conditional resources (created when `xss_body_excluded_paths` is non-empty)

- **`aws_wafv2_regex_pattern_set.xss_excluded_paths`** — holds the URI
  prefixes that bypass XSS body scanning.
- **`xss-body-reblock` rule (priority 5)** — re-blocks XSS-labeled
  requests whose URI does not match the excluded pattern set.

## Variables

- **`name`** — ACL name and CloudWatch metric prefix.
- **`challenge_limit`** — default 200 req/60s. The soft tier.
- **`block_limit`** — default 400 req/60s. The hard tier.
- **`xss_body_excluded_paths`** — default `[]`. URI prefixes where
  `CrossSiteScripting_BODY` is relaxed to count-only (for file upload
  endpoints). See "XSS body exclusion" above.

## Trade-offs accepted

- **No IP allowlist/blocklist** — no mechanism to permanently allow or
  block specific IPs. Would need an `aws_wafv2_ip_set` resource.
- **No bot control** — `AWSManagedRulesBotControlRuleSet` costs
  $10/month + $1/million requests. Disproportionate for current traffic.
  The JS challenge tier covers basic bot filtering.
- **No time-based bans** — AWS WAF rate-based rules unblock
  automatically when the count drops below the threshold. A "block for
  1 hour" capability would need Lambda + IP set + scheduled cleanup.
  Worth revisiting if persistent abuse becomes an issue.
- **Managed rules are opaque** — AWS updates them without notice.
  Sampled requests and CloudWatch metrics are the detection mechanism
  for unexpected blocking.
- **Blocking from day one** — managed rules are in block mode, not
  count (dry-run) mode. Acceptable because the app is not yet receiving
  production traffic. For a production migration with existing traffic,
  start with `count {}` on `override_action`, observe what gets
  flagged, then switch to `none {}`.

## Where it breaks / how to improve

- **No WAF logging** — the richest source of per-IP traffic data.
  Priority to enable once the app has real traffic, for threshold
  tuning. See the "Metrics and tuning" section above.
- **No alarms on blocked-request spikes** — a sudden increase in
  `BlockedRequests` could mean an attack (good) or a false positive
  (bad). An alarm helps distinguish quickly.
- **Rate limit is global per IP** — no path-based differentiation.
  More granular limits per path require additional rules with
  `scope_down_statement` conditions.
- **No request body inspection size override** — default is 16 KB for
  CloudFront WAF. Payloads larger than 16 KB are only partially
  inspected.
- **Shared-IP risk** — multiple users behind a corporate NAT or VPN
  share a source IP. For Conflow's current user base (individuals and
  small teams), this is unlikely to cause false positives, but worth
  monitoring via WAF logs if enterprise users appear.
