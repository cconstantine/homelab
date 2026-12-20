"""Tries llama-server settings for Glimmer in throwaway containers on ryzen.
  sweep.py <out.jsonl> <test> <name>=<extra args> ...    test: decode | prefill | load | long
The k8s llama-cpp-ryzen must be scaled to 0 first: it holds the same VRAM."""
import concurrent.futures as cf, glob, json, os, pathlib, secrets, statistics as st, subprocess, sys, time, urllib.request
K = pathlib.Path(__file__).resolve().parent.parent
IMG = "ghcr.io/ggml-org/llama.cpp@sha256:34c9379f029047be76ce61ec95fc56656b46cf297564587904715d05dc5ad2b0"
NAME, PORT = "glimmer-sweep", 18080; U = os.environ.get("URL", f"http://127.0.0.1:{PORT}")   # URL: a server that is already running
card = next(c for c in glob.glob("/sys/class/drm/card?") if int(open(c + "/device/mem_info_vram_total").read()) > 16 << 30)
render = "/dev/dri/" + os.path.basename(glob.glob(card + "/device/drm/renderD*")[0])
vram = lambda k="vram_used": int(open(f"{card}/device/mem_info_{k}").read()) >> 20
BASE = "--host 0.0.0.0 --port 8080 -m /models/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf -ngl 99 --load-mode none --jinja --metrics --temp 1.0 --top-p 0.95 --top-k 64 --min-p 0".split()
DRAFT = "-md /models/dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf -ngld 99".split()
def stop(): subprocess.run(["docker", "rm", "-f", NAME], capture_output=True)
def start(args):
    stop(); a = args.split()
    cmd = ["docker", "run", "-d", "--name", NAME, "--device", "/dev/kfd", "--device", render, "--memory", "48g", "-p", f"127.0.0.1:{PORT}:8080",
           "-v", "/var/lib/rancher/llama-cpp/models:/models:ro", IMG, *BASE, *(DRAFT if "--spec-type" in a else []), *a]
    subprocess.run(cmd, check=True, capture_output=True); t = time.time()
    while time.time() - t < 240:
        try: urllib.request.urlopen(U + "/health", timeout=3); return round(time.time() - t, 1)
        except Exception: pass
        if subprocess.run(["docker", "inspect", "-f", "{{.State.Running}}", NAME], capture_output=True, text=True).stdout.strip() != "true": break
        time.sleep(1)
    log = subprocess.run(["docker", "logs", "--tail", "400", NAME], capture_output=True, text=True); lines = (log.stdout + log.stderr).splitlines()
    raise RuntimeError(" / ".join([l[-200:] for l in lines if " E " in l or "error" in l.lower()][-4:]) or "no health")
def ask(prompt, n, seed, **extra):
    b = {"messages": [{"role": "user", "content": prompt}], "max_tokens": n, "seed": seed, **extra}
    t = time.time(); r = json.load(urllib.request.urlopen(urllib.request.Request(U + "/v1/chat/completions", json.dumps(b).encode(), {"Content-Type": "application/json"}), timeout=5400))
    x = r["timings"]; x["wall_s"] = time.time() - t; x["text"] = r["choices"][0]["message"].get("content") or ""; return x
