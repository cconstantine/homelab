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

from smelt_panels import *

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
               # A 1d step puts the points at midnight in the browser's time
               # zone. offset -1d makes each count the day that starts at its
               # point, so today's is today so far: without it, each point was
               # the day before, and today had none until midnight.
               [prom(spans(OPENED, window="1d", extra=OK, offset="-1d"), "opened", "A", interval="1d"), prom(spans(MERGED, window="1d", extra=OK, offset="-1d"), "merged", "B", interval="1d")],
               gp(0, y, 12, 8), "Always the last 30 days. Each point is one day, midnight to midnight in your time zone; today's is so far. Opened well above merged means work is piling up in review.",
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
WAITS = [colour("wait.parent", ORANGE, "on its parent"), colour("wait.slot", BLUE, "for a model slot"), colour("wait.pacing", "#9887ef", "pacing for a usage limit"), colour("wait.retry", MAGENTA, "before a retry"),
         colour("wait.user", AQUA, "on you"), colour("wait.room", YELLOW, "for cluster room")]
p.append(graph("What agents wait for",
               [traceql(f'{{{AGENT} && span.smelt.kind=~"wait.*" && span.smelt.kind !~ "wait.child|wait.work"}} | sum_over_time(span:duration) by (span.smelt.kind)', metricsQueryType="range", step="1h")],
               gp(12, y, 12, 9), "Time seats were held up by something other than work: their parent's or your answer, room on the cluster for a sandbox, and, from 2027-01, a free model slot, pacing for a usage limit or the delay before a retry. Left out: commands, which are work (panel to the left), and idling until a child reports or the parent sends more, when the work is in another conversation. A ticket's own dashboard breaks each conversation's whole time down. Time counts in the hour the wait began, once it has ended." + SHORT,
               unit="s", bars=True, stack=True, overrides=WAITS, legend=True, ds=TEMPO))
y += 9
p.append(bars("Command time by kind", kind_sum('span.smelt.kind="command"', "sum_over_time(span:duration)", "span.smelt.command_kind"),
              gp(0, y, 12, 8), "Time commands ran, by the kind the agent gave. Untagged means it gave none. Agents tag waiting on CI as ci-wait or wait: what each slow command ran is below."))
p.append(bars("Failed commands by kind", kind_sum('span.smelt.kind="command" && span.smelt.exit_code != 0', "count_over_time()", "span.smelt.command_kind"),
              gp(12, y, 12, 8), "Commands that ended with a non-zero exit code. A failing test run is often the work itself (a test written first), so look for a change, not for zero.", unit="none", decimals=0))
y += 8
p.append(panel("table", "Commands over 5 minutes", gp(0, y, 24, 9),
               [traceql(f'{{{AGENT} && span.smelt.kind="command" && span.smelt.command != nil && span:duration > 5m}} | select(span.smelt.prop.ticket, span.smelt.command_kind, span.smelt.command, span.smelt.exit_code)', tableType="spans", spss=100)],
               "What the slow commands ran, longest first. smelt takes out the secrets it recognises. Hover a command to open it in full. Only commands from 2026-12-31 on have their text. The span link opens the whole trace.",
               {"showHeader": True, "cellHeight": "sm", "sortBy": [{"displayName": "Duration", "desc": True}]},
               {"custom": {"align": "auto"}},
               [by_name("Command", custom__minWidth=500, custom__inspect=True), by_name("Start time", custom__width=175), by_name("Kind", custom__width=150),
                by_name("Duration", custom__width=110), by_name("Exit code", custom__width=90), by_name("Span ID", custom__width=160),
                by_name("Ticket", custom__width=100, links=[{"title": "Everything about ${__value.raw}", "url": "/d/smelt-ticket/smelt-ticket?var-ticket=${__value.raw}&var-trace=${__data.fields.traceIdHidden}&${__url_time_range}"}])], ds=TEMPO,
               transformations=[{"id": "organize", "options": {
                   "excludeByName": {k: True for k in ("traceService", "traceName", "name", "service.name", "smelt.kind")},
                   "indexByName": {"Start time": 0, "smelt.prop.ticket": 1, "smelt.command_kind": 2, "smelt.command": 3, "Duration": 4, "smelt.exit_code": 5, "Span ID": 6},
                   "renameByName": {"smelt.prop.ticket": "Ticket", "smelt.command_kind": "Kind", "smelt.command": "Command", "smelt.exit_code": "Exit code"}}}]))
y += 9

SUMS = ", ".join(f"NULLIF(SUM(IF(v.`span.smelt.kind` = '\"{k}\"', v.__value__, 0)), 0) AS `{n}`" for k, n in [
    ("seat", "Seats' lives"), ("inference", "Model"), ("command", "Commands"), ("tool", "Tools"), ("wait.child", "Wait: child"),
    ("wait.parent", "Wait: parent"), ("wait.user", "Wait: you"), ("wait.room", "Wait: room"), ("compaction", "Compaction")])
