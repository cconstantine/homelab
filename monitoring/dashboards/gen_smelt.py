#!/usr/bin/env python3
# Generates smelt.json (the "smelt" Grafana dashboard). Edit this, not the
# JSON, then regenerate:
#   python3 monitoring/dashboards/gen_smelt.py > monitoring/dashboards/smelt.json
#
# Two questions, top to bottom:
#   1. How well does smelt complete tickets? Merged PRs and deploys, then where
#      agents' time goes, per ticket.
#   2. How is smelt itself? Failures, waiting, latency, resources.
#
# Sources:
#   Prometheus, traces_spanmetrics_* -- counted from every span as it arrives, so
#     complete, and kept for a year. service="smelt" is the server's own spans;
#     service="smelt-agent" is the agent tree (SME-1226, from 2026-12-27).
#   Prometheus, smelt_* -- the server's /metrics.
#   Tempo (TraceQL metrics) -- the only source that knows a ticket, persona or
#     command kind. Needs tempo.yaml's live_store slack to see spans longer than
#     a couple of minutes, and its metrics max_duration for ranges over 24h.

import json
import sys

PROM = {"type": "prometheus", "uid": "${DS_PROMETHEUS}"}
TEMPO = {"type": "tempo", "uid": "tempo"}

# Fixed colour per thing, not per rank (dark steps of a colourblind-checked set).
BLUE, ORANGE, AQUA, YELLOW, MAGENTA, RED = "#338ced", "#e76624", "#00a888", "#d28e05", "#e24d8b", "#dc3c3d"

NS = 'kubernetes_namespace="smelt-park"'
AGENT = 'resource.service.name="smelt-agent"'
TICKET = 'span.smelt.prop.ticket=~"$ticket"'

# Shown on every panel that sums Tempo spans.
SHORT = " Undercounts: most work longer than a couple of minutes is missing if it ended before Tempo's live_store slack was raised (monitoring/config/tempo.yaml)."

_id = [0]


def nid():
    _id[0] += 1
    return _id[0]


def gp(x, y, w, h):
    return {"x": x, "y": y, "w": w, "h": h}


def spans(name, what="calls_total", window="$__range", by="", service="smelt", extra=""):
    """increase() of a span metric; name is a regex."""
    group = f" by ({by})" if by else ""
    return f'sum{group} (increase(traces_spanmetrics_{what}{{service="{service}", span_name=~"{name}"{extra}}}[{window}]))'


# A merge or a PR counts only when its tool call succeeded.
OK = ', status_code!="STATUS_CODE_ERROR"'
MERGED = "tool mcp__Github__merge_pull_request"
OPENED = "tool mcp__Github__create_pull_request"


def prom(expr, legend="", ref="A", instant=False, interval=None):
    t = {"refId": ref, "datasource": PROM, "expr": expr, "legendFormat": legend, "range": not instant, "instant": instant}
    if interval:
        t["interval"] = interval
    return t


def traceql(query, **kw):
    return {"refId": "A", "datasource": TEMPO, "queryType": "traceql", "query": query, "limit": 200, **kw}


def kind_sum(selector, fn, by):
    return traceql(f"{{{AGENT} && {selector}}} | {fn} by ({by})", metricsQueryType="instant")


def thr(*steps):
    return {"mode": "absolute", "steps": [{"color": c, "value": v} for c, v in steps]}


PLAIN = thr(("text", None))
BAD_AT_1 = thr(("green", None), ("red", 1))


def colour(name, c, label=None):
    props = [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]
    if label:
        props.append({"id": "displayName", "value": label})
    return {"matcher": {"id": "byName", "options": name}, "properties": props}


def panel(kind, title, pos, targets, desc, options, defaults, overrides=(), ds=PROM, **extra):
    return {"type": kind, "id": nid(), "title": title, "description": desc, "datasource": ds, "gridPos": pos,
            "targets": targets, "options": options,
            "fieldConfig": {"defaults": defaults, "overrides": list(overrides)}, **extra}


def row(title, y):
    return {"type": "row", "id": nid(), "title": title, "collapsed": False, "gridPos": gp(0, y, 24, 1), "panels": []}


