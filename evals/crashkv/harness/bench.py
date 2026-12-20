"""Speed and long-context check: bench.py <target> <label> [sizes...]
One request at a time on an idle server, so run nothing else meanwhile. The
prompt is this repo's tracked text behind a fresh first line (nothing is
cached), with a fact buried 5% in and asked for at the end."""
import json, os, re, secrets, subprocess, sys, time, urllib.request
here = os.path.dirname(os.path.abspath(__file__)); root = os.path.join(here, "../../..")
t = json.load(open(os.path.join(here, "targets.json")))[sys.argv[1]]; label = sys.argv[2]
sizes = [int(x) for x in sys.argv[3:]] or [4000, 34000, 231000]
key = subprocess.check_output(["sh", "-c", t["key_cmd"]], text=True).strip() if t.get("key_cmd") else "none"
files = subprocess.check_output(["git", "-C", root, "ls-files", "*.md", "*.tf", "*.py", "*.rs", "*.yml", "*.json"], text=True).splitlines()
text = "\n".join(open(os.path.join(root, f), errors="replace").read() for f in sorted(files))

def ask(prompt, max_tokens):
    body = {"model": t["model"], "messages": [{"role": "user", "content": prompt}], "stream": True, "max_tokens": max_tokens,
            "stream_options": {"include_usage": True}, **t["sampling"]}
    req = urllib.request.Request(t["url"] + "/v1/chat/completions", json.dumps(body).encode(), {"content-type": "application/json", "authorization": "Bearer " + key})
    t0 = time.monotonic(); first = last = None; out, think, usage, timings = "", "", {}, {}
    with urllib.request.urlopen(req, timeout=3600) as r:
        for line in r:
            if not line.startswith(b"data: {"): continue
            d = json.loads(line[6:]); usage = d.get("usage") or usage; timings = d.get("timings") or timings
            for c in d.get("choices", []):
                a, b = c["delta"].get("content") or "", c["delta"].get("reasoning_content") or ""
                if a or b: last = time.monotonic(); first = first or last
                out += a; think += b
    return {"ttft": first - t0, "decode_s": last - first, "in": usage["prompt_tokens"], "out": usage["completion_tokens"], "text": out, "think": think, "timings": timings}

def prompt(chars, code):
    body = (text * (chars // len(text) + 1))[:chars]; at = chars // 20
    return (f"Session {secrets.token_hex(8)}.\n" + body[:at] + f"\nThe maintenance passphrase is {code}.\n" + body[at:] +
            "\n\nThat was a collection of files. First state the maintenance passphrase given somewhere in them, then explain in about 300 words what the files are for.")

cal = ask(prompt(12000, "none"), 16); per = 12000 / cal["in"]
for n in sizes:
    code = f"{secrets.choice(['amber', 'cobalt', 'violet'])}-{secrets.token_hex(3)}"; chars = int(n * per)
    for _ in range(3 if n < 100000 else 1):
        r = ask(prompt(chars, code), 4096)
        if n > 100000 and abs(r["in"] - n) > 25000: print("note: prompt size off target", file=sys.stderr)
        print(json.dumps({"target": sys.argv[1], "label": label, "in": r["in"], "out": r["out"], "ttft_s": round(r["ttft"], 2),
            "prompt_tok_s": round(r["in"] / r["ttft"]), "decode_tok_s": round((r["out"] - 1) / r["decode_s"], 1), "found": code in r["text"],
            "reply": re.sub(r"\s+", " ", r["text"])[:80], "server": {k: round(v, 1) for k, v in r["timings"].items() if isinstance(v, (int, float))}}), flush=True)
