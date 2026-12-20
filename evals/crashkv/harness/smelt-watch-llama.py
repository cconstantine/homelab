"""smelt-watch.py for llama.cpp: smelt-watch-llama.py <results dir> <start, ISO UTC>
Per-request figures come from the server's log, in requests.json, shaped like Strata's."""
import datetime, json, pathlib, re, subprocess, sys, time, urllib.request
out = pathlib.Path(sys.argv[1]); out.mkdir(parents=True, exist_ok=True)
start = datetime.datetime.fromisoformat(sys.argv[2] + "+00:00").timestamp()
busy, shown = time.time(), False
def collect():
    log = subprocess.run(["kubectl", "-n", "ai", "logs", "deploy/llama-cpp-ryzen", "-c", "llama-cpp", "--timestamps", "--since-time", sys.argv[2] + "Z"], capture_output=True, text=True).stdout
    rs = {}
    for l in log.splitlines():
        m = re.search(r"task (\d+) \|", l)
        if not m: continue
        r = rs.setdefault(m[1], {})
        if x := re.search(r"prompt eval time = +([\d.]+) ms / +(\d+) tokens", l): r["prompt_ms"], r["prompt_read"] = float(x[1]), int(x[2])
        elif x := re.search(r" eval time = +([\d.]+) ms / +(\d+) tokens", l): r["decode_ms"], r["output_tokens"] = float(x[1]), int(x[2])
        elif x := re.search(r"total time = +([\d.]+) ms", l): r["duration_s"] = float(x[1]) / 1000
        elif x := re.search(r"draft acceptance = [\d.]+ \( *(\d+) accepted / +(\d+) generated", l): r["drafts_accepted"], r["drafts_offered"] = int(x[1]), int(x[2])
        elif x := re.search(r"stop processing: n_tokens = (\d+), truncated = (\d)", l):
            r.update(total_tokens=int(x[1]), finish="truncated" if x[2] == "1" else "done", time=l.split()[0])
    rs = {k: r | {"prompt_tokens": r["total_tokens"] - r["output_tokens"]} for k, r in rs.items() if {"total_tokens", "output_tokens", "duration_s"} <= r.keys()}
    (out / "requests.json").write_text(json.dumps(rs)); return rs
while True:
    try:
        s = json.load(urllib.request.urlopen("http://llama-cpp-ryzen.homelab/slots", timeout=20))[0]
        if s["is_processing"]:
            busy = time.time()
            if not shown: shown = True; (out / "first-request.json").write_text(json.dumps(s))
    except Exception as e:
        print("slots:", type(e).__name__, flush=True)
    why = "CAP" if time.time() >= start + 3600 else "QUIET" if time.time() - busy > 180 else None
    if why:
        rs = collect(); print(why, "minutes", round((time.time() - start) / 60, 1), "requests", len(rs), "output tokens", sum(r["output_tokens"] for r in rs.values())); break
    time.sleep(10)