def stat(title, target, pos, desc, unit="none", decimals=0, thresholds=PLAIN, mappings=(), ds=PROM, **extra):
    return panel("stat", title, pos, [target], desc,
                 {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                  "colorMode": "value", "graphMode": "none", "textMode": "value", "justifyMode": "auto"},
                 {"unit": unit, "decimals": decimals, "thresholds": thresholds, "color": {"mode": "thresholds"},
                  "mappings": list(mappings), "noValue": "–"}, ds=ds, **extra)


def graph(title, targets, pos, desc, unit="none", decimals=None, bars=False, stack=False, overrides=(), legend=None, soft_max=None, **extra):
    d = {"unit": unit, "min": 0, "color": {"mode": "palette-classic"},
         "custom": {"axisSoftMax": soft_max, "drawStyle": "bars" if bars else "line", "lineWidth": 1 if bars else 2, "fillOpacity": 80 if bars else 0,
                    "showPoints": "never", "spanNulls": False, "barWidthFactor": 0.8,
                    "stacking": {"mode": "normal" if stack else "none", "group": "A"}}}
    if decimals is not None:
        d["decimals"] = decimals
    show = len(targets) > 1 or "{{" in targets[0].get("legendFormat", "") if legend is None else legend
    return panel("timeseries", title, pos, targets, desc,
                 {"legend": {"showLegend": show, "displayMode": "list", "placement": "bottom", "calcs": []},
                  "tooltip": {"mode": "multi", "sort": "desc"}}, d, overrides, **extra)


def bars(title, target, pos, desc, unit="s", decimals=None, ds=TEMPO):
    """A name and a bar per series, longest first. A table, because the bar gauge drops the name of a lone bar."""
    d = {"unit": unit, "min": 0, "color": {"mode": "fixed", "fixedColor": BLUE}, "custom": {"align": "left"}}
    if decimals is not None:
        d["decimals"] = decimals
    if ds is TEMPO:
        desc += SHORT
    return panel("table", title, pos, [target], desc, {"showHeader": False, "cellHeight": "sm"}, d,
                 [{"matcher": {"id": "byName", "options": "Last *"},
                   "properties": [{"id": "custom.cellOptions", "value": {"type": "gauge", "mode": "basic", "valueDisplayMode": "text"}}]}],
                 ds=ds, transformations=ROWS + [{"id": "sortBy", "options": {"sort": [{"field": "Last *", "desc": True}]}},
                                                {"id": "limit", "options": {"limitField": 15}}])


# Tempo answers an instant query with one frame per series, its labels in the
# name: turn that into a row per series.
ROWS = [{"id": "reduce", "options": {"reducers": ["lastNotNull"], "mode": "seriesToRows"}}]


def matrix(title, query, pos, desc, across, unit, decimals=None, links=()):
    """A row per ticket and a column per `across` label."""
    d = {"unit": unit, "noValue": "", "custom": {"align": "auto", "filterable": False, "minWidth": 70}}
    if decimals is not None:
        d["decimals"] = decimals
    pattern = r'/(?=.*ticket="\\?"?(?<Ticket>[^"\\]+))(?=.*' + across + r'="\\?"?(?<Col>[^"\\]+))/'
    return panel("table", title, pos, [query], desc + SHORT,
                 {"showHeader": True, "cellHeight": "sm"}, d,
                 [{"matcher": {"id": "byRegexp", "options": "Ticket.*"},
                   "properties": [{"id": "displayName", "value": "Ticket"}, {"id": "unit", "value": "string"},
                                  {"id": "links", "value": list(links)}]}],
                 ds=TEMPO,
                 transformations=ROWS + [
                     {"id": "extractFields", "options": {"source": "Field", "format": "regexp", "regExp": pattern, "replace": False, "keepTime": False}},
                     {"id": "groupingToMatrix", "options": {"columnField": "Col", "rowField": "Ticket", "valueField": "Last *", "emptyValue": "null"}}])


p = []
y = 0

