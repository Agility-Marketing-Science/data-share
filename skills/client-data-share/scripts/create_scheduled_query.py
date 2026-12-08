#!/usr/bin/env python3
"""Create or update a BigQuery scheduled query from a .sql file.

Uses the Data Transfer REST API, because the bq CLI can't set failure emails.
Dry run by default: prints the request. Pass --apply to send it.

	create_scheduled_query.py --project wired-method-217616 \
		--name agility-acme-data-share__agility__daily_ad_spend \
		--schedule "every day 12:00" --sql out_spend.sql \
		--service-account marketing-science@wired-method-217616.iam.gserviceaccount.com

If a config with the same display name already exists in the project, the call
refuses unless --update is given; then it patches the query and schedule in place.
"""
import argparse
import datetime
import json
import subprocess
import sys
import urllib.parse
import urllib.request

API = "https://bigquerydatatransfer.googleapis.com/v1"


def token():
	return subprocess.check_output(["gcloud", "auth", "print-access-token"], text=True).strip()


def call(method, url, body=None):
	req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None)
	req.add_header("Authorization", f"Bearer {token()}")
	req.add_header("Content-Type", "application/json")
	try:
		with urllib.request.urlopen(req) as r:
			return json.load(r)
	except urllib.error.HTTPError as e:
		sys.exit(f"{e.code} {e.reason}: {e.read().decode()}")


def find(parent, name):
	url = f"{API}/{parent}/transferConfigs?dataSourceIds=scheduled_query&pageSize=1000"
	while url:
		res = call("GET", url)
		for c in res.get("transferConfigs", []):
			if c["displayName"] == name:
				return c
		tok = res.get("nextPageToken")
		url = f"{API}/{parent}/transferConfigs?dataSourceIds=scheduled_query&pageSize=1000&pageToken={tok}" if tok else None
	return None


def main():
	ap = argparse.ArgumentParser()
	ap.add_argument("--project", required=True, help="project the config lives in (and bills to)")
	ap.add_argument("--location", default="us")
	ap.add_argument("--name", required=True, help="display name")
	ap.add_argument("--schedule", required=True, help='e.g. "every day 12:00" (UTC)')
	ap.add_argument("--sql", required=True, help="path to the query file")
	ap.add_argument("--service-account", help="run as this SA; omit to run as you")
	ap.add_argument("--no-failure-email", action="store_true", help="failure email goes to the owner; on by default")
	ap.add_argument("--update", action="store_true", help="patch an existing config with this name")
	ap.add_argument("--run-now", action="store_true", help="start a manual run right after creating/updating")
	ap.add_argument("--apply", action="store_true")
	a = ap.parse_args()

	query = open(a.sql).read()
	if "{{" in query:
		sys.exit(f"{a.sql} still has unfilled {{{{PLACEHOLDERS}}}}")

	parent = f"projects/{a.project}/locations/{a.location}"
	body = {
		"displayName": a.name,
		"dataSourceId": "scheduled_query",
		"schedule": a.schedule,
		"params": {"query": query},
		"emailPreferences": {"enableFailureEmail": not a.no_failure_email},
	}
	qs = {}
	if a.service_account:
		qs["serviceAccountName"] = a.service_account

	existing = find(parent, a.name)
	if existing and not a.update:
		sys.exit(f"'{a.name}' already exists: {existing['name']} (use --update to patch it)")

	if existing:
		qs["updateMask"] = "params,schedule,emailPreferences" + (",serviceAccountName" if a.service_account else "")
		method, url = "PATCH", f"{API}/{existing['name']}"
	else:
		method, url = "POST", f"{API}/{parent}/transferConfigs"
		# A new config with no start time runs at once. With --run-now that makes two runs at
		# the same moment, which both see an empty tracking table and can send rows twice.
		# A start time a few minutes ahead holds the first scheduled run to the next slot.
		start = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=5)
		body["scheduleOptions"] = {"startTime": start.strftime("%Y-%m-%dT%H:%M:%SZ")}
	if qs:
		url += "?" + urllib.parse.urlencode(qs)

	print(f"{method} {url}")
	print(json.dumps({**body, "params": {"query": f"<{len(query)} chars from {a.sql}>"}}, indent=1))
	if a.run_now:
		print("then: POST :startManualRuns (run now)")
	if not a.apply:
		print("\nDRY RUN: pass --apply to send")
		return
	res = call(method, url, body)
	print(f"\nOK: {res['name']}  next run {res.get('nextRunTime')}  owner {res.get('ownerInfo', {}).get('email', '?')}")
	if a.run_now:
		now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
		run = call("POST", f"{API}/{res['name']}:startManualRuns", {"requestedRunTime": now})
		for r in run.get("runs", []):
			print(f"started run {r['name']}")
		print("check it with: bq ls --transfer_run --run_attempt=LATEST " + res["name"])


if __name__ == "__main__":
	main()
