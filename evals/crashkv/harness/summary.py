"""One line of JSON about a finished run, from its score and event log."""
import collections, json, pathlib, sys
d = pathlib.Path(sys.argv[1]); L = d / "log"
ev = [json.loads(l) for l in open(L / "events.jsonl") if l.startswith("{")]
tok, tools, bad, errs = collections.Counter(), collections.Counter(), collections.Counter(), []
for e in ev:
    p = e.get("part", {})
    if e["type"] == "step_finish":
        t = p.get("tokens", {}); tok["steps"] += 1
        for k in ("input", "output", "reasoning"): tok[k] += t.get(k, 0)
        tok["cached"] += t.get("cache", {}).get("read", 0)
    elif e["type"] == "tool_use":
        tools[p["tool"]] += 1
        if p["state"]["status"] == "error" or p["tool"] == "invalid": bad[p["tool"]] += 1
    elif e["type"] == "error": errs.append(e.get("error"))
px = [l.split() for l in open(L / "proxy.log")] if (L / "proxy.log").exists() else []
s = json.load(open(d / "score.json")) if (d / "score.json").exists() else {}
r = {"run": "/".join(d.parts[-2:]), "score": s.get("score"), "areas": s.get("areas"), "compiles": s.get("compiles"),
     "minutes": round((float((L / "end").read_text()) - float((L / "start").read_text())) / 60, 1),
     "model_minutes": round(sum(float(x[4]) for x in px) / 60, 1), "http": dict(collections.Counter(x[3] for x in px)),
     "exit": int((L / "exit").read_text()), "tokens": dict(tok), "tools": dict(tools), "tool_errors": dict(bad), "errors": errs,
     "lines": s.get("lines"), "unsafe": s.get("unsafe"), "clippy": s.get("clippy"),
     "failed": {t: v[6:160] for t, v in s.get("tests", {}).items() if v != "ok"}}
json.dump(r, open(d / "summary.json", "w"), indent=1); print(json.dumps(r))
