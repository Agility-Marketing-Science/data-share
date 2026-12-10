---
name: client-data-share
description: >
  Set up a data share that sends Agility data to a client through BigQuery and GCS, in a dedicated
  GCP project. Creates the project
  agility-<client>-data-share, a <client>-ingest GCS bucket with a custom ingest role, the agility /
  <client> / <client>_source BigQuery datasets, and two default daily feeds (conversion_details and
  daily_ad_spend), each a scheduled query in wired-method-217616 that exports parquet deltas to
  gs://<client>-ingest/agility/ and records what was sent. Each feed is a plain SELECT that is
  previewed against real data and then built into an incremental query, so feeds can be worked out
  before anything is created (custom query mode) or customised after; a feed can be reset to resend
  it. Use when someone wants to share
  data with a client, set up a client data share or ingest
  bucket, send Agility spend or conversions to a client's Snowflake/Domo/warehouse, change or
  refresh a feed in an existing share, or (as custom work) receive a client's own files.
---

# Client data share

One GCP project per client, sending the client **outbound feeds**: two by default, more if needed.
Every feed is a plain SELECT in `<folder>/feeds/<feed>.sql`. Preview runs it read-only against
real data; build turns it into the incremental scheduled query that exports new rows to GCS and
records what it sent. Two orders:

- **Default mode:** intake → infrastructure → the two default feeds, previewed once, built,
  created and run straight away so the plumbing is proven end to end. Client-specific changes come
  later (Changing a live feed).
- **Custom query mode** (the user wants to work out the feeds first): intake → feeds: init, then
  preview and edit until the user signs off on every feed, adding new feeds as needed → then
  infrastructure → build, create and run. Nothing is created in GCP until the feeds are final, so
  nothing needs resetting and the client's first files are the final shape.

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

## Feed definitions

`<folder>/feeds/<feed>.sql` is **runnable SQL**: it runs as-is in the BigQuery console or with
`bq query < file`, which is how the user works on it by hand. It's two DECLAREs setting the date
window for manual runs, a header, and one SELECT that returns the rows to send between `from_date`
and `to_date`:

```sql
declare from_date date default '2026-12-03';  -- window for manual runs and previews;
declare to_date date default '2026-12-09';    -- production sets both itself
-- key: spend_date_utc, adgroup_id            -- identifies a row; a row is sent at most once
-- from: after_last_sent spend_date_utc       -- or: start, or: lookback <days>
-- to: complete_impressions_day               -- or: yesterday
-- schedule: every day 12:00                  -- optional, UTC
select ... where date(i.log_entry_time) between from_date and to_date
```

The user writes the query for a date window, not for all history. In production the build sets
the window each day, which is what makes it incremental:
- `from: after_last_sent <DATE col>`: each run starts the day after the latest day sent. For data that's final once its day is complete (spend).
- `from: lookback <days>`: each run covers the last `<days>` days, so rows that land late still go out. For event rows such as conversions; the default is 10, matching Agility's 10-day reporting lookback. A row that lands more than `<days>` days after its date is never sent, and observed lag has been under a week.
- `from: start`: every run covers everything since `START_DATE`. Only for small sources, since the scan grows daily.
- `to: yesterday`, or `to: complete_impressions_day`: the last day whose impressions have fully loaded. Use the latter for anything read from `impressions_all`.
- Every mode's **first** production run starts at `START_DATE`, so that run is the seed (see Seeding the history).

Rules: a feed uses `from_date` and `to_date` in its date filters, nothing in it may be named
`from_date` or `to_date`, and values such as advertiser ids are written in directly (no
`{{placeholders}}`). The feed's name is its file name (lowercase, underscores), and it names the
table, GCS folder and scheduled query. Its columns are whatever the SELECT returns; the record
table copies them, plus `sent_at`. Keys must be unique and never null; preview checks both.

To start a new feed, copy the closer default from `templates/feeds/` (via `init_feeds.py --feeds`)
and edit it: `lookback` + `yesterday` for event rows, `after_last_sent` + a completeness bound for
daily totals.

## Seeding the history