# ------------------------------------------------------------ at a glance
p.append(row("At a glance (over the time range picked)", y)); y += 1
UPDOWN = [{"type": "value", "options": {"1": {"text": "Up", "color": "green"}, "0": {"text": "Down", "color": "red"}}}]
glance = [
    ("smelt", prom('max(probe_success{job="smelt-blackbox"})', instant=True), "Whether https://smelt.constantlee.us answers now.", {"mappings": UPDOWN}),
    ("Alerts firing", prom('count(ALERTS{alertname=~"Smelt.*", alertstate="firing"}) or vector(0)', instant=True), "smelt's alerts firing now. Section 2 shows when each one fired.", {"thresholds": BAD_AT_1}),
    ("Failed turns", prom(f'100 * sum(increase(smelt_turn_failures_total{{{NS}}}[$__range])) / {spans("turn")}', instant=True),
     "Turns that ended in a failure, as a share of all turns.", {"unit": "percent", "decimals": 2, "thresholds": thr(("green", None), ("yellow", 1), ("red", 5))}),
    ("Sandboxes", prom('count(kube_pod_status_phase{namespace="smelt-park", pod=~"sandbox-.*", phase="Running"} == 1) or vector(0)', instant=True), "Sandbox pods running now.", {}),
    ("PRs merged", prom(spans(MERGED, extra=OK), instant=True), "Successful merges by smelt's agents. The nearest thing here to tickets completed: Linear's own status isn't in Prometheus or Tempo.", {}),
    ("Deploys", prom("count(count by (sha) (max_over_time(smelt_rules_info[$__range])))", instant=True), "Different smelt builds that ran in the time range, the first one included.", {}),
    ("Seats started", prom(spans("tool start_agent", extra=OK), instant=True), "Agents started, on ticket work or not.", {}),
    ("Seats per PR", prom(f'{spans("tool start_agent", extra=OK)} / ({spans(MERGED, extra=OK)} > 0.5)', instant=True), "Agents started for each PR merged. Rising means more review rounds, replaced seats or work that never merges.", {"decimals": 1}),
]
for i, (t, q, desc, kw) in enumerate(glance):
    p.append(stat(t, q, gp(i * 3, y, 3, 4), desc, **kw))
y += 4

# ------------------------------------------------------------ 1. tickets
p.append(row("1 · Completing tickets", y)); y += 1
DAY = {"timeFrom": "30d", "maxDataPoints": 60}
p.append(graph("PRs opened and merged per day",
               [prom(spans(OPENED, window="1d", extra=OK), "opened", "A", interval="1d"), prom(spans(MERGED, window="1d", extra=OK), "merged", "B", interval="1d")],
               gp(0, y, 12, 8), "Always the last 30 days. Each point is the 24 hours before it. Opened well above merged means work is piling up in review.",
               decimals=0, overrides=[colour("opened", ORANGE), colour("merged", BLUE)], **DAY))
p.append(graph("Agent hours per merged PR",
               [prom(f'{spans("turn", "latency_sum", "7d")} / 3600 / ({spans(MERGED, window="7d", extra=OK)} > 0.5) and on() (count(traces_spanmetrics_calls_total{{service="smelt", span_name="turn"}} offset 7d) > 0)', "hours of turns", interval="1d")],
               gp(12, y, 12, 8), "Always the last 30 days; each point averages the 7 days before it. Time agents spent in turns (model calls and tools) per PR merged, so lower is better. Counts all of smelt's turns, your own chats included.",
               unit="suffix: h", decimals=1, overrides=[colour("hours of turns", BLUE)], **DAY))
y += 8

WORK = [colour("inference", BLUE), colour("command", ORANGE), colour("tool", YELLOW), colour("compaction", MAGENTA)]
p.append(graph("Where agents' time goes",
               [prom(spans("inference|command|tool|compaction", "latency_sum", "$__interval", "span_name", "smelt-agent") + " / 3600", "{{span_name}}", interval="1h")],
               gp(0, y, 12, 9), "Hours of work by kind, all agents added together: inference is model calls, command includes waiting on CI. Time counts in the hour the work ended. Parts can overlap: a command can run in the background while the model works. Waiting is in the next panel. Starts 2026-12-27.",
               unit="suffix: h", decimals=1, bars=True, stack=True, overrides=WORK))
WAITS = [colour("wait.child", BLUE, "on a child"), colour("wait.parent", ORANGE, "on its parent"),
         colour("wait.user", AQUA, "on you"), colour("wait.room", YELLOW, "for cluster room")]
p.append(graph("What agents wait for",
               [traceql(f'{{{AGENT} && span.smelt.kind=~"wait.*"}} | sum_over_time(span:duration) by (span.smelt.kind)', metricsQueryType="range", step="1h")],
               gp(12, y, 12, 9), "Time seats sat idle until something woke them: a child's message or report, their parent's or your answer, or room on the cluster for a sandbox. Not extra work: while a seat waits on a child, the child's own work is in the panel to the left. Time counts in the hour the wait began, once it has ended. Waiting on CI is a command; waiting for a model slot is under Turns waiting." + SHORT,
               unit="s", bars=True, stack=True, overrides=WAITS, legend=True, ds=TEMPO))
