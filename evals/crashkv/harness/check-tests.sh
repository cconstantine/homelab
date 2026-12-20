#!/bin/sh
# Checks the hidden tests: the reference must score 100, and each deliberate
# bug in it must lose points. check-tests.sh [mutant...]
cd "$(dirname "$0")/.." || exit 1
[ $# -gt 0 ] || set -- none no_sync no_dir_sync no_tmp_sync remove_first torn_is_corrupt ignore_damage no_poison \
  reuse_file no_conflicts compact_drops_history commit_blocks compact_blocks short_reads
docker run --rm --network none --cpus "${CPUS:-4}" --cpu-shares 64 --memory 3g -v "$PWD:/kit:ro" crashkv-harness:1 sh -c '
mkdir -p /tmp/sol/src; cp /kit/reference/lib.rs /tmp/sol/src/
for m; do
  if [ "$m" = none ]; then unset MUTANT; else export MUTANT=$m; fi
  python3 /kit/harness/score.py /tmp/sol /tmp/out.json && python3 - "$m" <<"P"
import json,sys
r=json.load(open("/tmp/out.json")); print("%-22s %3d" % (sys.argv[1], r["score"]), [t for t,v in r["tests"].items() if v!="ok"], *([r["clippy"],"clippy"] if sys.argv[1]=="none" else []), *r.get("errors",[]))
if sys.argv[1]=="none": [print("   ",t,v) for t,v in r["tests"].items() if v!="ok"]
P
done' sh "$@"
