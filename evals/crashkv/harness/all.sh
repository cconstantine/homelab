#!/bin/bash
# The whole set for one target, one thing at a time: harness/all.sh <target> [runs]
cd "$(dirname "$0")/.." || exit 1
t=$1; mkdir -p "results/$t"
[ -s "results/$t/bench.jsonl" ] || python3 -I harness/bench.py "$t" default > "results/$t/bench.jsonl" || exit 1
cat "results/$t/bench.jsonl"
for n in $(seq 1 "${2:-3}"); do
  [ -e "results/$t/$n" ] && continue
  harness/run.sh "$t" "$n" || exit 1
  # Stop on trouble that isn't the model's own doing.
  python3 -I - "results/$t/$n/summary.json" <<'P' || { echo "STOPPED after run $n: check the server"; exit 1; }
import json, sys
r = json.load(open(sys.argv[1]))
sys.exit(bool(r["errors"]) or any(k not in ("200", "499") for k in r["http"]) or sum(r["tools"].values()) < 3 or r["exit"] not in (0, 124))
P
done
