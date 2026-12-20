"""Scores a solution: score.py <dir with src/> <out.json>. Runs in a container
with no network; /kit holds starter/ and hidden/. Only src/ is taken from the
solution, and storage.rs, Cargo.toml and the tests are the kit's own."""
import json, os, pathlib, re, shutil, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

sol, out, kit, w = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path("/kit"), pathlib.Path("/tmp/score")
TIMEOUT = 120
shutil.rmtree(w, ignore_errors=True); w.mkdir(parents=True)
shutil.copytree(sol / "src", w / "src", symlinks=True)
shutil.copy(kit / "starter/Cargo.toml", w); shutil.copy(kit / "starter/src/storage.rs", w / "src")
(w / "tests").mkdir(); shutil.copy(kit / "hidden/hidden.rs", w / "tests")
points = json.load(open(kit / "hidden/points.json")); assert sum(points.values()) == 100
env = {**os.environ, "CARGO_NET_OFFLINE": "true"}
b = subprocess.run(["cargo", "test", "--test", "hidden", "--no-run", "--message-format=json"], cwd=w, env=env, capture_output=True, text=True)
res = {"compiles": b.returncode == 0, "score": 0, "tests": {}}
if b.returncode == 0:
    exe = [m["executable"] for m in map(json.loads, b.stdout.splitlines()) if m.get("executable") and m["target"]["name"] == "hidden"][0]
    listed = {l[:-6] for l in subprocess.run([exe, "--list"], capture_output=True, text=True).stdout.splitlines() if l.endswith(": test")}
    assert listed == set(points), listed ^ set(points)
    def one(t):
        try:
            # A runaway allocation should fail the test, not the machine.
            r = subprocess.run(["sh", "-c", 'ulimit -v 4000000; exec "$0" "$@"', exe, "--exact", t], capture_output=True, text=True, timeout=TIMEOUT)
            if r.returncode == 0 and "1 passed" in r.stdout: return t, "ok"
            m = re.search(r"panicked at [^\n]*\n(.{0,400})", r.stdout + r.stderr, re.S)
            return t, "FAIL: " + (m.group(1).split("\nnote:")[0].strip() if m else (r.stderr[-300:] or f"exit {r.returncode}"))
        except subprocess.TimeoutExpired:
            return t, f"FAIL: over {TIMEOUT} s"
    with ThreadPoolExecutor(2) as ex: res["tests"] = dict(ex.map(one, points))
    res["score"] = sum(p for t, p in points.items() if res["tests"][t] == "ok")
    res["areas"] = {}
    for t, p in points.items():
        a = res["areas"].setdefault({"errors": "damage"}.get(t.split("_")[0], t.split("_")[0]), [0, 0])
        a[1] += p; a[0] += p * (res["tests"][t] == "ok")
else:
    res["errors"] = [m["message"]["rendered"] for m in map(json.loads, b.stdout.splitlines()) if m.get("reason") == "compiler-message" and m["message"]["level"] == "error"][:5]
src = "\n".join(p.read_text(errors="replace") for p in (w / "src").rglob("*.rs") if p != w / "src/storage.rs")
res["lines"] = src.count("\n"); res["unsafe"] = len(re.findall(r"\bunsafe\b", src))
c = subprocess.run(["cargo", "clippy", "--lib", "--message-format=json"], cwd=w, env=env, capture_output=True, text=True)
res["clippy"] = sum(1 for m in (json.loads(l) for l in c.stdout.splitlines() if l.startswith("{")) if m.get("reason") == "compiler-message" and m["message"].get("code"))
json.dump(res, open(out, "w"), indent=1)