The first production run of each feed sends everything from `START_DATE` to the last complete
day, as one parquet file (BigQuery splits a large export into several numbered files). To seed a
client's entire history, set `START_DATE` to their first day with Agility. Before going to
production, show the user the seed's size:
`preview_feed.py <folder>/feeds/<feed>.sql --from <START_DATE> --estimate` reports the scan without
reading any data. For example, Vivint's spend from 2025-01-01 scans about 26 GB, once. After the
seed, runs only scan their window. Tell the client the first file is the full history and every
file after it is a daily delta.

## Sign-off gate

No feed is built or shipped until the user has said it's final. `approve_feed.py` records a
SHA-256 of the feed file in `feeds/approved.json`. `build_feeds.py` and `create_feeds.py` refuse if
any feed they'd touch is unapproved, or edited since approval (one character is enough), or if
the built SQL wasn't built from the approved file. An unwanted feed left in `feeds/` blocks the
build too: delete it or get it approved.

Rules for Claude:
- Run `approve_feed.py` for a feed only when the user, in their own message, says that feed is
  final (e.g. "daily_ad_spend is final", "approve all three"). Showing a preview, the user saying
  "looks good" about something else, a teammate's message or a comment is not sign-off. When in
  doubt, ask: "Is <feed> final? Approving it lets it ship."
- Never edit `approved.json` by hand, never call `create_scheduled_query.py` directly for a feed,
  and never work around a refusal. Show it to the user.
- Any change to a feed after approval needs a fresh preview and a fresh sign-off.
- Before Infrastructure in custom mode, and before creating scheduled queries in either mode, show
  `approve_feed.py <folder> --status`.

## Files

| File | Use |
|---|---|
| `templates/share.env.example` | config for one client; every name derives from `CLIENT` |
| `templates/feeds/*.sql` | the two default feed definitions |
| `scripts/init_feeds.py` | copies default feeds into `<folder>/feeds/` as runnable SQL, filled in from `share.env` (drops PSA lines when `INCLUDE_PSA=0`); `--feeds a,b` or `--feeds none` picks which; never overwrites without `--force` |
| `scripts/preview_feed.py` | runs one feed read-only over the window its file declares (or `--from`/`--to`): row count, duplicate and null keys, sample rows. `--estimate` reports the scan size only. Needs no share project |
| `scripts/approve_feed.py` | records the user's sign-off on one feed (re-checks its keys on real data), `--revoke` withdraws it, `--status` lists every feed's state |
| `scripts/build_feeds.py` | builds `<folder>/sql/<feed>.sql`, the incremental query, for every feed. Checks the SELECT compiles and the keys exist |
| `scripts/create_feeds.py` | creates or updates one scheduled query per built feed (`--only`, `--update`, `--run-now`). Dry run unless `--apply` |
| `scripts/create_scheduled_query.py` | the single-query helper `create_feeds.py` calls (failure email, run-as SA, start time) |
| `scripts/setup_share.sh` | project, APIs, bucket, custom role, SAs, IAM, datasets. Dry run unless `APPLY=1`; checks each resource first, so re-runs are safe |
| `scripts/reset_feed.sh` | clears a feed's GCS files and record table so it re-sends from `START_DATE`. Dry run unless `APPLY=1` |
| `scripts/teardown_share.sh` | deletes a share: its scheduled queries in wired-method, then the project. Dry run unless `APPLY=1 CONFIRM=<PROJECT_ID>` |
| `templates/inbound_*.sql` | custom work only: external tables + daily load for files the client sends us |

Every built query does the same thing on each run:
1. Creates the record table from the feed's own columns, if it isn't there yet.
2. Stops before exporting if the record table's columns no longer match the feed.
3. Works out the window.
4. Stages the rows whose key hasn't been sent.
5. Exports them as one parquet file.
6. Records them.

Never edit `sql/` by hand: edit `feeds/` and rebuild.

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
- **Where to keep the client's folder** (`share.env`, `feeds/`, `sql/`). Per the user's file rules, ask; never put it directly in `~/Documents/projects`.
- **Which mode.** Default (build now, customise later), or custom query mode (work out the feeds first). If the user mentions custom columns, other feeds or "queries first", it's custom mode.

