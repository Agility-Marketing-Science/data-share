#!/usr/bin/env python3
"""Copy the default feed definitions into a client folder, filled in from share.env.

	init_feeds.py <folder>/share.env <folder>

Writes <folder>/feeds/conversion_details.sql and <folder>/feeds/daily_ad_spend.sql as runnable SQL:
advertiser ids and tag type written in, a manual-run window of the 7 days to yesterday, and the PSA
lines dropped when INCLUDE_PSA=0. --feeds picks which defaults to copy (--feeds none copies none).
Refuses to overwrite a feed file that already exists (pass --force to replace it).
"""
import argparse
import datetime
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import feedlib  # noqa: E402

TEMPLATES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "templates", "feeds")


def main():
	ap = argparse.ArgumentParser()
	ap.add_argument("env")
	ap.add_argument("folder")
	ap.add_argument("--force", action="store_true", help="replace feed files that already exist")
	ap.add_argument("--feeds", help="comma-separated defaults to copy (default: all; 'none' for none)")
	a = ap.parse_args()

	env = feedlib.load_env(a.env)
	available = sorted(f[:-4] for f in os.listdir(TEMPLATES) if f.endswith(".sql"))
	wanted = available if not a.feeds else [] if a.feeds == "none" else [x.strip() for x in a.feeds.split(",")]
	unknown = set(wanted) - set(available)
	if unknown:
		raise feedlib.FeedError(f"no default feed named {sorted(unknown)}; the defaults are {available}")
	yesterday = datetime.datetime.now(datetime.timezone.utc).date() - datetime.timedelta(days=1)
	window = {"PREVIEW_FROM": (yesterday - datetime.timedelta(days=6)).isoformat(), "PREVIEW_TO": yesterday.isoformat()}
	out = os.path.join(a.folder, "feeds")
	os.makedirs(out, exist_ok=True)
	for f in [w + ".sql" for w in wanted]:
		dst = os.path.join(out, f)
		if os.path.exists(dst) and not a.force:
			print(f"kept {dst} (exists; --force to replace)")
			continue
		s = open(os.path.join(TEMPLATES, f)).read()
		if env["INCLUDE_PSA"] != "1":
			s = "".join(l for l in s.splitlines(keepends=True) if not l.rstrip().endswith("-- PSA"))
		for k, v in {**window, "ADVERTISER_IDS": env["ADVERTISER_IDS"], "TAG_TYPE": env["TAG_TYPE"]}.items():
			s = s.replace("{{" + k + "}}", v)
		open(dst, "w").write(s)
		feedlib.parse_feed(dst)  # fails loudly if the result isn't a valid feed
		print(f"wrote {dst}")


if __name__ == "__main__":
	try:
		main()
	except feedlib.FeedError as e:
		sys.exit(str(e))