GAUGE = {"custom__cellOptions": {"type": "gauge", "mode": "basic", "valueDisplayMode": "text"}, "color": {"mode": "fixed", "fixedColor": BLUE}, "min": 0}
PERSONAS = ", ".join(f"NULLIF(SUM(IF(v.`span.smelt.persona` = '\"{k}\"', v.__value__, 0)), 0) AS `{n}`" for k, n in [
    ("ticket-driver", "Driver"), ("planner", "Planner"), ("developer", "Developer"), ("code-reviewer", "Reviewer"),
    ("integrator", "Integrator"), ("deployer", "Deployer")]) + ", SUM(v.__value__) AS `All`"
CALLS = f'span.smelt.kind="inference" && {TICKET}'
p.extend(ticket_tables(
    {"title": "Time per ticket, by kind of work", "pos": gp(0, y, 14, 9),
     "desc": "Click a ticket for everything about it. Agent time on each ticket, all its seats added together. Seats' lives is each finished seat from start to end, so it contains the others; Wait: child is a seat idle until a child reports. Only tickets whose Driver was started with the ticket property (from 2026-12-27) appear.",
     "selector": TICKET, "fn": "sum_over_time(span:duration)", "by": "span.smelt.kind", "columns": SUMS, "order": "3 DESC", "defaults": {"unit": "s"}},
    {"title": "Finished seats per ticket, by persona", "pos": gp(14, y, 10, 9),
     "desc": "How many seats of each persona a ticket used. More than one reviewer means extra review rounds; more than one driver means the Driver was replaced. A finished driver usually means the ticket is Done. All counts seats of any persona, or none.",
     "selector": f'span.smelt.kind="seat" && {TICKET}', "fn": "count_over_time()", "by": "span.smelt.persona", "columns": PERSONAS, "order": "`All` DESC", "defaults": {"unit": "none", "decimals": 0}},
    {"title": "Output tokens per ticket", "pos": gp(8, y + 9, 8, 8), "desc": "Tokens the models wrote for each ticket, every model together.",
     "selector": CALLS, "fn": "sum_over_time(span.gen_ai.usage.output_tokens)", "columns": "SUM(v.__value__) AS `Tokens`", "order": "2 DESC", "defaults": {"unit": "short"}, "overrides": [by_name("Tokens", **GAUGE)]},
    {"title": "Model cost per ticket", "pos": gp(16, y + 9, 8, 8), "desc": "Only calls smelt has a price for. Local models have none, so a ticket worked by them alone is missing here.",
     "selector": f"{CALLS} && span.smelt.cost_usd != nil", "fn": "sum_over_time(span.smelt.cost_usd)", "columns": "SUM(v.__value__) AS `Cost`", "order": "2 DESC", "defaults": {"unit": "currencyUSD", "decimals": 2}, "overrides": [by_name("Cost", **GAUGE)]}))
y += 9
p.append(bars("Average seat length by persona", kind_sum('span.smelt.kind="seat"', "avg_over_time(span:duration)", "span.smelt.persona"),
              gp(0, y, 8, 8), "From start to finish, waiting included. All seats, whether or not they carry a ticket."))
y += 8
p.append(panel("table", "Finished seats", gp(0, y, 24, 9),
               [traceql(f'{{{AGENT} && span.smelt.kind="seat" && {TICKET}}} | select(span.smelt.prop.ticket, span.smelt.persona, span.smelt.model, span.smelt.conversation_id)', tableType="spans", spss=100)],
               "The seats behind the numbers above. The span link opens the ticket's whole trace. Tempo's search can leave out seats of a very long trace.",
               {"showHeader": True, "cellHeight": "sm", "sortBy": [{"displayName": "Start time", "desc": True}]},
               {"custom": {"align": "auto"}},
               [by_name("Ticket", links=[{"title": "Everything about ${__value.raw}", "url": "/d/smelt-ticket/smelt-ticket?var-ticket=${__value.raw}&var-trace=${__data.fields.traceIdHidden}&${__url_time_range}"}])], ds=TEMPO,
               transformations=[{"id": "organize", "options": {
                   "excludeByName": {k: True for k in ("traceService", "traceName", "name", "service.name", "smelt.kind")},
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
         "expr": "count by (sha) (smelt_rules_info) unless count by (sha) (smelt_rules_info offset 5m)",
         # Not on the 30-day panels: that many markers hide the lines.
         "filter": {"exclude": True, "ids": [x["id"] for x in p if x.get("timeFrom") == "30d"]}}]},
    "links": [{"type": "link", "title": "Linear", "url": "https://linear.app/smelt-agent", "targetBlank": True, "icon": "external link"}],
    "panels": p,
}
json.dump(dashboard, sys.stdout, indent=2, ensure_ascii=False)
print()
