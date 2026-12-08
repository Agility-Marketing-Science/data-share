---
name: client-data-share
description: >
  Set up a data share that sends Agility data to a client through BigQuery and GCS, in a dedicated
  GCP project. Creates the project
  agility-<client>-data-share, a <client>-ingest GCS bucket with a custom ingest role, the agility /
  <client> / <client>_source BigQuery datasets, and two default daily feeds (conversion_details and
  daily_ad_spend), each a scheduled query in wired-method-217616 that exports parquet deltas to
  gs://<client>-ingest/agility/ and records what was sent. Runs them right away so the pipeline is
  live, and can reset a feed to resend it after custom changes. Use when someone wants to share
  data with a client, set up a client data share or ingest
  bucket, send Agility spend or conversions to a client's Snowflake/Domo/warehouse, change or
  refresh a feed in an existing share, or (as custom work) receive a client's own files.
---

# Client data share

One GCP project per client. By default the skill builds the infrastructure and **two outbound
feeds**, creates their scheduled queries, and runs them immediately so the plumbing is complete
end to end. Anything client-specific (extra columns, other feeds, inbound files from the client)
is custom work done afterwards, then the feed is reset and re-sent.

```
wired-method-217616                                        agility-<client>-data-share
  bi_prod.conversion_details ──┐  scheduled queries        
  reds_s3.impressions_all ─────┤  (marketing-science SA)   
                               ├── EXPORT parquet ───────▶ gs://<client>-ingest/agility/<feed>/year=/month=/day=/delta_HHMMSS_*.parquet ──▶ client
                               └── INSERT rows sent ─────▶ agility.<feed>   (tracking table, sent_at)
```

## Default feeds

| Feed | Source | Columns | Sent | Key (never sent twice) |
|---|---|---|---|---|
| `conversion_details` | `bi_prod.conversion_details`, one tag type (default Purchase Complete), `ifnull(dedup_flag,1)=1` | `advertiser`, `conversion_id`, `conversion_time_utc`, `order_id`, `psa_sample_assignment` (only if the advertiser has PSA), `sent_at` | completed days; late-arriving conversions go out when they land | `conversion_id` |
| `daily_ad_spend` | `reds_s3.impressions_all` (PSA spend excluded) + `reds_s3.campaign`, `reds_s3.ad_group` names | `spend_date_utc`, `campaign_id`, `campaign_name`, `adgroup_id`, `adgroup_name`, `spend` (USD), `sent_at` | day D on D+1 at 12:00 UTC, once D has fully loaded | `(spend_date_utc, adgroup_id)` |

Why 12:00 for spend: `impressions_all` loads hourly files in hour order, in batches at about 02:00,
10:00 and 18:00 UTC. Day D is usually complete by D+1 02:06, but sometimes its last hours only
come in the 10:00 batch. At 01:00 only about 65% of D has landed, and a sent day is never revised,
so never schedule spend before ~11:00. The query also refuses to send D until the advertiser's rows reach 23:00 on D.

`daily_ad_spend` is named for what it holds, not its grain, so the grain (ad group today) can change without renaming the table, folder or scheduled query.

`psa_sample_assignment` is `treatment` if the first or last touch came from a non-PSA audience; otherwise it's `control`.

## Files

| File | Use |
|---|---|
| `templates/share.env.example` | config for one client; every name derives from `CLIENT` |
| `scripts/setup_share.sh` | project, APIs, bucket, custom role, SAs, IAM, datasets. Dry run unless `APPLY=1`; checks each resource first, so re-runs are safe |
| `templates/outbound_conversion_details.sql`, `templates/outbound_daily_ad_spend.sql` | the default feeds |
| `scripts/render_feeds.sh` | fills the two feed templates from `share.env` (drops PSA lines when `INCLUDE_PSA=0`) |
| `scripts/create_scheduled_query.py` | creates/updates a scheduled query (failure email, run-as SA, `--run-now`). Dry run unless `--apply` |
| `scripts/teardown_share.sh` | deletes a share: its scheduled queries in wired-method, then the project. Dry run unless `APPLY=1 CONFIRM=<PROJECT_ID>` |
| `scripts/reset_feed.sh` | clears a feed's GCS files and tracking table so it re-sends from `START_DATE`. Dry run unless `APPLY=1` |
| `templates/outbound_export.sql` | blank pattern for a custom outbound feed |
| `templates/inbound_*.sql` | custom work only: external tables + daily load for files the client sends us |