y += 9
p.append(bars("Command time by kind", kind_sum('span.smelt.kind="command"', "sum_over_time(span:duration)", "span.smelt.command_kind"),
              gp(0, y, 12, 8), "Time commands ran, by the kind the agent gave: ci-wait is waiting on CI. Untagged means the agent gave none."))
p.append(bars("Failed commands by kind", kind_sum('span.smelt.kind="command" && span.smelt.exit_code != 0', "count_over_time()", "span.smelt.command_kind"),
              gp(12, y, 12, 8), "Commands that ended with a non-zero exit code. A failing test run is often the work itself (a test written first), so look for a change, not for zero.", unit="none", decimals=0))
y += 8

LINK = [{"title": "Show only ${__value.raw}", "url": "/d/smelt/smelt?${__url_time_range}&var-ticket=${__value.raw}"},
        {"title": "Open ${__value.raw} in Linear", "url": "https://linear.app/smelt-agent/issue/${__value.raw}", "targetBlank": True}]
p.append(matrix("Time per ticket, by kind of work",
                kind_sum(TICKET, "sum_over_time(span:duration)", "span.smelt.prop.ticket, span.smelt.kind"),
                gp(0, y, 12, 9), "Agent time on each ticket, all its seats added together. 'seat' is seats' whole lives, so it contains the others; wait.child is a seat idle until a child reports. Only tickets whose Driver was started with the ticket property (from 2026-12-27) appear, and only seats that have ended count in 'seat'.",
                "smelt.kind", "s", links=LINK))
p.append(matrix("Finished seats per ticket, by persona",
                kind_sum(f'span.smelt.kind="seat" && {TICKET} && span.smelt.persona != nil', "count_over_time()", "span.smelt.prop.ticket, span.smelt.persona"),
                gp(12, y, 12, 9), "How many seats of each persona a ticket used. More than one code-reviewer means extra review rounds; more than one ticket-driver means the Driver was replaced. Seats started without a persona are left out. A finished ticket-driver usually means the ticket is Done.",
                "smelt.persona", "none", 0, links=LINK))
y += 9
p.append(bars("Average seat length by persona", kind_sum('span.smelt.kind="seat"', "avg_over_time(span:duration)", "span.smelt.persona"),
              gp(0, y, 8, 8), "From start to finish, waiting included. All seats, whether or not they carry a ticket."))
p.append(bars("Output tokens per ticket", kind_sum(f'span.smelt.kind="inference" && {TICKET}', "sum_over_time(span.gen_ai.usage.output_tokens)", "span.smelt.prop.ticket"),
              gp(8, y, 8, 8), "Tokens the models wrote for each ticket, every model together.", unit="short"))
p.append(bars("Model cost per ticket", kind_sum(f'span.smelt.kind="inference" && {TICKET} && span.smelt.cost_usd != nil', "sum_over_time(span.smelt.cost_usd)", "span.smelt.prop.ticket"),
              gp(16, y, 8, 8), "Only calls smelt has a price for. Local models have none, so a ticket worked by them alone is missing here.", unit="currencyUSD", decimals=2))
y += 8
p.append(panel("table", "Finished seats", gp(0, y, 24, 9),
               [traceql(f'{{{AGENT} && span.smelt.kind="seat" && {TICKET}}} | select(span.smelt.prop.ticket, span.smelt.persona, span.smelt.model, span.smelt.conversation_id)', tableType="spans", spss=100)],
               "The seats behind the numbers above. The span link opens the ticket's whole trace. Tempo's search can leave out seats of a very long trace.",
               {"showHeader": True, "cellHeight": "sm", "sortBy": [{"displayName": "Start time", "desc": True}]},
               {"custom": {"align": "auto"}}, ds=TEMPO,
               transformations=[{"id": "organize", "options": {
                   "excludeByName": {k: True for k in ("traceIdHidden", "traceService", "traceName", "name", "service.name", "smelt.kind")},
                   "indexByName": {"Start time": 0, "smelt.prop.ticket": 1, "smelt.persona": 2, "Duration": 3, "smelt.model": 4, "smelt.conversation_id": 5, "Span ID": 6},
                   "renameByName": {"smelt.prop.ticket": "Ticket", "smelt.persona": "Persona", "smelt.model": "Model", "smelt.conversation_id": "Conversation"}}}]))
