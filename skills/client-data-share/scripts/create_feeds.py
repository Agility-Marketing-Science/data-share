#!/usr/bin/env python3
"""Create (or update) one scheduled query per built feed.

	create_feeds.py <folder>/share.env <folder> [--only <feed>] [--update] [--run-now] [--apply]

For every <folder>/sql/<feed>.sql (from build_feeds.py), calls create_scheduled_query.py with the
name <PROJECT_ID>__agility__<feed>, the feed's schedule, and the marketing-science SA. Dry run
unless --apply, like that script.

Refuses unless every feed it would create is approved and unchanged since, and its built SQL was
built from exactly the approved file (the build records the approved file's SHA-256).
"""
import argparse
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import feedlib  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))


def main():
	ap = argparse.ArgumentParser()
	ap.add_argument("env")
	ap.add_argument("folder")
	ap.add_argument("--only")
	ap.add_argument("--update", action="store_true")
	ap.add_argument("--run-now", action="store_true")
	ap.add_argument("--apply", action="store_true")
	a = ap.parse_args()

	env = feedlib.load_env(a.env)
	sa = env["AGILITY_SA"] or "marketing-science@wired-method-217616.iam.gserviceaccount.com"
	paths = feedlib.feed_files(a.folder)
	if a.only:
		paths = [p for p in paths if os.path.basename(p) == a.only + ".sql"]
		if not paths:
			raise feedlib.FeedError(f"no feeds/{a.only}.sql in {a.folder}")
	feedlib.require_approved(a.folder, paths)
	approvals = feedlib.load_approvals(a.folder)
	for path in paths:
		name = os.path.splitext(os.path.basename(path))[0]
		built = os.path.join(a.folder, "sql", name + ".sql")
		if not os.path.exists(built):
			raise feedlib.FeedError(f"{built} missing: run build_feeds.py first")
		if f"-- approved feed sha256: {approvals[name]['sha256']}" not in open(built).read():
			raise feedlib.FeedError(f"sql/{name}.sql wasn't built from the approved feeds/{name}.sql: run build_feeds.py again")

	failed = 0
	for path in paths:
		feed = feedlib.parse_feed(path)
		built = os.path.join(a.folder, "sql", feed["name"] + ".sql")
		cmd = [
			sys.executable, os.path.join(HERE, "create_scheduled_query.py"),
			"--project", "wired-method-217616",
			"--name", f"{env['PROJECT_ID']}__agility__{feed['name']}",
			"--schedule", feed["schedule"],
			"--sql", built,
			"--service-account", sa,
		]
		cmd += [f for f, on in (("--update", a.update), ("--run-now", a.run_now), ("--apply", a.apply)) if on]
		print(f"===== {feed['name']}", flush=True)
		failed += subprocess.run(cmd).returncode != 0
	sys.exit(1 if failed else 0)


if __name__ == "__main__":
	try:
		main()
	except feedlib.FeedError as e:
		sys.exit(str(e))
