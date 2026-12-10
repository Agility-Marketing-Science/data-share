#!/usr/bin/env python3
"""Record the user's sign-off on a feed, or show where every feed stands.

	approve_feed.py <folder>/feeds/<feed>.sql [--from YYYY-MM-DD --to YYYY-MM-DD]   sign off
	approve_feed.py <folder>/feeds/<feed>.sql --revoke                              withdraw it
	approve_feed.py <folder> --status                                               list every feed

Run it only after the user has said, in their own words, that this feed is final. Approving
re-runs the key checks on real data and refuses a feed with duplicate or null keys. It records the
file's SHA-256 in feeds/approved.json: build_feeds.py and create_feeds.py refuse any feed that isn't
approved, or that has changed by even one character since it was.
"""
import argparse
import datetime
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import feedlib  # noqa: E402


def status(folder):
	approvals = feedlib.load_approvals(folder)
	paths = feedlib.feed_files(folder)
	if not paths:
		print("no feeds")
	for p in paths:
		name = os.path.splitext(os.path.basename(p))[0]
		s = feedlib.approval_status(folder, p)
		a = approvals.get(name)
		extra = f"  (signed off {a['approved_at']} by {a['approved_by']})" if s == "approved" else ""
		print(f"{s:13} {name}{extra}")
	gone = sorted(set(approvals) - {os.path.splitext(os.path.basename(p))[0] for p in paths})
	for name in gone:
		print(f"{'(no file)':13} {name}  approval left over; the feed file was deleted")


def main():
	ap = argparse.ArgumentParser()
	ap.add_argument("target", help="a feed file, or the client folder with --status")
	ap.add_argument("--status", action="store_true")
	ap.add_argument("--revoke", action="store_true")
	ap.add_argument("--from", dest="from_date")
	ap.add_argument("--to", dest="to_date")
	a = ap.parse_args()

	if a.status:
		return status(a.target)

	feed = feedlib.parse_feed(a.target)
	folder = os.path.dirname(os.path.dirname(os.path.abspath(a.target)))
	approvals = feedlib.load_approvals(folder)

	if a.revoke:
		if approvals.pop(feed["name"], None) is None:
			print(f"{feed['name']} wasn't approved")
		else:
			feedlib.save_approvals(folder, approvals)
			print(f"revoked {feed['name']}: it can't be built or shipped until it's approved again")
		return

	from_date, to_date = feedlib.default_window(feed, a.from_date, a.to_date)
	stats = feedlib.key_stats(feed, from_date, to_date)
	print(f"{feed['name']} over {from_date} .. {to_date}: {stats['rows_']} rows, {stats['duplicate_keys']} duplicate keys, {stats['null_keys']} null keys")
	if stats["duplicate_keys"] or stats["null_keys"]:
		raise feedlib.FeedError(f"not approved: the key ({', '.join(feed['keys'])}) must be unique and never null")
	if stats["rows_"] == 0:
		print("note: no rows in this window; approving on the user's word, but check the window was right")

	who = subprocess.run(["gcloud", "config", "get", "account"], text=True, capture_output=True).stdout.strip() or "unknown"
	approvals[feed["name"]] = {
		"sha256": feedlib.file_hash(a.target),
		"approved_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC"),
		"approved_by": who,
		"checked_window": f"{from_date} .. {to_date}",
		"checked_rows": stats["rows_"],
	}
	feedlib.save_approvals(folder, approvals)
	print(f"approved {feed['name']}. Any edit to the file withdraws this; approve it again after.")


if __name__ == "__main__":
	try:
		main()
	except feedlib.FeedError as e:
		sys.exit(str(e))
