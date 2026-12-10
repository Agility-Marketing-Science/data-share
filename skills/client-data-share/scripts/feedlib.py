"""Shared parsing for feed definitions (feeds/<feed>.sql) and share.env.

A feed definition is runnable SQL: paste it into the BigQuery console or pipe it to bq and it runs.
It is two DECLAREs that set the date window for a manual run, a header of "-- name: value" lines,
and one SELECT that returns the rows to send between from_date and to_date:

	declare from_date date default '2026-12-03';   -- window for manual runs and previews;
	declare to_date date default '2026-12-09';     -- production sets both itself
	-- key: col[, col...]                  columns that identify a row; a row is sent at most once
	-- from: start                         every run looks back to START_DATE
	-- from: lookback <days>               first run from START_DATE (the seed), then the last <days> days,
	--                                     so rows that land late still go out without rescanning all history
	-- from: after_last_sent <date col>    each run starts the day after the latest <date col> sent
	-- to: yesterday                       window ends yesterday (UTC)
	-- to: complete_impressions_day        window ends at the last day impressions_all has fully loaded
	-- schedule: every day 12:00           optional, UTC; default every day 12:00
	select ... where ... between from_date and to_date

The SELECT must use from_date and to_date (and nothing may be named from_date or to_date). Values
such as advertiser ids are written in directly, so the file runs as it stands. The feed's name is
its file name; its columns are whatever the SELECT returns.
"""
import datetime
import hashlib
import json
import os
import re
import subprocess

FROM_MODES = ("start", "lookback", "after_last_sent")
TO_MODES = ("yesterday", "complete_impressions_day")
DEFAULT_SCHEDULE = "every day 12:00"
NAME_RE = re.compile(r"^[a-z][a-z0-9_]*$")
DECLARE_RE = re.compile(
	r"^[ \t]*declare[ \t]+(from_date|to_date)[ \t]+date[ \t]+default[ \t]+(?:date[ \t]+)?'(\d{4}-\d{2}-\d{2})'[ \t]*;[^\n]*\n?",
	re.I | re.M,
)


class FeedError(Exception):
	pass


def parse_feed(path):
	name = os.path.splitext(os.path.basename(path))[0]
	if not NAME_RE.match(name):
		raise FeedError(f"{path}: feed name '{name}' must be lowercase letters, digits and underscores")
	text = open(path).read()
	defaults = {m.group(1).lower(): m.group(2) for m in DECLARE_RE.finditer(text)}
	for v in ("from_date", "to_date"):
		if v not in defaults:
			raise FeedError(f"{path}: first lines must declare the window, e.g. \"declare {v} date default '2026-12-01';\"")
	body = DECLARE_RE.sub("", text)
	header = {}
	for line in body.splitlines():
		m = re.match(r"^--\s*(key|from|to|schedule)\s*:\s*(.+?)\s*$", line)
		if m:
			header[m.group(1)] = m.group(2)
		elif line.strip() and not line.startswith("--"):
			break
	for k in ("key", "from", "to"):
		if k not in header:
			raise FeedError(f"{path}: missing '-- {k}:' header line")
	keys = [k.strip() for k in header["key"].split(",") if k.strip()]
	from_parts = header["from"].split()
	if from_parts[0] not in FROM_MODES:
		raise FeedError(f"{path}: from must be one of {FROM_MODES}, got '{header['from']}'")
	if from_parts[0] == "after_last_sent" and len(from_parts) != 2:
		raise FeedError(f"{path}: 'from: after_last_sent' needs the DATE column to track, e.g. 'from: after_last_sent spend_date_utc'")
	if from_parts[0] == "lookback" and (len(from_parts) != 2 or not from_parts[1].isdigit() or int(from_parts[1]) < 1):
		raise FeedError(f"{path}: 'from: lookback' needs a number of days, e.g. 'from: lookback 30'")
	if from_parts[0] == "start" and len(from_parts) != 1:
		raise FeedError(f"{path}: 'from: start' takes nothing after it")
	if header["to"] not in TO_MODES:
		raise FeedError(f"{path}: to must be one of {TO_MODES}, got '{header['to']}'")
	select = body.rstrip().rstrip(";").rstrip()
	if ";" in re.sub(r"--[^\n]*", "", select):
		raise FeedError(f"{path}: after the two DECLAREs, a feed is one SELECT; remove the other ';'")
	code = re.sub(r"--[^\n]*", "", select)
	for v in ("from_date", "to_date"):
		if not re.search(rf"\b{v}\b", code):
			raise FeedError(f"{path}: the SELECT must use {v} to bound its dates")
	if re.search(r"\{\{\w+\}\}", select):
		raise FeedError(f"{path}: a feed must run as written; replace {{{{...}}}} placeholders with the actual values")
	return {
		"name": name,
		"path": path,
		"keys": keys,
		"from": from_parts[0],
		"from_col": from_parts[1] if from_parts[0] == "after_last_sent" else None,
		"lookback": int(from_parts[1]) if from_parts[0] == "lookback" else None,
		"to": header["to"],
		"schedule": header.get("schedule", DEFAULT_SCHEDULE),
		"select": select,
		"default_from": defaults["from_date"],
		"default_to": defaults["to_date"],
	}


