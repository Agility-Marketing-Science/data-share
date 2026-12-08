# data-share

Claude Code skills for Agility client data shares.

## client-data-share

Sets up a dedicated GCP project, `agility-<client>-data-share`, that sends a client two daily
parquet feeds through GCS:

- `conversion_details`: one row per de-duplicated conversion
- `spend_by_adgroup`: spend per day, campaign and ad group

The feeds are BigQuery scheduled queries in `wired-method-217616` that run as the marketing-science
service account. Each one exports only the rows not sent yet, and records what it sent. See
[`skills/client-data-share/SKILL.md`](skills/client-data-share/SKILL.md) for the full workflow.

### Install

```bash
git clone <this repo> ~/general_dev/data-share
ln -s ~/general_dev/data-share/skills/client-data-share ~/.claude/skills/client-data-share
```

Then, in Claude Code, ask for something like "set up a data share for Acme". `/skills` should
list `client-data-share`.

### What you need

- `gcloud`, `bq` and `python3`, signed in with `gcloud auth login --enable-gdrive-access`
- To build a share: an agilityads.com account (project creation is open to the domain) with
  `billing.user` or `billing.admin` on billing account `017B79-8DC01E-696245`
- To create the scheduled queries: `iam.serviceAccounts.actAs` on
  `marketing-science@wired-method-217616.iam.gserviceaccount.com`
- The Agility Analytics MCP connector, for looking up advertisers

Every script prints what it would do and changes nothing until you pass `APPLY=1` or `--apply`.

### Don't commit

Each client's `share.env`, rendered SQL and any service account keys stay out of this repo;
`.gitignore` covers the usual names.
