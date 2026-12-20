#!/bin/bash
# One run: harness/run.sh <target> <run number>. Targets are in targets.json.
# The agent's container is on a network with no way out but a proxy to the one
# model server; the proxy adds the API key, so the agent never has it. It sees
# the starter crate only: the hidden tests are mounted just for scoring, after.
set -euo pipefail
cd "$(dirname "$0")/.."
target=$1 n=$2 limit=${LIMIT:-3600} image=crashkv-harness:1
targets=${TARGETS:-harness/targets.json}
get() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[3]))[sys.argv[1]].get(sys.argv[2],""))' "$target" "$1" "$targets"; }
out=$PWD/results/$target/$n; id=crashkv-$target-$n
[ ! -e "$out" ] || { echo "$out exists"; exit 1; }
mkdir -p "$out/work" "$out/log"; cp -r starter/. "$out/work/"
url=$(get url); key=; [ -z "$(get key_cmd)" ] || key=$(sh -c "$(get key_cmd)")
priv=$(mktemp -d); chmod 700 "$priv"
cleanup() { docker rm -f "$id" "$id-proxy" >/dev/null 2>&1 || :; docker network rm "$id" >/dev/null 2>&1 || :; rm -rf "$priv"; }
trap cleanup EXIT
(umask 077; cat > "$priv/nginx.conf" <<N
pid /tmp/nginx.pid; error_log /log/proxy-error.log; daemon off;
events {}
http {
  client_body_temp_path /tmp/a; proxy_temp_path /tmp/b; fastcgi_temp_path /tmp/c; uwsgi_temp_path /tmp/d; scgi_temp_path /tmp/e;
  log_format t '\$msec \$request_method \$uri \$status \$request_time \$request_length \$bytes_sent';
  access_log /log/proxy.log t;
  server { listen 8080; client_max_body_size 0;
    location /v1/ { proxy_pass $url; proxy_http_version 1.1; proxy_buffering off; proxy_read_timeout 3600s; proxy_send_timeout 3600s;
      proxy_set_header Authorization "Bearer $key"; } }
}
N
)
python3 -I - "$target" "$targets" > "$out/opencode.json" <<'P'
import json,sys
t=json.load(open(sys.argv[2]))[sys.argv[1]]
json.dump({
 "$schema":"https://opencode.ai/config.json","autoupdate":False,"share":"disabled",
 "model":"eval/"+t["model"],"small_model":"eval/"+t["model"],"enabled_providers":["eval"],
 "provider":{"eval":{"npm":"@ai-sdk/openai-compatible","name":"eval","options":{"baseURL":"http://proxy:8080/v1","apiKey":"none","timeout":False},
   "models":{t["model"]:{"name":t["model"],"tool_call":True,"reasoning":True,"temperature":True,
     "interleaved":{"field":"reasoning_content"},"limit":{"context":262144,"output":65536}}}}},
 "permission":{"*":"allow","webfetch":"deny","websearch":"deny","task":"deny","question":"deny"},
 "agent":{"build":t["sampling"],"title":{"disable":True}},
},sys.stdout,indent=1)
P
host=$(python3 -I -c 'import sys,urllib.parse as u; print(u.urlparse(sys.argv[1]).hostname)' "$url")
docker network create --internal "$id" >/dev/null
docker run -d --name "$id-proxy" --network bridge \
  --add-host "$host:$(getent ahostsv4 "$host" | awk 'NR==1{print $1}')" -v "$priv/nginx.conf:/nginx.conf:ro" -v "$out/log:/log" $image nginx -c /nginx.conf >/dev/null
docker network connect --alias proxy "$id" "$id-proxy"
date +%s.%N > "$out/log/start"
set +e
timeout -k 10 "$limit" docker run --rm --name "$id" --network "$id" --cpus 4 --memory 3g --pids-limit 512 \
  -e OPENCODE_DISABLE_MODELS_FETCH=1 -e OPENCODE_DISABLE_AUTOUPDATE=1 -e OPENCODE_DISABLE_LSP_DOWNLOAD=1 -e OPENCODE_DISABLE_DEFAULT_PLUGINS=1 \
  -e OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX=65536 -e OPENCODE_CONFIG=/opencode.json -e CARGO_TARGET_DIR=/tmp/target -e CARGO_NET_OFFLINE=true \
  -v "$out/opencode.json:/opencode.json:ro" -v "$out/work:/work" -v "$PWD/harness/prompt.txt:/prompt.txt:ro" $image \
  sh -c 'git init -q . && exec opencode run --format json "$(cat /prompt.txt)"' > "$out/log/events.jsonl" 2> "$out/log/stderr.log"
echo $? > "$out/log/exit"   # 124: out of time
set -e
date +%s.%N > "$out/log/end"
docker rm -f "$id" >/dev/null 2>&1 || :
[ -n "${NOSCORE:-}" ] || docker run --rm --network none --cpus 4 --memory 3g -v "$PWD:/kit:ro" -v "$out:/out" $image python3 /kit/harness/score.py /out/work /out/score.json
python3 -I harness/summary.py "$out"
