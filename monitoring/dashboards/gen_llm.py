#!/usr/bin/env python3
"""Writes llamacpp.json, the "LLM servers" dashboard. Run it after an edit here.

Nothing in the dashboard names a model, pod, node or limit. It finds servers by
pod labels, which Prometheus's kubernetes-pods job copies onto every metric:

    llm_engine = "llama.cpp" | "strata"     which rows show the server
    llm_model  = "<what it serves>"         the row titles

So a new server, on any node, needs only those two labels and the
prometheus_io_scrape / prometheus_io_port annotations. Servers appear if they
were scraped at any time in the dashboard's time range. Only a new *engine*
needs work here, because engines name their metrics differently.

The node comes from kube_pod_info, and the GPU panels from whichever exporter
has that node's GPU (node_exporter's DRM collector for AMD, gpu-exporter for
NVIDIA).
"""
import json
import pathlib

DS = {"type": "prometheus", "uid": "${DS_PROMETHEUS}"}
RATE = "[$__rate_interval]"
# For totals over all requests. llama.cpp counts a request's tokens when it
# finishes, so over a shorter window a long reply looks like a burst.
TOTAL = "[5m]"
TOTAL_DESC = "All requests together, averaged over 5 minutes, idle time included. Tokens are counted when a request finishes."
_id = 0


def new_id():
    global _id
    _id += 1
    return _id


def steps(*pairs):
    return {"mode": "absolute", "steps": [{"color": c, "value": v} for c, v in pairs]}


def targets(exprs, instant=False):
    return [
        {"refId": chr(65 + i), "datasource": DS, "expr": e, "legendFormat": l, "instant": instant, "range": not instant}
        for i, (l, e) in enumerate(exprs)
    ]


def stat(title, exprs, x, y, w=4, unit="none", decimals=None, desc="", mappings=None, thresholds=None, instant=False, text="auto", low=None):
    return {
        "type": "stat", "id": new_id(), "title": title, "description": desc, "datasource": DS,
        "gridPos": {"h": 4, "w": w, "x": x, "y": y},
        "options": {
            "colorMode": "value", "graphMode": "none" if instant else "area", "justifyMode": "auto", "orientation": "auto",
            "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "textMode": text,
        },
        "fieldConfig": {
            "defaults": {
                "unit": unit, **({} if decimals is None else {"decimals": decimals}),
                **({} if low is None else {"min": low}),
                "mappings": mappings or [], "color": {"mode": "thresholds"},
                "thresholds": thresholds or steps(("green", None)), "custom": {},
            },
            "overrides": [],
        },
        "targets": targets(exprs, instant),
    }


def graph(title, exprs, x, y, unit="none", decimals=1, desc="", w=12, top=None, stack=False):
    return {
        "type": "timeseries", "id": new_id(), "title": title, "description": desc, "datasource": DS,
        "gridPos": {"h": 8, "w": w, "x": x, "y": y},
        "options": {
            "legend": {"calcs": ["mean", "max", "lastNotNull"], "displayMode": "table", "placement": "bottom", "showLegend": True},
            "tooltip": {"mode": "multi", "sort": "desc"},
        },
        "fieldConfig": {
            "defaults": {
                "unit": unit, "decimals": decimals, "min": 0, **({} if top is None else {"max": top}),
                "color": {"mode": "palette-classic"}, "thresholds": steps(("green", None)),
                "custom": {
                    "drawStyle": "line", "lineWidth": 2, "fillOpacity": 10, "showPoints": "never", "spanNulls": False,
                    "axisPlacement": "auto", "stacking": {"group": "A", "mode": "normal" if stack else "none"},
                },
            },
            "overrides": [],
        },
        "targets": targets(exprs),
    }


def row(title, y, repeat=None, panels=None):
    r = {
        "type": "row", "id": new_id(), "title": title, "collapsed": panels is not None,
        "gridPos": {"h": 1, "w": 24, "x": 0, "y": y}, "panels": panels or [],
    }
    if repeat:
        r |= {"repeat": repeat, "repeatDirection": "h"}
    return r


def r(metric, sel, window=RATE):
    return f"sum(rate({metric}{{{sel}}}{window}))"


def ratio(a, b):
    """a / b, and no point at all (rather than NaN) while b is zero."""
    return f"{a} / ({b} > 0)"


