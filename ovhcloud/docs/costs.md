# Costs: worked monthly example (DR-4)

Prices read 2026-09-18, verify before quoting. OVHcloud publishes list prices
at [ovhcloud.com/en/public-cloud/prices](https://www.ovhcloud.com/en/public-cloud/prices/)
and in the machine-readable catalog behind
[pricelist.ovh/public-cloud.html](https://pricelist.ovh/public-cloud.html);
prices below are the France (EUR) list prices from that catalog for the
`GRA11` region, which is this stack's default `region`. Prices change; treat
every number here as an estimate to re-verify at apply time, not a quote.

## Default sizing: b3-16 + db1-4 essential + 100 GB storage

This is the stack's own default (`instance_flavor = "b3-16"`,
`db_plan = "essential"`, `db_flavor = "db1-4"`), sized for evaluation and
light production, with an assumed 100 GB of DuckLake data at rest and 500 GB
of monthly egress to clients.

| Line item | Detail | Monthly cost (EUR) |
| --- | --- | --- |
| Compute instance | `b3-16`: 4 vCPU, 16 GB RAM. 0.1023 EUR/hour x 730 hours | 74.68 |
| Managed PostgreSQL | `essential` plan, `db1-4` flavor: 2 vCPU, 4 GB RAM, 80 GB storage, no HA | 54.46 |
| Object storage | Standard class, S3 API, 100 GB at 0.0070956 EUR/GB | 0.71 |
| Public egress | 500 GB out to clients | 0.00 (included) |
| S3 API requests | GET/PUT/LIST/DELETE against the DuckLake bucket | 0.00 (not billed) |
| **Total** | | **≈ 129.85** |

## Production sizing: i1-45 (local NVMe)

Swapping only `instance_flavor` to `i1-45` (8 vCPU, 45 GB RAM, local NVMe,
the flavor family the spec recommends for real analytics workloads; see
FR-5 and `docs/quickstart.md`), everything else unchanged:

| Line item | Detail | Monthly cost (EUR) |
| --- | --- | --- |
| Compute instance | `i1-45`: 8 vCPU, 45 GB RAM, local NVMe. 0.439 EUR/hour x 730 hours | 320.47 |
| Managed PostgreSQL | `essential` plan, `db1-4` flavor | 54.46 |
| Object storage | Standard class, S3 API, 100 GB | 0.71 |
| Public egress | 500 GB out to clients | 0.00 (included) |
| S3 API requests | GET/PUT/LIST/DELETE against the DuckLake bucket | 0.00 (not billed) |
| **Total** | | **≈ 375.64** |

OVHcloud's own console also lists a committed monthly rate for `i1-45` of
220.00 EUR/month for an instance that runs continuously all month, against
the 320.47 EUR the hourly consumption rate above works out to for the same
730 hours. Whether a Terraform-created instance is eligible for that rate,
or only an instance ordered through the OVH web console with a monthly
billing period selected, is worth confirming with OVH support before relying
on it; the table above uses the hourly consumption rate, which is what an
instance created through the OpenStack/Terraform provider is billed by
default.

## The hyperscaler contrast (DR-4)

The two line items that read "0.00" above are not rounding: on OVHcloud, S3
API calls are not a billed line item at all, and public egress at these
volumes is included in what you already pay for the instance and the bucket.
Both are structurally absent from the bill, not merely small.

On a hyperscaler, the same workload carries both as separate, metered line
items. Using AWS S3 in EU (Ireland, eu-west-1) as the comparison, at current
published list prices (approximate, USD, read 2026-09-18):

| Line item | AWS list price | This workload |
| --- | --- | --- |
| PUT/COPY/POST/LIST requests | ~$0.005 per 1,000 requests | usage-dependent; e.g. 1,000,000 requests -> ~$5.00 |
| GET/SELECT requests | ~$0.0004 per 1,000 requests | usage-dependent; e.g. 1,000,000 requests -> ~$0.40 |
| Data transfer out to internet | ~$0.09 per GB (first 10 TB/month tier) | 500 GB -> ~$45.00 |

Request counts are workload-dependent, so there is no single "the" AWS number
to put next to OVHcloud's 0.00; the point is structural, not a specific
dollar figure. Egress is the cleaner comparison because this workload's 500
GB/month is fixed: it is free on OVHcloud and roughly $45/month on AWS at
list price, before any request cost is added on top. Over a year, that gap
alone is more than a month's worth of the `b3-16` instance in this stack's
default sizing.

These AWS figures are current list prices at the time this document was
written and are approximate: AWS pricing tiers, currency, and discounts
(Free Tier, Savings Plans, negotiated enterprise pricing) can all change the
real number for a given account. Re-check
[aws.amazon.com/s3/pricing](https://aws.amazon.com/s3/pricing/) before
quoting a customer.
