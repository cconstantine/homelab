"""Summarises a smelt run: smelt-summary.py <transcript json> <results dir>"""
import collections, datetime, json, pathlib, re, sys
d = json.load(open(sys.argv[1])); out = pathlib.Path(sys.argv[2])
ms = d["messages"]; assert not d["has_more"], "transcript has more pages"
T = lambda m: datetime.datetime.fromisoformat(m["created_at"])
tools, failed, names, net, think, replies = collections.Counter(), [], {}, [], 0, 0
last = None
for m in ms:
    blocks = json.loads(m["content"])
    if m["role"] == "assistant": replies += 1; last = m
    for b in blocks:
        if b["type"] == "thinking": think += len(b["thinking"])
        if b["type"] == "tool_use":
            i = b["input"]; i = i if isinstance(i, str) else json.dumps(i)
            tools[b["name"]] += 1; names[b["id"]] = (b["name"], i)
            if re.search(r"https?://|\bcurl\b|\bwget\b|git clone|cargo add|apt-get|pip ", i) and b["name"] not in ("write_file", "edit_file"): net.append(f'{b["name"]}: {i[:260]}')
        if b["type"] == "tool_result":
            c = b["content"] if isinstance(b["content"], str) else json.dumps(b["content"])
            if b.get("is_error"): n = names.get(b["tool_use_id"], ("?", "")); failed.append(f"{n[0]}: {c[:200]}")
f = next((out / n for n in ("strata.json", "requests.json") if (out / n).exists()), None)
s = json.loads(f.read_text()) if f else {}
r = {"minutes": round((T(last) - T(ms[0])).total_seconds() / 60, 1), "replies": replies, "tools": dict(tools), "failed_tools": failed,
     "network_like": net, "thinking_chars": think, "requests": len(s), "output_tokens": sum(x["output_tokens"] for x in s.values()),
     "finishes": dict(collections.Counter(x["finish"] for x in s.values())), "model_minutes": round(sum(x["duration_s"] for x in s.values()) / 60, 1),
     "max_prompt": max((x["prompt_tokens"] for x in s.values()), default=0)}
(out / "summary.json").write_text(json.dumps(r, indent=1)); print(json.dumps(r, indent=1))
