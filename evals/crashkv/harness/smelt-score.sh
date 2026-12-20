#!/bin/bash
# Copies a smelt run's code out and scores it: smelt-score.sh <conversation> <results dir, relative>
set -euo pipefail
cd "$(dirname "$0")/.."; R=$2
harness/smelt-collect.sh "sandbox-workspace-$1" "$R"
for f in Cargo.toml src/storage.rs SPEC.md tests/examples.rs; do diff -q "starter/$f" "$R/work/$f" || :; done
docker run --rm --network none --cpus 4 --memory 3g -v "$PWD:/kit:ro" -v "$PWD/$R:/out" crashkv-harness:1 python3 /kit/harness/score.py /out/work /out/score.json
python3 -I - "$R/score.json" <<'P'
import json,sys
r=json.load(open(sys.argv[1])); t=r.pop("tests"); print(json.dumps(r)[:2500])
for k,v in t.items():
    if v!="ok": print(k, v[:400])
P