UP = [{"type": "value", "options": {"1": {"text": "UP", "color": "green", "index": 0}, "0": {"text": "DOWN", "color": "red", "index": 1}}}]


# --- All servers -----------------------------------------------------------
# One line per server, whatever its engine: "or" takes whichever metric it has.
ALL = 'llm_engine!="", name=~"$llama|$strata"'
BY = "by (llm_model, name)"
NAME = "{{llm_model}} ({{name}})"


def either(llama, strata, fn):
    return f"{fn(llama)} or {fn(strata)}"


def overview(y):
    def per(a, b):
        return f"sum {BY} (rate({a}{{{ALL}}}{RATE})) / (sum {BY} (rate({b}{{{ALL}}}{RATE})) > 0)"

    def total(m):
        return f"sum {BY} (rate({m}{{{ALL}}}{TOTAL}))"

    strata_read = total("vllm:prefix_cache_queries_total") + " - " + total("vllm:prefix_cache_hits_total")

    return [
        row("All servers", y),
        stat("Servers", [(NAME, f"max {BY} (up{{{ALL}}})")], 0, y + 1, w=12, mappings=UP, instant=True,
             thresholds=steps(("red", None), ("green", 1)),
             desc="Servers Prometheus is scraping now. One that was scaled to 0 is absent, not DOWN."),
        stat("Tokens generated (time range)", [(NAME, either(
            "llamacpp:tokens_predicted_total", "vllm:generation_tokens_total",
            lambda m: f"sum {BY} (increase({m}{{{ALL}}}[$__range]))"))], 12, y + 1, w=12, unit="short", decimals=1, instant=True),
        graph("Total generation speed (tok/s)", [(NAME, either("llamacpp:tokens_predicted_total", "vllm:generation_tokens_total", total))],
              0, y + 5, desc=TOTAL_DESC),
        graph("Total prompt reading speed (tok/s)", [(NAME, total("llamacpp:prompt_tokens_total") + " or " + strata_read)],
              12, y + 5, decimals=0, desc=TOTAL_DESC + " Tokens reused from the prompt cache aren't counted."),
        graph("Generation speed per request (tok/s)", [(NAME, per("llamacpp:tokens_predicted_total", "llamacpp:tokens_predicted_seconds_total")
              + " or " + per("vllm:generation_tokens_total", "strata:totals_decode_seconds_total"))], 0, y + 13,
              desc="What one request gets, on average, while it is generating. Goes down when several run at once."),
        graph("Requests running and waiting", [
            ("running: " + NAME, either("llamacpp:requests_processing", "vllm:num_requests_running", lambda m: f"sum {BY} ({m}{{{ALL}}})")),
            ("waiting: " + NAME, either("llamacpp:requests_deferred", "vllm:num_requests_waiting", lambda m: f"sum {BY} ({m}{{{ALL}}})")),
        ], 12, y + 13, decimals=0),
    ]


# --- A server's node and its GPU ---------------------------------------------
def hardware(server, x0, y):
    """The whole node's, whoever is using it. The pod's host IP joins it to the exporters."""
    # `>= bool 0` makes `up` always 1: this only finds the node, and a failed
    # scrape's 0 would otherwise multiply the GPU's numbers to zero.
    host = (f'max by (host_ip) (kube_pod_info * on (pod, namespace) group_left () '
            f'max by (pod, namespace) (label_replace(label_replace(up{{{server}}} >= bool 0, "pod", "$1", "kubernetes_pod_name", "(.+)"), '
            f'"namespace", "$1", "kubernetes_namespace", "(.+)")))')

    def on_host(expr):
        return f'label_replace({expr}, "host_ip", "$1", "instance", "([^:]+):.*") * on (host_ip) group_left () {host}'

    ram = "100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)"
    cpu = '100 * (1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}' + RATE + ")))"
    vram = "100 * node_drm_memory_vram_used_bytes / (node_drm_memory_vram_size_bytes > 0)"
    return [
        graph("GPU busy & VRAM (whole node)", [
            ("busy: {{card}}", on_host("node_drm_gpu_busy_percent")),
            ("busy: {{gpu}}", on_host("100 * gpu_utilization")),
            ("VRAM: {{card}}", on_host(vram)),
            ("VRAM: {{gpu}}", on_host("100 * gpu_memory_used_bytes / gpu_memory_total_bytes")),
        ], x0, y, unit="percent", top=100, desc="Every GPU in the server's node, including an integrated one."),
        graph("CPU & RAM (whole node)", [("CPU busy", on_host(cpu)), ("RAM used", on_host(ram))], x0 + 12, y, unit="percent", top=100),
    ]