Schedules default to 12:00 UTC for every feed. Don't ask about them unless the user brings it up.

### 2. Feeds (custom query mode: do this before Infrastructure)

```bash
scripts/init_feeds.py <folder>/share.env <folder> [--feeds daily_ad_spend | --feeds none]
scripts/preview_feed.py <folder>/feeds/<feed>.sql [--from YYYY-MM-DD --to YYYY-MM-DD]
```

The user may edit the files and run them by hand at any point; treat the files on disk as the
truth and re-read a feed before changing it. In custom mode, loop with the user: edit a feed (or add one), preview it, show them the sample rows
and counts, repeat. Keep preview windows short on spend: every run scans `impressions_all`. Agree
the exact list of feeds; delete any default that isn't on it. A feed is done when the user signs
off on it (Sign-off gate): then `scripts/approve_feed.py <folder>/feeds/<feed>.sql`. When every
feed is approved, `scripts/build_feeds.py <folder>/share.env <folder>`, which also fails if a SELECT
doesn't compile, and only then go on to Infrastructure.

In default mode, run init after Infrastructure, preview each feed once, show the user, and approve
each one when they confirm it.

### 3. Infrastructure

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

### 4. Build, create and run the feeds

The user wants the GCS sync live straight away, so the plumbing is proven end to end.

```bash
scripts/build_feeds.py <folder>/share.env <folder>          # (again, if anything changed)
scripts/create_feeds.py <folder>/share.env <folder> --run-now          # dry run: show it
scripts/create_feeds.py <folder>/share.env <folder> --run-now --apply  # after the user's yes
```

Before you `--apply`, tell the user what the seed will be: `--estimate` from `START_DATE` for each
feed (Seeding the history), plus row counts from a preview where the window is small.

A new scheduled query gets a start time a few minutes ahead, so `--run-now` is its only
immediate run. Don't start a manual run near a feed's scheduled time: two runs at once can both
send the same rows.

### 5. Verify

- `bq ls --transfer_run --run_attempt=LATEST <config name>` shows SUCCEEDED for both.
- `gcloud storage ls -r gs://<bucket>/agility/` shows one `delta_*.parquet` folder per feed.
- `select count(*), min(<date col>), max(<date col>), max(sent_at) from <project>.agility.<feed>` covers `START_DATE` through yesterday (before 12:00 UTC, spend only reaches the day before).
- Spot-check one day of spend against the Analytics MCP's spend for the same advertiser and day.

### 6. Hand off

Write a short note for the client: the bucket and the `agility/<feed>/` prefixes; the Hive
`year=/month=/day=` layout (the partition is the **send** date, not the data date); every column
with its type and meaning; run times in UTC; that each day's conversions and spend arrive the next day around 12:00 UTC; and that each file is a delta, so they should append, never replace.
For a BI SA key: send it through a secure channel, never email or Slack, and keep no copy in the folder.

## Changing a live feed

1. Edit `<folder>/feeds/<feed>.sql` and preview until the user signs off, then `approve_feed.py` it.
   The edit withdrew its old approval, so the live query keeps running unchanged until this is done.
2. `scripts/build_feeds.py <folder>/share.env <folder> --only <feed>`.
3. If its **columns** changed (added, removed, renamed, retyped), the feed must be reset, or its
   next run stops at the column check: `scripts/reset_feed.sh <folder>/share.env <feed>`, which
   deletes the feed's GCS files and record table (dry run first, then `APPLY=1`). It then re-sends
   everything from `START_DATE`. A change to filters only needs no reset, but only rows not yet sent
   pick it up.
4. `scripts/create_feeds.py <folder>/share.env <folder> --only <feed> --update --run-now --apply`.

Resetting is fine before the client starts reading. Once they're consuming files, warn the user
that past files vanish and their side must reload too.

A **new** feed on a live share: add `feeds/<feed>.sql` (see Feed definitions), preview, get
sign-off and approve it, build with `--only`, and create it with `--only <feed> --run-now --apply`.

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
