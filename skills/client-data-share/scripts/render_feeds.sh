#!/usr/bin/env bash
# Fill the two default outbound feed templates from share.env.
# Usage: render_feeds.sh share.env <out_dir>
# Writes <out_dir>/conversion_details.sql and <out_dir>/spend_by_adgroup.sql.
set -euo pipefail

[[ $# -eq 2 && -f "$1" ]] || { echo "usage: $0 share.env <out_dir>" >&2; exit 2; }
# shellcheck disable=SC1090
source "$1"
OUT="$2"
T="$(cd "$(dirname "$0")/../templates" && pwd)"
mkdir -p "${OUT}"

render() {
	python3 - "$1" "$2" <<'PY'
import os, sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src).read()
if os.environ["INCLUDE_PSA"] != "1":
	s = "".join(l for l in s.splitlines(keepends=True) if not l.rstrip().endswith("-- PSA"))
for k in ["PROJECT_ID", "BUCKET", "ADVERTISER_IDS", "START_DATE", "TAG_TYPE"]:
	s = s.replace("{{" + k + "}}", os.environ[k])
if "{{" in s:
	sys.exit(f"unfilled placeholder left in {dst}")
open(dst, "w").write(s)
print("wrote", dst)
PY
}
export PROJECT_ID BUCKET ADVERTISER_IDS START_DATE TAG_TYPE INCLUDE_PSA
render "${T}/outbound_conversion_details.sql" "${OUT}/conversion_details.sql"
render "${T}/outbound_spend_by_adgroup.sql" "${OUT}/spend_by_adgroup.sql"
