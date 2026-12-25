# Running Debris at any size

One server and the compose file in this repository run Debris for a single
app or a small company. The same image, on the same kind of database, runs it
for a national news app. This page says what to change on the way, and when.

Count **devices a day**: each device on OS 27 or later that opens an app with
Debris in it counts once a day, whatever else it does. A news app with ten
million readers has far fewer such devices than readers.

| Devices a day | What to run | Section |
|---|---|---|
| Up to 10,000 | One small server, everything in one process | [Small](#up-to-10000-devices-a-day) |
| About 100,000 | One server, the dashboard in its own process | [Medium](#about-100000-devices-a-day) |
| About 1 million | Several upload processes, a managed database, flood protection | [Large](#about-1-million-devices-a-day) |
| 10 million or more | The same parts, more of them, and sampled metrics | [Very large](#10-million-devices-a-day-or-more) |

Nothing here needs a second kind of database, partitioned tables, a read
replica or a connection pooler. [What isn't needed](#what-isnt-needed-and-when-it-would-be)
says when each would be.

## Up to 10,000 devices a day

Use `Server/docker-compose.prod.yml` as it ships, behind the Caddy or nginx
config in `Server/deploy`. [Deploy on one server](deploy.md) has the steps,
from a new server to a signed-in dashboard.

- **Server:** 2 CPUs, 4 GB of memory, 40 GB of disk.
- **Settings:** the defaults. No sampling, six months of reports.
- **Backups:** copy the dumps off the server
  (`deploy/docker-compose.offsite.yml`), and practise one restore.
- **Monitoring:** an outside check on `/api/v1/ready`, and an alert when the
  disk passes 80%.

Nothing built for larger fleets needs attention at this size. Daily summaries
are built by the same process, a page brings them up to date when it opens,
and no setting on this page has to be set.

## About 100,000 devices a day

Still one server and one database, with the dashboard in a process of its
own. The two can't then take each other down, and the process that faces the
internet holds no sign-in credentials.

- **Server:** 4 CPUs, 8 to 16 GB of memory, 160 GB of disk.
- **Layout:** [`docker-compose.split.yml`](../Server/deploy/docker-compose.split.yml)
  over the production file, with
  [`Caddyfile.split`](../Server/deploy/Caddyfile.split) in front. Keep the
  dashboard's hostname off the public internet if your CI can still reach it
  to upload symbols.
- **Postgres:** `shared_buffers` at a quarter of the server's memory, and
  `shm_size: 256mb` on its container.
- **Settings:** the default daily limits hold to about 240,000 devices a day.
  Raise `INGEST_DAILY_ROW_LIMIT` to 500,000 for headroom in a bad release.
- **Monitoring:** add the age of the summaries (Dashboard ▸ Ops) and the share
  of uploads answered 429 or 503.

## About 1 million devices a day

Now a machine failing shouldn't stop reports, and the endpoint is worth
attacking.

- **Uploads:** two processes with `DEBRIS_ROLES=ingest` (1 or 2 CPUs, 1 GB
  each) behind a load balancer.
- **Team:** one process with `DEBRIS_ROLES=dashboard,symbols,jobs` (2 CPUs,
  1 GB) on a private network.
- **Database:** Postgres 17, 4 CPUs, 16 GB of memory, 200 GB of disk, with a
  standby that takes over. 8 CPUs and 32 GB if you don't sample metrics. See
  [Managed Postgres](#managed-postgres).
- **In front:** [flood protection](#flood-protection).
- **Daily limits:** five times a normal day. Without sampling that is about
  a million rows and 2.3 GB, so `INGEST_DAILY_ROW_LIMIT=5000000` and
  `INGEST_DAILY_BYTE_LIMIT=12000000000`.
- **Backups:** the provider's point-in-time recovery over 7 days, and a weekly
  dump kept elsewhere for four weeks.
- **Upgrades:** one process at a time. Debris's migrations add to the schema
  and don't rename or remove, so the previous version keeps working beside
  the new one. Run `migrate-locked` first, or let the first new process do it.

## 10 million devices a day or more

The same parts, more of them.

- **Uploads:** four ingest processes across two zones, either zone able to
  carry the load alone.
- **Team:** two dashboard processes. Give `jobs` to one of them, or to both:
  a lock in the database lets one at a time do the work.
- **Database:** 8 CPUs, 64 GB of memory, 500 GB of disk, standby in another
  zone.
- **Sampled metrics:** 2% of devices, still 200,000 a day, and every crash.
  See below.
- **Call stacks:** `STACKS_PER_GROUP_PER_DAY=100` keeps the database near
  160 GB, against about 420 GB with every stack. Both are worked out from the
  row sizes [below](#what-was-measured).
- **Daily limits:** `INGEST_DAILY_ROW_LIMIT=3500000`,
  `INGEST_DAILY_BYTE_LIMIT=20000000000`.
- **A bad release:** if a fifth of users crash in a day, that is two million
  reports. The daily limit stops storing them after the first few hundred
  thousand, which is plenty to find the bug, and the phones keep the rest for
  the next day.

Without sampling this tier would take about 7,000 uploads a second at its
peak and a 550 GB database, and adding up a day about ten minutes, most of it
spent on counting users. Those are estimates from the million-device run, not
measurements. Test on a copy first.

## Storing less

| Setting | Where | What it does |
|---|---|---|
| `metrics_sample_rate` | the app's `DebrisConfig.plist` | That fraction of devices sends daily metrics. Nothing is sent by the rest, so uploads fall too. Changing it takes an app release. |
| `INGEST_METRICS_SAMPLE_RATE` | ingest processes | Stores metrics from that fraction of devices and discards the rest on arrival. Works at once; saves storage, not uploads. |
| `STACKS_PER_GROUP_PER_DAY` | ingest processes | Stores that many call stacks per crash group, app version and day. Later reports count in full without one. |
| `METRICS_RAW_DAYS` | the `jobs` process | Days to keep each metrics report after it has been added up. Default 14. |
| `RETENTION_MONTHS` | the `jobs` process, backups | How long everything else is kept. Default 6. |

Sample metrics before you sample crashes. One day's metrics say much the same
on every phone, so a small share of a large fleet measures it well. A rare
crash may happen on ten phones, and sampling would hide it. `sample_rate`
applies to both, so leave it at 1.

Every figure on the dashboard is weighted by the rates, per device and
separately for metrics and crashes, so the two can differ and can change at
any time. After metrics are cut to a smaller share, version adoption reads
low for up to 30 days, while the phones that no longer send metrics age out.

## When uploads arrive

Uploads come when people open the app, so a push notification makes the day's
peak. If a fifth of a day's devices open the app within five minutes, a
million-device fleet sends about 700 requests a second.

- The SDK sends crashes at once and holds daily metrics for a random time up
  to `metrics_upload_spread` seconds (default 300). An app closed sooner
  sends them the next time it opens.
- A process that is full answers 503 and names a random time, one to five
  minutes, to come back. The phones keep their reports and do.
- After a day's limit is spent the answer is 429 until midnight UTC, with the
  same effect.

A late report is filed under the day it arrives, so nothing needs redoing.

## Flood protection

Any public endpoint can be flooded. On one small server your provider's
network protection is usually enough: being down for an hour delays reports
and loses none, because the SDK keeps them until they are accepted. An app
big enough to be a target needs something in front that can absorb an attack,
and that means a CDN.

A CDN decrypts the traffic, so it sees each phone's address beside what the
phone sends. Debris promises that no address is kept anywhere on the way, so
**the CDN's own records decide which one you can use**. As of December 2026:

| | What it records about a request | Can it be off? |
|---|---|---|
| Amazon CloudFront with AWS WAF | [Access logs](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/AccessLogs.html) with the address, and [samples of recent requests](https://docs.aws.amazon.com/waf/latest/developerguide/web-acl-testing-view-sample.html) | Yes, both |
| Cloudflare | Security Events keep the address of every request a rule acts on, for up to 31 days | We found no way |
| Fastly | Client addresses for up to two business days | We found no way |

So the layout we recommend is CloudFront and AWS WAF in front of the device
hostname only:

```
phones → CloudFront + WAF → private load balancer → ingest processes → Postgres
team, CI → VPN or access gateway → dashboard process ────────────────┘
```

1. **A hostname for devices alone** (`PUBLIC_BASE_URL`), and another for the
   dashboard (`DASHBOARD_BASE_URL`).
2. **No logs.** Leave CloudFront's standard and real-time logs off and WAF
   logging off, and deny turning them on by policy. Set
   `SampledRequestsEnabled` to `false`
   [in the web ACL and in every rule](https://docs.aws.amazon.com/waf/latest/APIReference/API_VisibilityConfig.html).
   The load balancer's access and connection logs stay off too, and its
   subnets have no flow log.
3. **No address passed on.** CloudFront adds `X-Forwarded-For`. Set the load
   balancer's `routing.http.xff_header_processing.mode` to
   [`remove`](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/x-forwarded-headers.html),
   so it goes no further. Debris never reads the header either way.
4. **A private origin.** Put the load balancer in private subnets behind a
   [VPC origin](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html),
   so nobody can go around the CDN.
   Outside AWS, let only
   [CloudFront's published address ranges](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/LocationsOfEdgeServers.html)
   reach your proxy, and have it refuse requests without
   [a secret header CloudFront adds](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/add-origin-custom-headers.html).
   `nginx.conf` limits public addresses, so list those ranges there too.
5. **Only what the SDK sends.** Cache nothing. Allow `POST` to
   `/api/v1/reports` and `/api/v1/metrics`, and block everything else.
6. **A rate limit per address**, high enough for a mobile network that puts
   thousands of phones behind one: start at 2,000 in 5 minutes and watch the
   count metric. Have the rule
   [answer 429](https://docs.aws.amazon.com/waf/latest/developerguide/customizing-the-response-status-codes.html)
   with `Retry-After: 900`. WAF's usual 403 makes the SDK wait a whole day.
7. **No body rules.** AWS's core rule set blocks
   [bodies over 8 KB](https://docs.aws.amazon.com/waf/latest/developerguide/aws-managed-rule-groups-baseline.html),
   and reports go up to 5 MB. Leave that rule group out of this web ACL.

What this does and doesn't keep. AWS holds the addresses it is limiting
[while it limits them](https://docs.aws.amazon.com/waf/latest/developerguide/listing-managed-ips.html),
up to 10,000 at a time, and anyone with access to the AWS account can list
them. They belong to whoever is sending a flood, or to a busy mobile network,
and nothing ties them to a report. Its documentation doesn't say how long a
stopped address stays on the list. If that matters to you, say so in your
privacy policy.

At a million devices a day this costs roughly $50 a month at December 2026
prices, about half for
[CloudFront](https://aws.amazon.com/cloudfront/pricing/pay-as-you-go/) and
half for [WAF](https://aws.amazon.com/waf/pricing/). A request WAF blocks is
billed like any other, unless WAF's own DDoS rule group blocked it, so set a
billing alarm. CloudFront's
[flat-rate plans](https://aws.amazon.com/cloudfront/pricing/) don't count
blocked requests; we haven't checked that they allow everything above.

A CDN doesn't stop someone who took the upload key out of your app from
sending believable reports slowly. The daily limit bounds what they can
store, and they can use that limit up. The rate limit per address makes it
slow, and rotating the key takes an app release.

In an attack the app itself never notices. Reports wait on the phone until
they are accepted.

If your company requires Cloudflare or Fastly, they can go in front of the
dashboard, which only your team opens. In front of the device hostname, "no
address is kept anywhere" stops being true, and your privacy wording has to
say so. If Cloudflare runs your DNS, set the device hostname to "DNS only".

## Keeping addresses out of every layer

| Layer | What it records unless told otherwise | Setting |
|---|---|---|
| Caddy, nginx | nginx logs every request's address; Caddy's error log can | The configs in `Server/deploy` turn both off |
| AWS load balancer | Nothing; its access logs hold addresses when on | Leave off, deny by policy; `X-Forwarded-For` mode `remove` |
| Network flow logs | Nothing until one is created | None on the load balancer's subnets |
| CDN, firewall | See [Flood protection](#flood-protection) | |
| Debris | Nothing; a test fails if an address is read or logged | |
| Postgres | Debris's address, never a phone's; a slow-query log can print an install token | `log_error_verbosity=terse`, `log_parameter_max_length=0`, also when managed |
| Backups, standbys | The whole database, for as long as a copy is kept | Keep windows of weeks; no bucket versioning; archived logs no longer than the dumps |
| Monitoring | Whatever the agent collects | No request tracing on the device endpoint |

A report deleted by retention survives in backups until the oldest one goes:
five weeks with the shipped script, as long as new dumps succeed.

In front of the device hostname, keep these as well:

- Any proxy's body limit must be above Debris's own 5 MB, so the answer is
  Debris's. The SDK deletes a report only when Debris refuses it.
- Behind a load balancer every phone comes from the same few addresses. Limit
  by address at the outermost layer only. `nginx.conf` skips private
  addresses; add yours if they are public.

## Managed Postgres

Any Postgres 17 works. Debris needs one ordinary database and no extensions.

- Set `DATABASE_URL` in `.env` with `?sslmode=require`. For a provider with
  its own certificate authority (RDS, Cloud SQL), mount its bundle into the
  container and point `DATABASE_CA_FILE` at it.
- Debris keeps its connections open and uses session locks for migrations,
  retention and summaries, and it sends `TimeZone` and, for the dashboard,
  `statement_timeout` when it connects. A pooler in transaction mode breaks
  both, so connect directly, or through one in session mode that passes
  startup parameters.
- Connections: each process opens up to
  `DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP` (4) per CPU, and 2 more per CPU
  if it serves the dashboard. Four ingest processes with one CPU and two
  dashboards with two come to 40.
- A standby that must confirm each commit adds a few milliseconds to it. One
  app still manages about 1,500 uploads a second with 2 ms added.
- Set the two logging parameters in the table above, and the provider's
  backup window to 7 days.

## What was measured

In December 2026, with the server and Postgres 17 in containers on one
laptop, the server held to 2 CPUs and 512 MB of memory (4 CPUs for the upload
process in the million-device runs). A synthetic fleet: one metrics report per
device a day, one device in twenty also reporting a crash or a hang.

| | 100,000 devices a day, 60 days | 1 million devices a day, 31 days |
|---|---|---|
| Slowest dashboard page, opened alone | 0.28 s | 0.30 s |
| Adding up one past day | about 5 s | about 40 s |
| Server memory, at most | 26 MB | 41 MB |

At a million devices a day:

- **Upload speed, one app:** 2,100 to 2,500 a second. With 2 ms added to each
  commit, as a standby would, 1,400 to 1,550.
- **A push notification:** 700 uploads a second for 20 seconds, with those
  2 ms. All of about 14,000 were accepted, half within 8 ms and 95% within
  25 ms. With 20 people clicking through the dashboard at the same time, 95%
  were accepted within 42 ms, and 99% of pages opened within 1.7 seconds.
- **Right after Postgres restarts** nothing is in its cache, and uploads take
  one to three seconds for the first half minute. None failed.
- **The dashboard stopped dead** in the middle of a run: every upload was
  accepted.
- **Too many uploads:** offered 4,000 and 8,000 a second, the server accepted
  1,545 and 1,270 and answered the rest 503, in 146 MB or less, and was back
  to normal straight after.
- **Today's figures** take 33 to 57 seconds to add up, so they are refreshed
  every 30 to 45 minutes. At 100,000 devices a day it is every few minutes,
  and on a small server every page shows the latest report.
- **Size:** a metrics report takes about 1.4 KB with its indexes, a crash
  report 4.2 KB, an install token 170 bytes. A month of daily summaries is
  under 120 MB.

Ten million devices a day was not run, only worked out from these.

[`scripts/load`](../scripts/load/README.md) has the tools, so you can seed a
fleet of your own size and time it on your own hardware.

## What isn't needed, and when it would be

| | When to reconsider |
|---|---|
| Partitioned tables | The nightly purge takes over 10 minutes, or indexes outgrow memory |
| A read replica | Dashboard queries visibly slow uploads |
| A connection pooler | Connections over all processes pass about 80 |
| A column store such as ClickHouse | About ten million devices a day with every raw report kept for six months. It would run beside Postgres, not replace it |