y += 9

# ------------------------------------------------------------ 2. internals
p.append(row("2 · How smelt itself is doing", y)); y += 1
p.append(panel("state-timeline", "Alerts", gp(0, y, 12, 8),
               [prom('max by (alertname) (ALERTS{alertname=~"Smelt.*", alertstate="firing"}) or label_replace(vector(0), "alertname", "(none)", "", "")', "{{alertname}}")],
               "When each smelt alert was firing. The (none) line is always there; with nothing under it, none fired.",
               {"showValue": "never", "rowHeight": 0.7, "mergeValues": True, "legend": {"showLegend": False, "displayMode": "list", "placement": "bottom"}},
               {"color": {"mode": "thresholds"}, "thresholds": thr(("#2a2d33", None), (RED, 1)), "custom": {"fillOpacity": 85, "lineWidth": 0},
                "mappings": [{"type": "value", "options": {"0": {"text": "–", "color": "#2a2d33"}, "1": {"text": "Firing", "color": RED}}}]}))
p.append(graph("Failures",
               [prom(f'sum(increase(smelt_turn_failures_total{{{NS}}}[$__interval]))', "turns", "A", interval="1h"),
                prom(f'sum(increase(smelt_pod_start_failures_total{{{NS}, reason!~"cancelled|already_running|volume_pinned"}}[$__interval]))', "sandbox starts", "B", interval="1h"),
                prom(f'sum(increase(smelt_http_responses_total{{{NS}, class="5xx"}}[$__interval]))', "HTTP 5xx", "C", interval="1h"),
                prom(f'sum(increase(smelt_panics_total{{{NS}}}[$__interval]))', "panics", "D", interval="1h")],
               gp(12, y, 12, 8), "How many of each. Sandbox starts leave out the reasons the alert leaves out: cancelled, already running, volume pinned.",
               decimals=0, soft_max=4, bars=True, stack=True, overrides=[colour("turns", BLUE), colour("sandbox starts", ORANGE), colour("HTTP 5xx", AQUA), colour("panics", MAGENTA)]))
y += 8
p.append(bars("Tool errors", prom(f'sum by (tool, kind) (increase(smelt_tool_errors_total{{{NS}}}[$__range])) > 0.5', "{{tool}} ({{kind}})", instant=True),
              gp(0, y, 12, 9), "Errors per tool over the time range, worst 15. 'caller' is a call the agent got wrong; 'tool' is the tool itself failing.", unit="none", decimals=0, ds=PROM))
p.append(graph("Turns waiting", [prom(f'max by (kind) (max_over_time(smelt_turns_waiting{{{NS}}}[$__interval]))', "{{kind}}", interval="1m")],
               gp(12, y, 6, 9), "Turns held before a model call: slot is the model's request limit, gate is a Claude usage limit, retry is waiting to try again.",
               decimals=0, overrides=[colour("slot", BLUE), colour("gate", ORANGE), colour("retry", AQUA)]))
p.append(graph("Longest stuck",
               [prom(f"max(smelt_turn_no_step_oldest_seconds{{{NS}}}) / 60", "turn without a step", "A"),
                prom(f"max(smelt_seat_report_owed_oldest_seconds{{{NS}}}) / 60", "report owed to parent", "B"),
                prom(f"max(smelt_seat_waiting_oldest_seconds{{{NS}}}) / 60", "question to parent", "C")],
               gp(18, y, 6, 9), "Age of the oldest of each. They alert at 3.5, 4 and 6 hours.", unit="suffix: min",
               overrides=[colour("turn without a step", BLUE), colour("report owed to parent", ORANGE), colour("question to parent", AQUA)]))
y += 9


def quantile(q, name, by=""):
    return (f'histogram_quantile({q}, sum by (le{by}) (rate(traces_spanmetrics_latency_bucket{{service="smelt", span_name=~"{name}"}}[$__rate_interval])))')