## Workflow

### 1. Intake

Ask in one go for anything you don't have yet:

- **Client slug and display name** (e.g. `acme`, "Acme"). The slug is **11 characters at most**: GCP project IDs cap at 30, and `agility-` + `-data-share` take 19. Suggest a short form for a long name (`lloyd-co`, not `lloyd-companies`). It's permanent once the project exists. The display name has a 30-character cap too: "Agility <name> Data Share" leaves 11 for the name, so shorten it if needed (it can be renamed later). Check that `agility-<slug>-data-share` is free: `gcloud projects describe`.
- **Advertiser(s).** Look them up with the Agility Analytics MCP (no gcloud auth needed): match the name case-insensitively on `advertiser` or `partner_company_name` in `wired-method-217616.marketing_science_utility.advertisers`, and confirm the match with the user. A partner can have several advertiser ids (one per location or brand, say), so ask which are in scope.
  - The `dsp` column must be `ttd`. Both feeds read Trade Desk tables; a Walmart DSP client is custom work.
  - `visible_psa` = true → `INCLUDE_PSA=1`; false → `0`.
  - `marketing_science_utility.tracking_tag_info` must have a tag of the chosen type for that advertiser (default `Purchase Complete`). If there isn't one, ask which type to send.
- **START_DATE**: the first day to send. The first run backfills everything from it, so suggest the client's start with Agility or the contract start.
- **How the client reads the bucket**:
  - Snowflake → their storage integration SA (`DESC STORAGE INTEGRATION` → `STORAGE_GCP_SERVICE_ACCOUNT`).
  - Their own GCP principal → grant that directly.
  - A BI tool reading BigQuery → set `BI_TOOL`.

  If they don't know yet, build without it and re-run setup later.
- **Where to keep the client's folder** (`share.env`, rendered SQL). Per the user's file rules, ask; never put it directly in `~/Documents/projects`.

Schedules default to 12:00 UTC for both feeds. Don't ask about them unless the user brings it up.

### 2. Infrastructure

**Which account.** Build the infrastructure as the user's own `@agilityads.com` account, not a
service account or a shared one such as data-engineering@. Run `gcloud config get account` and
show the user the result. If it isn't their personal account, stop and ask them to switch
(`! gcloud config set account <their email>`). A person has to do this; the marketing-science SA can't:
- `roles/resourcemanager.projectCreator` is granted to `domain:agilityads.com`, which covers people only.
- Linking billing needs `billing.user` or `billing.admin` on `017B79-8DC01E-696245`. If the account lacks it, setup fails at the billing step: ask a billing admin to grant it, or to run that step.
- Creating the scheduled queries to run as marketing-science needs `iam.serviceAccounts.actAs` on that SA.

Check both before applying anything:

```bash
T="$(gcloud auth print-access-token)"
curl -s -X POST -H "Authorization: Bearer $T" -H "Content-Type: application/json" -H "x-goog-user-project: wired-method-217616" \
	"https://cloudbilling.googleapis.com/v1/billingAccounts/017B79-8DC01E-696245:testIamPermissions" \
	-d '{"permissions":["billing.resourceAssociations.create"]}'
curl -s -X POST -H "Authorization: Bearer $T" -H "Content-Type: application/json" \
	"https://iam.googleapis.com/v1/projects/wired-method-217616/serviceAccounts/marketing-science@wired-method-217616.iam.gserviceaccount.com:testIamPermissions" \
	-d '{"permissions":["iam.serviceAccounts.actAs"]}'
```

Each must echo its permission back; an empty `permissions` list means the account lacks it,
directly or through a group. Missing billing → a billing admin grants `billing.user` or links the
project. Missing actAs → an IAM admin grants `roles/iam.serviceAccountUser` on the marketing-science SA.

If `bq` or `gcloud` fails with "Reauthentication failed", ask the user to run
`! gcloud auth login --enable-gdrive-access`.

```bash
scripts/setup_share.sh <folder>/share.env          # show the dry run to the user
APPLY=1 scripts/setup_share.sh <folder>/share.env  # only after they say yes
```

### 3. Default feeds: create and run them now

