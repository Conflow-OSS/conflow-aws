# Module: dns

## Purpose

Requests a TLS certificate from AWS Certificate Manager (ACM) and
proves domain ownership via a DNS validation CNAME in Cloudflare. The
output is a validated `certificate_arn` guaranteed to be in `ISSUED`
state, consumed by `modules/cdn` for CloudFront's HTTPS listener.

Despite the name, this module handles **certificate issuance and
validation only**. The CNAME record that points the domain at CloudFront
(`staging.conflow.app → d111xyz.cloudfront.net`) lives in
`infra/cdn.tf`, not here, to avoid a circular dependency: this module
outputs a certificate ARN that `modules/cdn` consumes, while the CNAME
needs the CloudFront domain name that `modules/cdn` outputs. Keeping the
CNAME at the `infra/` layer breaks the cycle.

## Resources

### `aws_acm_certificate.this` (certificate.tf)

The TLS certificate request.

- **`provider = aws.us_east_1`** — CloudFront requires its certificates
  to be in `us-east-1`, regardless of the stack's main region. This is a
  hard AWS constraint. The `configuration_aliases` block in `versions.tf`
  forces every caller to pass a `us-east-1`-aliased provider explicitly.
- **`validation_method = "DNS"`** — ACM generates a CNAME record that
  must exist in the domain's DNS to prove ownership. The alternative
  (email validation) requires human interaction and cannot be automated.
- **`create_before_destroy = true`** — if the certificate ever needs
  replacement (domain name change, forced reissue), the new one is
  created and validated before the old one is destroyed. This avoids a
  window where CloudFront has no valid certificate.

### `cloudflare_dns_record.validation` (certificate.tf)

Creates the DNS validation CNAME(s) in Cloudflare.

- **`for_each` over `domain_validation_options`** — ACM returns one
  validation record per domain on the certificate. With a single
  `domain_name` and no Subject Alternative Names (SANs), this produces
  exactly one record.
- **`proxied = false`** — critical. ACM queries this record directly to
  verify domain ownership. If Cloudflare proxied it (orange-cloud mode),
  ACM would see Cloudflare's proxy response instead of the CNAME target,
  and validation would fail or stall indefinitely.
- **`trimsuffix(..., ".")`** — ACM returns fully-qualified domain names
  with a trailing dot (standard DNS convention). Cloudflare's API does
  not accept trailing dots. The trim handles the format mismatch.

### `aws_acm_certificate_validation.this` (certificate.tf)

A waiter resource that blocks the apply until ACM confirms the
certificate has reached `ISSUED` status. This is what makes the
`certificate_arn` output safe to consume: downstream resources
(CloudFront) never receive a certificate ARN that has not been
validated.

- **`depends_on = [cloudflare_dns_record.validation]`** — explicit
  dependency ensuring the DNS records exist before the waiter starts
  polling ACM.

## The provider pass-through chain

The `us-east-1` provider requirement creates a chain that every layer
must maintain:

```
environments/staging/main.tf
  providers = { aws.us_east_1 = aws.us_east_1 }
    └─► infra/ module
        providers = { aws.us_east_1 = aws.us_east_1 }
          └─► modules/dns
              uses aws.us_east_1 for ACM resources
```

If any layer forgets the pass-through, OpenTofu errors at plan time
(it does not silently deploy the certificate to the wrong region).

## The domain-to-CloudFront CNAME (in `infra/cdn.tf`)

For completeness, the record that actually routes traffic is defined
outside this module:

```hcl
resource "cloudflare_dns_record" "app" {
  zone_id = var.cloudflare_zone_id
  name    = var.domain_name        # e.g. "staging.conflow.app"
  type    = "CNAME"
  content = module.cdn.distribution_domain_name
  ttl     = 300
  proxied = false                  # Cloudflare is pure DNS; CloudFront does the work
}
```

Also unproxied: CloudFront + AWS WAF handle edge caching, TLS
termination, and rate limiting. Cloudflare serves as a pure DNS
resolver.

## Outputs

- **`certificate_arn`** — sourced from
  `aws_acm_certificate_validation.this`, not from
  `aws_acm_certificate.this` directly. This guarantees the ARN always
  refers to a certificate that has already been validated and issued.

## Variables

- **`domain_name`** — the FQDN the certificate covers (e.g.
  `staging.conflow.app`). Also becomes the CloudFront distribution's
  `aliases` entry and the CNAME target.
- **`cloudflare_zone_id`** — the Cloudflare zone where validation
  records are created.
- **`validation_record_ttl`** — TTL for the validation CNAME. Defaults
  to 300s. Does not affect performance or cost; this record is only ever
  queried by ACM during initial validation and renewal.

## Trade-offs accepted

- **No SANs (Subject Alternative Names)** — the certificate covers
  exactly one domain. No wildcard, no additional subdomains. Fine for
  the current single-domain setup. Adding SANs requires
  `subject_alternative_names` on the certificate and the `for_each`
  already handles producing validation records for each.
- **Cloudflare as pure DNS, not a proxy** — `proxied = false` on all
  records means Cloudflare's DDoS protection and CDN features are not in
  the path. CloudFront + AWS WAF handle everything at the edge. This is
  intentional for a single-stack architecture, but means there is no
  Cloudflare layer to fall back on if CloudFront has issues.
- **Module name is broader than its scope** — `modules/dns` only handles
  certificate issuance and DNS validation. The actual
  domain-to-CloudFront CNAME lives outside it. The name was chosen for
  the logical grouping (DNS-touching concerns), not the full scope.

## Where it breaks / how to improve

- **Validation records must stay forever** — ACM auto-renews
  certificates before expiry (~13 months) by re-validating via the same
  DNS CNAME. If the Cloudflare validation record is manually deleted,
  renewal fails silently until the certificate expires, at which point
  CloudFront starts serving TLS errors.
- **No certificate-expiry alarm** — ACM certificates emit a
  `DaysToExpiry` CloudWatch metric. Wiring this into `modules/alerting`
  (e.g. alarm at 30 days remaining) would catch the validation-record-
  deleted scenario above before it becomes an outage.
- **Single domain only** — no wildcard (`*.conflow.app`) or
  multi-domain support. If the app ever needs a separate subdomain
  (e.g. `api.conflow.app` as its own CloudFront origin), this module
  would need `subject_alternative_names` or a second module instance.