# --- llama.cpp ---------------------------------------------------------------
def disk_cache(s, y):
    """--cache-disk. llama.cpp exports these as 0 without it."""
    def m(name):
        return f"llamacpp:prompt_cache_disk_{name}"

    def ranged(name, window="[$__range]"):
        return f"sum(increase({m(name)}{{{s}}}{window}))"

    waits = "Other requests wait meanwhile."
    return [
        stat("Disk cache: size", [("size", f"max({m('bytes')}{{{s}}})")], 0, y, unit="bytes", decimals=1, low=0,
             desc="Prompts dropped from the RAM cache and kept on disk. 0 when the server runs without --cache-disk."),
        stat("Disk cache: prompts held", [("prompts", f"max({m('files')}{{{s}}})")], 4, y, decimals=0, low=0),
        stat("Disk cache: loaded (time range)", [("prompts", ranged("loads_total"))], 8, y, decimals=0, instant=True,
             desc="Prompts read back instead of being processed again: what the disk cache is for. Near 0 while saves grow means it isn't paying off."),
        stat("Disk cache: saved (time range)", [("prompts", ranged("saves_total"))], 12, y, decimals=0, instant=True,
             desc="Prompts written when the RAM cache dropped them."),
        stat("Disk cache: average load", [("time", ratio(ranged("load_seconds_total"), ranged("loads_total")))], 16, y, unit="s", decimals=1, instant=True,
             desc="Time to read one prompt from disk, over the time range. " + waits),
        stat("Disk cache: average save", [("time", ratio(ranged("save_seconds_total"), ranged("saves_total")))], 20, y, unit="s", decimals=1, instant=True,
             desc="Time to write one prompt to disk, over the time range. " + waits),
        graph("Disk cache activity (prompts per 5 min)", [
            ("loaded", ranged("loads_total", TOTAL)), ("saved", ranged("saves_total", TOTAL)),
            ("removed to stay under the size limit", ranged("evictions_total", TOTAL)),
            ("not saved: {{reason}}", f"sum by (reason) (increase({m('skips_total')}{{{s}}}{TOTAL}))")], 0, y + 4,
              desc="Not saved: min_tokens is a prompt too short to be worth it, quota one larger than the whole limit, lora one with other adapters."),
        graph("Time blocked by the disk cache (share of wall time)", [
            ("loading", r(m("load_seconds_total"), s, TOTAL)), ("saving", r(m("save_seconds_total"), s, TOTAL))], 12, y + 4,
              unit="percentunit", stack=True, desc="Averaged over 5 minutes. " + waits),
    ]