def with_window(select, from_expr, to_expr):
	"""The SELECT with from_date/to_date replaced, so it runs as one statement without the DECLAREs."""
	def sub(text):
		text = re.sub(r"\bfrom_date\b", from_expr, text)
		return re.sub(r"\bto_date\b", to_expr, text)
	# leave comments alone: only replace in code
	parts = re.split(r"(--[^\n]*)", select)
	return "".join(p if p.startswith("--") else sub(p) for p in parts)


def load_env(path):
	"""Read share.env through bash, so ${CLIENT}-style references resolve."""
	names = ["CLIENT", "PROJECT_ID", "BUCKET", "ADVERTISER_IDS", "START_DATE", "TAG_TYPE", "INCLUDE_PSA", "AGILITY_SA"]
	script = f"set -a; source {shell_quote(path)} >/dev/null; " + "; ".join(f'printf "%s\\0" "${{{n}}}"' for n in names)
	out = subprocess.check_output(["bash", "-c", script], text=True)
	return dict(zip(names, out.split("\0")))


def shell_quote(s):
	return "'" + s.replace("'", "'\\''") + "'"


def feed_files(folder):
	d = os.path.join(folder, "feeds")
	if not os.path.isdir(d):
		raise FeedError(f"{d} doesn't exist; run init_feeds.py first")
	return sorted(os.path.join(d, f) for f in os.listdir(d) if f.endswith(".sql"))


# ---- Approval: nothing is built or shipped until the user has signed off on each feed ----

APPROVALS = "approved.json"


def file_hash(path):
	return hashlib.sha256(open(path, "rb").read()).hexdigest()


def approvals_path(folder):
	return os.path.join(folder, "feeds", APPROVALS)


def load_approvals(folder):
	p = approvals_path(folder)
	return json.load(open(p)) if os.path.exists(p) else {}


def save_approvals(folder, data):
	with open(approvals_path(folder), "w") as f:
		json.dump(data, f, indent="\t", sort_keys=True)
		f.write("\n")


def approval_status(folder, feed_path):
	"""'approved', 'changed' (edited since approval) or 'not approved'."""
	name = os.path.splitext(os.path.basename(feed_path))[0]
	a = load_approvals(folder).get(name)
	if not a:
		return "not approved"
	return "approved" if a["sha256"] == file_hash(feed_path) else "changed"


def require_approved(folder, paths):
	"""Raise unless every given feed is approved and unchanged since approval."""
	bad = []
	for p in paths:
		s = approval_status(folder, p)
		if s != "approved":
			bad.append(f"  feeds/{os.path.basename(p)}: {s}")
	if bad:
		raise FeedError(
			"Stopped: these feeds aren't signed off, so nothing was built or shipped:\n" + "\n".join(bad)
			+ "\nPreview each, get the user's sign-off, then approve_feed.py it. Delete any feed that shouldn't ship."
		)


def bq(sql, fmt="pretty", max_rows=100, dry_run=False):
	args = ["bq", "query", "--use_legacy_sql=false", "--project_id=wired-method-217616", f"--format={fmt}", f"--max_rows={max_rows}", "--quiet"]
	if dry_run:
		args.append("--dry_run")
	r = subprocess.run(args, input=sql, text=True, capture_output=True)
	if r.returncode != 0:
		raise FeedError((r.stdout + r.stderr).strip())
	return r.stdout


def default_window(feed, from_date=None, to_date=None):
	"""The window given, else the one the feed file declares."""
	return from_date or feed["default_from"], to_date or feed["default_to"]


def key_stats(feed, from_date, to_date):
	"""Row count, duplicate keys and null keys for the feed over a window, from real data."""
	sql = with_window(feed["select"], f"DATE '{from_date}'", f"DATE '{to_date}'")
	keys = feed["keys"]
	key_struct = "TO_JSON_STRING(STRUCT(" + ", ".join(f"s.{k}" for k in keys) + "))"
	null_check = " OR ".join(f"s.{k} IS NULL" for k in keys)
	out = bq(f"""
select count(*) as rows_, count(*) - count(distinct {key_struct}) as duplicate_keys, countif({null_check}) as null_keys
from (
{sql}
) s""", fmt="json")
	row = json.loads(out)[0]
	return {k: int(v) for k, v in row.items()}