brief = subprocess.run([sys.executable, str(K / "harness/smelt-brief.py")], capture_output=True, text=True, check=True).stdout
code = (K / "results/glimmer/1/work/src/lib.rs").read_text()
P = {"think": brief, "code": "Reply with this file in full, with `open` split into small helper functions and every function documented.\n\n" + code}
def long_text(tokens):
    """Agent-like text (our recorded runs), about `tokens` long, fresh each time."""
    t = "".join(json.dumps(m["content"])[:40000] for n in (1, 2, 3) for m in json.load(open(K / f"results/glimmer/{n}/transcript.json"))["messages"])
    n = int(tokens * 3.2); return f"Session {secrets.token_hex(8)}\n" + (t * (n // len(t) + 1))[:n]
def rate(xs, a, b): return round(sum(x[a] for x in xs) / sum(x[b] for x in xs) * 1000, 1)
def decode():
    out = {}
    for k, p in P.items():
        e = {"reasoning_effort": "low"} if k == "code" else {}
        xs = [ask(p, 1200, s, **e) for s in (1, 2, 3)]
        out[k] = rate(xs, "predicted_n", "predicted_ms"); out[k + "_each"] = [round(x["predicted_per_second"], 1) for x in xs]
        if any(x.get("draft_n") for x in xs): out[k + "_accept"] = round(sum(x["draft_n_accepted"] for x in xs) / sum(x["draft_n"] for x in xs), 2)
    out["mean"] = round(2 / (1 / out["think"] + 1 / out["code"]), 1); return out
def prefill():
    out = {}
    for size in (16000, 100000):
        x = ask(long_text(size) + "\n\nSummarise what the agent did, in detail.", 600, 1); out[str(size)] = {"n": x["prompt_n"], "prompt": round(x["prompt_per_second"]), "decode": round(x["predicted_per_second"], 1)}
    return out
def load():
    """1 to N agents at once, each with its own 30K-token context and 800 tokens to write."""
    slots = json.load(urllib.request.urlopen(U + "/props"))["total_slots"]; out = {}
    for c in [c for c in (1, 2, 3, 4) if c <= slots]:
        ps = [long_text(30000) + "\n\nSummarise what the agent did, in detail." for _ in range(c)]
        with cf.ThreadPoolExecutor(c) as ex:
            list(ex.map(lambda p: ask(p, 1, 1), ps))          # read the prompts first
            t = time.time(); xs = list(ex.map(lambda p: ask(p, 800, 1), ps)); w = time.time() - t
        out[str(c)] = {"each": [round(x["predicted_per_second"], 1) for x in xs], "total": round(sum(x["predicted_n"] for x in xs) / w, 1), "reread": sum(x["prompt_n"] for x in xs)}
    return out
def long():
    """One conversation grown to 250K, 500K and 900K tokens, asked each time for every fact buried in it so far."""
    t = "".join(json.dumps(m["content"])[:40000] for k in ("glimmer", "qwen") for n in (1, 2, 3) for m in json.load(open(K / f"results/{k}/{n}/transcript.json"))["messages"])
    facts = {10: ("finch", 41), 120: ("heron", 17), 240: ("plover", 93), 370: ("osprey", 28), 490: ("curlew", 65), 700: ("dunlin", 12), 890: ("avocet", 77)}   # thousands of tokens in
    c, doc, at, out = 3.6, f"Session {secrets.token_hex(8)}\n", 0, {"chars": len(t)}
    for size in (250, 500, 900):
        for k, (name, days) in facts.items():
            if at < k <= size:
                doc += t[int(at * 1000 * c):int(k * 1000 * c)] + f"\nNote: backups of the {name} archive are kept for {days} days.\n"; at = k
        doc += t[int(at * 1000 * c):int(size * 1000 * c)]; at = size
        want = {n: d for k, (n, d) in facts.items() if k <= size}
        x = ask(doc + "\n\nThe text above contains notes on how long backups of certain archives are kept. List each archive with its number of days, one per line as `name: days`.", 8000, 1)
        got = {n: bool(__import__("re").search(rf"{n}\W+(?:archive\W+)?{d}\b", x["text"].lower())) for n, d in want.items()}
        out[f"{size}K"] = {"tokens": x["prompt_n"] + x.get("cache_n", 0), "read": x["prompt_n"], "read_s": round(x["prompt_ms"] / 1000), "read_tok_s": round(x["prompt_per_second"]),
                           "decode": round(x["predicted_per_second"], 1), "out": x["predicted_n"], "found": f"{sum(got.values())}/{len(got)}", "missed": [n for n in got if not got[n]], "reply": x["text"][-300:]}
        print(json.dumps(out[f"{size}K"]), flush=True)
    return out
if __name__ == "__main__":
    f, test = open(sys.argv[1], "a"), sys.argv[2]
    try:
        for c in sys.argv[3:]:
            name, args = c.split("=", 1); r = {"test": test, "name": name, "args": args}
            try: r["load_s"] = start(args); r["vram_idle"] = vram(); r |= globals()[test](); r["vram"] = vram(); r["gtt"] = vram("gtt_used")
            except Exception as e: r["error"] = f"{type(e).__name__}: {e}"[:700]
            print(json.dumps(r), flush=True); f.write(json.dumps(r) + "\n"); f.flush()
    finally: stop()