def llama(y):
    s = 'name="$llama"'
    gen, gen_s = r("llamacpp:tokens_predicted_total", s), r("llamacpp:tokens_predicted_seconds_total", s)
    read, read_s = r("llamacpp:prompt_tokens_total", s), r("llamacpp:prompt_seconds_total", s)
    cached = r("llamacpp:prompt_tokens_cached_total", s)
    drafted, kept = r("llamacpp:spec_decode_num_draft_tokens_total", s), r("llamacpp:spec_decode_num_accepted_tokens_total", s)
    rounds = r("llamacpp:spec_decode_num_drafts_total", s)
    out = [row("llama.cpp: $llama", y, repeat="llama"),
        stat("Model", [("{{llm_model}}", f"max by (llm_model) (up{{{s}}})")], 0, y + 1, text="name", instant=True,
             thresholds=steps(("red", None), ("blue", 1)), desc="Red if the server is down."),
        stat("Generation (last request)", [("tok/s", f"max(llamacpp:predicted_tokens_seconds{{{s}}})")], 4, y + 1, decimals=1),
        stat("Prompt reading (last request)", [("tok/s", f"max(llamacpp:prompt_tokens_seconds{{{s}}})")], 8, y + 1, decimals=0),
        stat("Running / waiting", [("running", f"sum(llamacpp:requests_processing{{{s}}})"), ("waiting", f"sum(llamacpp:requests_deferred{{{s}}})")],
             12, y + 1, decimals=0, instant=True),
        stat("Longest context so far", [("tokens", f"max(llamacpp:n_tokens_max{{{s}}})")], 16, y + 1, unit="short", decimals=1, instant=True,
             desc="The most tokens one request has held since the server started."),
        stat("Tokens generated (time range)", [("tokens", f"sum(increase(llamacpp:tokens_predicted_total{{{s}}}[$__range]))")], 20, y + 1,
             unit="short", decimals=1, instant=True),
        graph("Generation speed (tok/s)", [("total", r("llamacpp:tokens_predicted_total", s, TOTAL)), ("per request, while generating", ratio(gen, gen_s))], 0, y + 5,
              desc="Total: " + TOTAL_DESC + " Per request: tokens / time spent generating, drafts included."),
        graph("Prompt reading speed (tok/s)", [("total", r("llamacpp:prompt_tokens_total", s, TOTAL)), ("per request, while reading", ratio(read, read_s))],
              12, y + 5, decimals=0, desc="Total: " + TOTAL_DESC + " Neither line counts tokens reused from the prompt cache."),
        graph("Prompt cache hit rate", [("from cache", ratio(cached, f"({cached} + {read})"))], 0, y + 13, unit="percentunit", top=1,
              desc="Share of prompt tokens reused instead of read again. Low means long waits before the first token."),
        graph("Drafted tokens kept", [("share kept", ratio(kept, drafted)), ("kept per draft", ratio(kept, rounds))], 12, y + 13, decimals=2,
              desc="Speculative decoding. Empty when the server runs without it."),
        graph("Requests", [("running", f"sum(llamacpp:requests_processing{{{s}}})"), ("waiting", f"sum(llamacpp:requests_deferred{{{s}}})"),
                           ("busy slots per step", f"max(llamacpp:n_busy_slots_per_decode{{{s}}})")], 0, y + 21),
        graph("Time spent (share of wall time)", [("reading prompts", read_s), ("generating", gen_s)], 12, y + 21, unit="percentunit", stack=True,
              desc="Summed over requests, so it can pass 100% with several at once."),
    ]
    return out + disk_cache(s, y + 29) + hardware(s, 0, y + 41)