p.append(graph("Page and API latency, p95",
               [prom(quantile(0.95, "GET /conversation/[{]id[}]"), "open a conversation", "A", interval="10m"),
                prom(quantile(0.95, "GET /api/conversations/tree"), "agent tree", "B", interval="10m"),
                prom(quantile(0.95, "GET /api/storage"), "storage", "C", interval="10m")],
               gp(0, y, 8, 8), "95% of requests were at least this fast.", unit="s",
               overrides=[colour("open a conversation", BLUE), colour("agent tree", ORANGE), colour("storage", AQUA)]))
p.append(graph("Model call time, median", [prom(quantile(0.5, "chat .*", ", span_name"), "{{span_name}}", interval="10m")],
               gp(8, y, 8, 8), "Half of the calls to each model finished within this. Claude Code calls aren't in it: they send no chat span.", unit="s"))
p.append(graph("Compaction and sandbox start, average",
               [prom('sum(increase(traces_spanmetrics_latency_sum{service="smelt", span_name="compaction"}[$__interval])) / (sum(increase(traces_spanmetrics_latency_count{service="smelt", span_name="compaction"}[$__interval])) > 0) / 60', "compaction", "A", interval="1h"),
                prom('sum(increase(traces_spanmetrics_latency_sum{service="smelt", span_name="wait_for_running"}[$__interval])) / (sum(increase(traces_spanmetrics_latency_count{service="smelt", span_name="wait_for_running"}[$__interval])) > 0) / 60', "sandbox start", "B", interval="1h")],
               gp(16, y, 8, 8), "Average per hour. Sandbox start includes waiting for room on the cluster.", unit="suffix: min", decimals=1,
               overrides=[colour("compaction", BLUE), colour("sandbox start", ORANGE)]))
y += 8
p.append(graph("Server memory",
               [prom('max(container_memory_working_set_bytes{namespace="smelt-park", container="smelt"})', "used", "A"),
                prom('max(kube_pod_container_resource_limits{namespace="smelt-park", container="smelt", resource="memory"})', "limit", "B")],
               gp(0, y, 8, 8), "The smelt server pod; during a deploy, the larger of the old and new.", unit="bytes",
               overrides=[colour("used", BLUE), {"matcher": {"id": "byName", "options": "limit"},
                          "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": RED}}, {"id": "custom.lineStyle", "value": {"fill": "dash", "dash": [8, 8]}}]}]))
p.append(graph("Database connections",
               [prom(f"sum(smelt_db_pool_size{{{NS}}} - smelt_db_pool_idle{{{NS}}})", "in use", "A"), prom(f"sum(smelt_db_pool_size{{{NS}}})", "open", "B")],
               gp(8, y, 8, 8), "The server's Postgres pool.", decimals=0, overrides=[colour("in use", BLUE), colour("open", ORANGE)]))
p.append(graph("Database size", [prom('max(pg_database_size_bytes{datname="smelt"})', "smelt")],
               gp(16, y, 8, 8), "smelt's Postgres database.", unit="bytes", overrides=[colour("smelt", BLUE)]))

dashboard = {
    "uid": "smelt", "title": "smelt", "tags": ["smelt"], "timezone": "browser", "schemaVersion": 39, "editable": True,
    "description": "How well smelt completes tickets, and how smelt itself is running. Generated by monitoring/dashboards/gen_smelt.py.",
    "refresh": "auto", "time": {"from": "now-24h", "to": "now"}, "graphTooltip": 1,
    "templating": {"list": [
        {"type": "datasource", "name": "DS_PROMETHEUS", "label": "Datasource", "query": "prometheus", "current": {}, "hide": 2},
        {"type": "textbox", "name": "ticket", "label": "Ticket (regex)", "query": "SME-.*",
         "current": {"text": "SME-.*", "value": "SME-.*"}, "description": "Narrows the per-ticket panels, e.g. SME-1443."},
    ]},
    "annotations": {"list": [
        {"name": "Deploys", "enable": True, "datasource": PROM, "iconColor": "#9c9c9c", "step": "5m", "titleFormat": "Deploy {{sha}}",
         "expr": "count by (sha) (smelt_rules_info) unless count by (sha) (smelt_rules_info offset 5m)"}]},
    "links": [{"type": "link", "title": "Linear", "url": "https://linear.app/smelt-agent", "targetBlank": True, "icon": "external link"}],
    "panels": p,
}
json.dump(dashboard, sys.stdout, indent=2, ensure_ascii=False)
print()