The user wants the GCS sync live straight away so the plumbing is proven, even if custom work
will reset it later.

```bash
source <folder>/share.env
scripts/render_feeds.sh <folder>/share.env <folder>/sql
bq query --dry_run --use_legacy_sql=false --project_id=wired-method-217616 < <folder>/sql/conversion_details.sql
bq query --dry_run --use_legacy_sql=false --project_id=wired-method-217616 < <folder>/sql/daily_ad_spend.sql

for f in conversion_details:"$CONVERSIONS_SCHEDULE" daily_ad_spend:"$SPEND_SCHEDULE"; do
	feed="${f%%:*}"; sched="${f#*:}"
	scripts/create_scheduled_query.py --project wired-method-217616 \
		--name "${PROJECT_ID}__agility__${feed}" --schedule "${sched}" \
		--sql "<folder>/sql/${feed}.sql" \
		--service-account marketing-science@wired-method-217616.iam.gserviceaccount.com \
		--run-now            # show the dry run, then add --apply
done
```

Before you `--apply`, tell the user the backfill size. Query the row counts since `START_DATE`
through the Analytics MCP; impressions_all spans at most 93 days per query there, so for longer
ranges give a per-quarter estimate or skip it.

### 4. Verify

- `bq ls --transfer_run --run_attempt=LATEST <config name>` shows SUCCEEDED for both.
- `gcloud storage ls -r gs://<bucket>/agility/` shows one `delta_*.parquet` folder per feed.
- `select count(*), min(<date col>), max(<date col>), max(sent_at) from <project>.agility.<feed>` covers `START_DATE` through yesterday (before 12:00 UTC, spend only reaches the day before).
- Spot-check one day of spend against the Analytics MCP's spend for the same advertiser and day.

### 5. Hand off

Write a short note for the client: the bucket and the `agility/<feed>/` prefixes; the Hive
`year=/month=/day=` layout (the partition is the **send** date, not the data date); every column
with its type and meaning; run times in UTC; that each day's conversions and spend arrive the next day around 12:00 UTC; and that each file is a delta, so they should append, never replace.
For a BI SA key: send it through a secure channel, never email or Slack, and keep no copy in the folder.

## Custom work and refreshing a feed

Once the defaults are live, the user makes client-specific changes (extra columns, different
filters, other feeds). For a change to an existing feed:

1. Edit `<folder>/sql/<feed>.sql`, keeping the four-step shape: tracking table → delta → export → insert. The tracking table's column list must match the delta plus `sent_at`.
2. `scripts/reset_feed.sh <folder>/share.env <feed>`. It deletes that feed's GCS files and drops its tracking table. Dry run first, then `APPLY=1`.
3. `scripts/create_scheduled_query.py ... --update --run-now --apply` with the changed SQL. It re-sends everything from `START_DATE`.

Resetting is fine before the client starts reading. Once they're consuming files, warn the user
that past files vanish and their side must reload too.

A **new** outbound feed starts from `templates/outbound_export.sql`, with its own folder under
`agility/` and the scheduled query name `<PROJECT_ID>__agility__<feed>`.

**Inbound** (client sends files to us) is custom. It uses the `<client>` and `<client>_source`
datasets, which setup creates empty, plus `templates/inbound_external_tables.sql` and
`templates/inbound_daily_load.sql`.
Create that daily load in the share project, running as the user, so its failure email reaches a person.

## Tearing a share down

For a test share or a client that has left. Show the dry run, and get the user's explicit yes
naming the project before applying. It deletes the client's files, and their history with them.

```bash
scripts/teardown_share.sh <folder>/share.env
APPLY=1 CONFIRM=<PROJECT_ID> scripts/teardown_share.sh <folder>/share.env
```

It removes the scheduled queries first, so nothing runs against a dead bucket, then deletes the
project, which takes the bucket, datasets and service accounts with it. A deleted project can be
restored for 30 days (`gcloud projects undelete <PROJECT_ID>`). Its ID, and so that client slug, can
never be reused, so give test shares a throwaway slug such as `zz-test`.

## Monitoring

The feeds run as the marketing-science SA, so a failure email would go nowhere. Check them with
`bq ls --transfer_config --transfer_location=US --project_id=wired-method-217616 | grep <client>`,
or set up a Pub/Sub notification or log-based alert if the user wants one.