# --- Strata ------------------------------------------------------------------
def strata(y):
    s = 'name="$strata"'
    gen, gen_s = r("vllm:generation_tokens_total", s), r("strata:totals_decode_seconds_total", s)
    asked, hits = r("vllm:prefix_cache_queries_total", s), r("vllm:prefix_cache_hits_total", s)
    read_s = r("strata:totals_prompt_seconds_total", s)

    def latency(m):
        return [("avg", ratio(r(m + "_sum", s), r(m + "_count", s)))] + [
            (f"p{int(q * 100)}", f"histogram_quantile({q}, sum by (le) (rate({m}_bucket{{{s}}}{RATE})))") for q in (0.5, 0.95)]

    out = [row("Strata: $strata", y, repeat="strata"),
        stat("Model", [("{{llm_model}}", f"max by (llm_model) (up{{{s}}})")], 0, y + 1, text="name", instant=True,
             thresholds=steps(("red", None), ("blue", 1)), desc="Red if the server is down."),
        stat("Engine state", [("{{state}}", f"max by (state) (strata:live_state{{{s}}}) == 1")], 4, y + 1, text="name", instant=True),
        stat("Generation (live)", [("tok/s", f"max(strata:live_tok_s{{{s}}})")], 8, y + 1, decimals=1),
        stat("Expert cache hits (last request)", [("hits", f"max(strata:last_hit_rate{{{s}}})")], 12, y + 1, unit="percentunit", decimals=1,
             thresholds=steps(("red", None), ("orange", 0.8), ("green", 0.9)),
             desc="Share of routed experts found in VRAM. Below about 85% the CPU misses dominate decode."),
        stat("Context used", [("used", f"max(vllm:kv_cache_usage_perc{{{s}}})")], 16, y + 1, unit="percentunit", decimals=1,
             thresholds=steps(("green", None), ("orange", 0.8), ("red", 0.95))),
        stat("Tokens generated (time range)", [("tokens", f"sum(increase(vllm:generation_tokens_total{{{s}}}[$__range]))")], 20, y + 1,
             unit="short", decimals=1, instant=True),
        graph("Generation speed (tok/s)", [("total", r("vllm:generation_tokens_total", s, TOTAL)), ("per request, while generating", ratio(gen, gen_s))], 0, y + 5,
              desc="Total: " + TOTAL_DESC),
        graph("Prompt reading speed (tok/s)", [
            ("total", r("vllm:prefix_cache_queries_total", s, TOTAL) + " - " + r("vllm:prefix_cache_hits_total", s, TOTAL)),
            ("per request, while reading", ratio(f"({asked} - {hits})", read_s))], 12, y + 5, decimals=0,
              desc="Total: " + TOTAL_DESC + " Neither line counts tokens reused from the prompt cache."),
        graph("Cache hit rates", [("expert cache (last request)", f"max(strata:last_hit_rate{{{s}}})"), ("prompt cache", ratio(hits, asked))],
              0, y + 13, unit="percentunit", top=1),
        graph("Drafted tokens kept", [("share kept", ratio(r("vllm:spec_decode_num_accepted_tokens_total", s), r("vllm:spec_decode_num_draft_tokens_total", s)))],
              12, y + 13, unit="percentunit", top=1),
        graph("Time to first token", latency("vllm:time_to_first_token_seconds"), 0, y + 21, unit="s"),
        graph("Request latency (end to end)", latency("vllm:e2e_request_latency_seconds"), 12, y + 21, unit="s"),
        graph("Requests", [("running", f"sum(vllm:num_requests_running{{{s}}})"), ("waiting", f"sum(vllm:num_requests_waiting{{{s}}})")], 0, y + 29),
        graph("Time spent (share of wall time)", [("reading prompts", read_s), ("generating", gen_s)], 12, y + 29, unit="percentunit", top=1, stack=True),
    ]
    return out + hardware(s, 0, y + 37)


def variable(name, label, engine):
    q = f'query_result(count by (name) (count_over_time(up{{llm_engine="{engine}"}}[$__range])))'
    return {
        "type": "query", "name": name, "label": label, "datasource": DS, "definition": q,
        "query": {"qryType": 3, "query": q, "refId": "PrometheusVariableQueryEditor-VariableQuery"},
        "regex": '/name="([^"]+)"/', "refresh": 2, "sort": 1, "includeAll": True, "multi": True,
        "current": {"selected": True, "text": "All", "value": "$__all"}, "options": [], "hide": 0, "skipUrlSync": False,
    }


dashboard = {
    "annotations": {"list": [{"builtIn": 1, "datasource": {"type": "grafana", "uid": "-- Grafana --"}, "enable": True, "hide": True,
                              "iconColor": "rgba(0, 211, 255, 1)", "name": "Annotations & Alerts", "type": "dashboard"}]},
    "description": "Every LLM server with an llm_engine pod label, found automatically. Generated by monitoring/dashboards/gen_llm.py.",
    "editable": True, "fiscalYearStartMonth": 0, "graphTooltip": 1, "id": None, "links": [], "liveNow": False,
    "refresh": "auto", "schemaVersion": 38, "style": "dark", "tags": ["llm", "ai", "llama.cpp", "strata"],
    "templating": {"list": [
        {"type": "datasource", "name": "DS_PROMETHEUS", "label": "Datasource", "query": "prometheus", "current": {}, "hide": 0,
         "includeAll": False, "multi": False, "options": [], "refresh": 1, "regex": "", "skipUrlSync": False},
        variable("llama", "llama.cpp", "llama.cpp"),
        variable("strata", "Strata", "strata"),
    ]},
    "time": {"from": "now-3h", "to": "now"}, "timepicker": {}, "timezone": "", "weekStart": "",
    "title": "LLM servers",
    "uid": "llamacpp-ryzen",  # kept: bookmarks use it
    "panels": overview(0) + llama(21) + strata(70),
}

if __name__ == "__main__":
    out = pathlib.Path(__file__).with_name("llamacpp.json")
    out.write_text(json.dumps(dashboard, indent=2, ensure_ascii=False) + "\n")
    print(f"{out.name}: {len(dashboard['panels'])} panels")
