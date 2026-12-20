"""Follows one smelt run on Strata: smelt-watch.py <results dir> <start, ISO UTC>
Collects Strata's finished requests in strata.json. Exits when Strata has been
quiet for 3 minutes (QUIET) or 60 minutes after the start (CAP)."""
import base64, datetime, json, pathlib, subprocess, sys, time, urllib.request
out = pathlib.Path(sys.argv[1]); out.mkdir(parents=True, exist_ok=True)
start = datetime.datetime.fromisoformat(sys.argv[2] + "+00:00").timestamp()
key = base64.b64decode(subprocess.run(["kubectl", "-n", "ai", "get", "secret", "strata-ryzen", "-o", "jsonpath={.data.API_KEY}"], capture_output=True, check=True).stdout).decode()
f = out / "strata.json"
seen = json.loads(f.read_text()) if f.exists() else {}
busy = time.time()
while True:
    try:
        q = urllib.request.Request("http://strata-ryzen.homelab/metrics", headers={"Authorization": "Bearer " + key})
        d = json.load(urllib.request.urlopen(q, timeout=10))
        for r in d["requests"]:
            if r["time"] >= start - 1: seen[r["id"]] = r
        f.write_text(json.dumps(seen))
        if d["live"]["state"] != "idle" or d["live"].get("queued"): busy = time.time()
    except Exception as e:
        print("metrics:", type(e).__name__, flush=True); busy = max(busy, time.time() - 120)
    why = "CAP" if time.time() >= start + 3600 else "QUIET" if time.time() - busy > 180 else None
    if why:
        print(why, "minutes", round((time.time() - start) / 60, 1), "requests", len(seen), "output tokens", sum(r["output_tokens"] for r in seen.values()))
        break
    time.sleep(10)
