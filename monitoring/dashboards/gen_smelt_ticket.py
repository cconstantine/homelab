#!/usr/bin/env python3
# Generates smelt-ticket.json (the "smelt ticket" Grafana dashboard): everything
# known about one ticket. Edit this, not the JSON, then regenerate:
#   python3 monitoring/dashboards/gen_smelt_ticket.py > monitoring/dashboards/smelt-ticket.json
#
# Opened from a ticket link in the smelt dashboard, which passes the ticket and
# its traces (see smelt_panels.py). The trace row repeats, once per trace: a
# ticket has more than one when its Driver was replaced.
#
# One fetch, many panels: fetching a whole trace is heavy, and a dozen at once
# ran Tempo out of memory (2026-12-27). So the "Every span" panel alone fetches
# it and runs all the SQL (smelt_ticket_sql.py), and the others show its results.

import json
import sys

import smelt_ticket_sql as q
from smelt_panels import *

VIOLET, GREEN, GREY, PINK = "#9887ef", "#0aac23", "#8e8e8e", "#ee7fac"
ONE = 'span.smelt.prop.ticket="$ticket"'


SOURCE = nid()  # the panel that fetches the trace
def table(title, name, pos, desc, overrides=()):
    return shared(SOURCE, title, name, "table", pos, desc, {"showHeader": True, "cellHeight": "sm"}, {"custom": {"align": "auto", "minWidth": 88}}, overrides)


def units(unit, *names, **more):
    return [by_name(n, unit=unit, **more) for n in names]


def states(*pairs):
    return [{"type": "value", "options": {v: {"text": v, "color": c, "index": i} for i, (v, c) in enumerate(pairs)}}]


DONE = states(("Finished", "green"), ("Running", BLUE), ("finished", "text"), ("running", BLUE))
FAILED = {"thresholds": thr(("text", None), (RED, 1)), "color": {"mode": "thresholds"}, "custom__cellOptions": {"type": "color-text"}}

p = []
y = 0
p.extend(ticket_tables({
    "title": "Traces", "pos": gp(0, y, 14, 4), "desc": "Click the ticket to load all its traces and fit the time range to them. Do that after typing a ticket, or when the panels below show errors: they need a trace. Empty means no work on the ticket in the time range picked.",
    "selector": f'span.smelt.kind="inference" && {ONE}', "fn": "count_over_time()", "columns": "COUNT(*) AS `Traces`, SUM(v.__value__) AS `Model calls`", "order": "2", "defaults": {"unit": "none", "decimals": 0}}))
p.append(stat("Waiting for a model slot", traceql(f'{{resource.service.name="smelt" && name="turn" && {ONE}}} | sum_over_time(span.smelt.slot_wait_ms)', metricsQueryType="instant"),
              gp(14, y, 10, 4), "Time all seats' turns together stood waiting for the model provider to have a free slot, over the time range picked.", unit="ms", decimals=1, ds=TEMPO))
y += 4
p.append({"type": "row", "id": nid(), "title": "$ticket", "collapsed": False, "gridPos": gp(0, y, 24, 1), "panels": [], "repeat": "trace"}); y += 1

p.append(shared(SOURCE, "Trace $trace", "SUMMARY", "stat", gp(0, y, 24, 4),
                "Running until every seat has ended. Elapsed is first seat start to last end; Model and Command time add up all seats, so they can exceed it. Reviews counts code-reviewer seats. CI wait is commands of a ci-wait kind or that ran scripts/ci-wait. Cost is only for calls smelt has a price for: local models have none.",
                {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "/.*/", "values": False}, "colorMode": "value", "graphMode": "none",
                 "textMode": "value_and_name", "justifyMode": "center", "orientation": "vertical", "text": {"titleSize": 12, "valueSize": 20}},
                {"color": {"mode": "thresholds"}, "thresholds": PLAIN, "noValue": "–"},
                [by_name("Status", mappings=DONE), by_name("Started", unit="time:MMM D HH:mm"), *units("ms", "Elapsed", "Model time", "Command time", "CI wait", decimals=1),
                 by_name("Failed commands", thresholds=thr(("text", None), (YELLOW, 1))), by_name("Output tokens", unit="short"), by_name("Cost", unit="currencyUSD", decimals=2)])); y += 4

WORK = (("model", BLUE), ("tool", YELLOW), ("compaction", MAGENTA), ("waiting on a child", "#3d4147"),
        ("waiting on its parent", PINK), ("waiting on you", RED), ("waiting for room", GREY), ("waiting to call the model", "#6b8fb3"), ("waiting for more work", "#5c5648"))
# A command's state is its kind, any name the agent chose: colour the usual ones
# by how they start (label, pattern, colour). The rest get the threshold colour.
KINDS = (("test", "test", ORANGE), ("build", "build", GREEN), ("wait (CI or other)", "wait|ci[-_]wait", VIOLET),
         ("untagged", "untagged", "#a08a6b"))
STATE = states(*WORK, ("idle", "transparent")) + [
    {"type": "regex", "options": {"pattern": f"/^({k})([-_].*)?$/", "result": {"color": c, "index": 20 + i}}} for i, (_, k, c) in enumerate(KINDS)]


def key(title, pairs):
    return f"<b>{title}</b>&ensp;" + "&ensp; ".join(f'<span style="color:{c}">&#9632;</span>&nbsp;{n.replace(" ", "&nbsp;")}' for n, c in pairs)


# The chart's own legend has an entry per kind, dozens on some tickets. Giving
# kinds of a colour one label there would also hide the kind on hover, so the
# legend is this text panel under the chart.
KEY = "<div>" + key("Seat:", WORK) + "&emsp; " + key("Commands:", [(n, c) for n, _, c in KINDS] + [("any other kind (hover for its name)", AQUA)]) + "</div>"
p.append(shared(SOURCE, "Flame chart: what each seat was doing, when", "TIMELINE", "state-timeline", gp(0, y, 24, 14),
               "A lane per seat, in the order they started, and one below it for its commands, which run while the model works. A command shows the kind the agent gave it (untagged: none); usual kinds have their own colour, the rest share one: hover for the name. What it ran is in Commands. Drag across it to zoom; the traces link at the top fits the whole ticket. Gaps inside a turn are mostly waiting for a free model slot, which smelt records per turn and not as a step: see Slot wait in Turns. A seat still running has no persona yet: smelt sends that when the seat ends.",
               {"showValue": "never", "rowHeight": 0.85, "mergeValues": True, "alignValue": "left",
                "legend": {"showLegend": False, "displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"}},
               {"custom": {"fillOpacity": 90, "lineWidth": 0}, "mappings": STATE, "color": {"mode": "thresholds"}, "thresholds": thr((AQUA, None))},
               then=[{"id": "convertFieldType", "options": {"conversions": [{"targetField": "t", "destinationType": "time"}]}},
                                {"id": "partitionByValues", "options": {"fields": ["lane"], "keepFields": False, "naming": {"asLabels": True}}},
                                {"id": "renameByRegex", "options": {"regex": "^state (.*)$", "renamePattern": "$1"}}]))
y += 14
p.append({"type": "text", "id": nid(), "title": "", "transparent": True, "gridPos": gp(0, y, 24, 2), "options": {"mode": "html", "content": KEY}})
y += 2
p.append(shared(SOURCE, "Flame graph: where the time went", "FLAME", "flamegraph", gp(0, y, 24, 8),
               "The same time added up: seat, then kind of work, then the model, command kind, tool or wait, and under a command kind the commands themselves. Width is time. Click a block to focus on it. Waiting on a child is that child's own time seen from its parent, so the total is more than the time worked.",
               {}, {"unit": "ns"}))
y += 8
PART_COLOURS = {"Inference": BLUE, "Compaction": MAGENTA, "Model slot": "#6b8fb3", "Pacing": VIOLET, "Retry delay": "#b9a6ff", "Cluster room": GREY, "You": RED,
                "Parent": PINK, "Tools": YELLOW, "Command": ORANGE, "Child": "#3d4147", "More work": "#5c5648", "Not recorded": "#22252b"}
ORDER = "When several things happen at once, the first of these counts: " + ", ".join(n.lower() for _, n in q.PARTS) + "."
WAITED = " Model slot is waiting for the provider to have room, pacing is staying inside a Claude usage limit, parent is its answer to a question, and more work is idle until the parent's next message. smelt records those three and retry delays only from 2027-01; before that they are under Not recorded."
p.append(shared(SOURCE, "What each conversation was waiting for", "WALL", "barchart", gp(0, y, 24, 10),
               "Each seat's life from start to finish, every moment under one heading, so a bar is exactly its wall-clock time. " + ORDER + WAITED,
               {"orientation": "horizontal", "stacking": "normal", "showValue": "never", "xField": "Seat", "barWidth": 0.8, "groupWidth": 0.7, "fullHighlight": False,
                "legend": {"showLegend": True, "displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi", "sort": "desc", "hideZeros": True}},
               {"unit": "ms", "decimals": 1, "color": {"mode": "fixed"}, "custom": {"fillOpacity": 90, "lineWidth": 0}},
               [by_name(n, color={"mode": "fixed", "fixedColor": c}) for n, c in PART_COLOURS.items()],
               then=[{"id": "organize", "options": {"excludeByName": {"Wall clock": True}}}]))
y += 10
p.append(table("What each conversation was waiting for: adds up to its wall-clock time", "WALL", gp(0, y, 24, 12), "The bars above as numbers. " + ORDER + WAITED,
               [*units("ms", "Wall clock", *PART_COLOURS, decimals=1, custom__minWidth=80), by_name("Seat", custom__minWidth=130)]))
y += 12
p.append(table("Time each conversation spent on each component: overlaps count in full", "TOTALS", gp(0, y, 24, 12),
               "Every piece of work or waiting at its full length, so together they can exceed the wall-clock time: commands run side by side, and while the model works." + WAITED,
               [*units("ms", "All together", *PART_COLOURS, decimals=1, custom__minWidth=80), by_name("Seat", custom__minWidth=130)]))
y += 12
p.append(table("Seats", "SEATS", gp(0, y, 24, 8),
               "Each agent that worked on the ticket. Length is start to end, or to its latest work if still running. Sandbox and Docker are the CPU and memory it reserved. Click a conversation to open it in smelt, or to show its log lines below.",
               [by_name("Status", mappings=DONE, custom__cellOptions={"type": "color-text"}), *units("ms", "Length", decimals=1),
                by_name("Tokens out", unit="short"), by_name("Cost", unit="currencyUSD", decimals=2), by_name("Sandbox", custom__minWidth=115), by_name("Docker", custom__minWidth=110), by_name("Seat", custom__minWidth=130), by_name("Started", custom__minWidth=175), by_name("Model name", custom__minWidth=130),
                by_name("Conversation", unit="string", custom__minWidth=100, links=[
                    {"title": "Open in smelt", "url": "https://smelt.constantlee.us/conversation/${__value.raw}", "targetBlank": True},
                    {"title": "Show its log lines below", "url": "/d/smelt-ticket/smelt-ticket?${__url_time_range}&${ticket:queryparam}&${trace:queryparam}&var-conversation=${__value.raw}"}])]))
y += 8
p.append(table("Longest steps", "LONGEST", gp(0, y, 24, 9), "The 25 longest single steps: the first place to look for lost time.",
               [by_name("Length", unit="ms", decimals=1, custom__width=100), by_name("Seat", custom__width=140), by_name("Step", custom__minWidth=320, custom__inspect=True), by_name("Error", custom__width=250), by_name("Started", custom__width=175)]))
y += 9
p.append(table("Commands", "COMMANDS", gp(0, y, 24, 10), "Every command, newest first. Length runs to its finished notice. Command is what ran, with the secrets smelt recognised taken out; it is blank before 2026-12-31. Hover a cell to open it in full.",
               [by_name("Command", custom__minWidth=320, custom__inspect=True), by_name("Length", unit="ms", decimals=1, custom__width=100), by_name("Seat", custom__width=140), by_name("Kind", custom__width=150), by_name("Exit code", custom__width=90, **FAILED), by_name("Started", custom__width=175)]))
y += 10
p.append(table("Commands by kind", "COMMAND_KINDS", gp(0, y, 12, 8), "The kind is what the agent called it; untagged means it gave none.",
               [*units("ms", "Total", "Longest", decimals=1), by_name("Failed", **FAILED)]))
p.append(table("Tools", "TOOLS", gp(12, y, 12, 8), "Calls and time per tool. run_command is only the call that starts a command; the command's own time is to the left.",
               [*units("ms", "Total", "Longest", decimals=1), by_name("Tool", custom__minWidth=220)]))
y += 8
p.append(table("Models", "MODELS", gp(0, y, 24, 5), "New input is tokens the model had to read afresh; cached input it had read before.",
               [*units("ms", "Total", "Average", "Longest", decimals=1), *units("short", "New input", "Cached input", "Cache writes", "Output"), by_name("Cost", unit="currencyUSD", decimals=2), by_name("Model", custom__minWidth=175)]))
y += 5
source = panel("traces", "Every span", gp(0, y, 24, 16),
               [{"refId": "A", "datasource": TEMPO, "queryType": "traceId", "query": "$trace"},
                *(sql(k, v) for k, v in q.ALL.items())],
               "The raw trace, nested. Click a span for its attributes. This panel fetches the trace for all the others.", {}, {}, ds=MIXED,
               transformations=[{"id": "filterByRefId", "options": {"include": "A"}}])
source["id"] = SOURCE
p.append(source)
y += 16

p.append(row("Turns and logs", y)); y += 1
p.append(panel("table", "Turns", gp(0, y, 24, 9),
               [traceql(f'{{resource.service.name="smelt" && name="turn" && {ONE}}} | select(span.conversation_id, span.model, span.turn.steps, span.smelt.slot_wait_ms, span.turn.first_token_ms, span.turn.stopped, span:status, span:statusMessage)', tableType="spans", spss=100, limit=500)],
               "Each turn a seat took, newest first. Slot wait is time held for a free model slot; first text is how long until the first words. The span link opens that turn's own trace.",
               {"showHeader": True, "cellHeight": "sm", "sortBy": [{"displayName": "Start time", "desc": True}]}, {"custom": {"align": "auto"}},
               [*units("ms", "Slot wait", "First text", decimals=1), by_name("Conversation", unit="string"), by_name("Status", mappings=states(("error", RED), ("unset", "text")), custom__cellOptions={"type": "color-text"})], ds=TEMPO,
               transformations=[{"id": "organize", "options": {
                   "excludeByName": {k: True for k in ("traceIdHidden", "traceService", "traceName", "name", "service.name", "smelt.prop.ticket")},
                   "indexByName": {n: i for i, n in enumerate(("Start time", "conversation_id", "Duration", "turn.steps", "smelt.slot_wait_ms", "turn.first_token_ms", "status", "statusMessage", "turn.stopped", "model", "Span ID"))},
                   "renameByName": {"conversation_id": "Conversation", "turn.steps": "Steps", "smelt.slot_wait_ms": "Slot wait", "turn.first_token_ms": "First text", "status": "Status", "statusMessage": "Error", "turn.stopped": "Stopped", "model": "Model"}}}]))
y += 9
p.append(panel("logs", "Server log for conversation $conversation", gp(0, y, 24, 10),
               [{"refId": "A", "datasource": {"type": "loki", "uid": "loki"}, "queryType": "range", "maxLines": 500,
                 "expr": '{namespace="smelt-park", container="smelt"} |= `conversation_id=$conversation`'}],
               "Pick a conversation in the Seats table.", {"showTime": True, "wrapLogMessage": True, "sortOrder": "Descending", "enableLogDetails": True}, {}, ds={"type": "loki", "uid": "loki"}))
y += 10


def hidden(name, value="", **kw):
    return {"type": "textbox", "name": name, "query": value, "current": {"text": value, "value": value}, "hide": 2, **kw}


json.dump({
    "uid": "smelt-ticket", "title": "smelt ticket", "tags": ["smelt"], "timezone": "browser", "schemaVersion": 39, "editable": True,
    "description": "Everything known about one ticket smelt worked on. Open it from a ticket link in the smelt dashboard. Generated by monitoring/dashboards/gen_smelt_ticket.py.",
    "refresh": "", "time": {"from": "now-24h", "to": "now"}, "graphTooltip": 0,
    "templating": {"list": [
        hidden("ticket", label="Ticket") | {"hide": 0},
        {"type": "custom", "name": "trace", "label": "Trace", "query": "", "options": [], "current": {}, "multi": True, "includeAll": False, "allowCustomValue": True, "hide": 0},
        hidden("conversation", "none picked"),
    ]},
    "links": [
        {"type": "link", "title": "All tickets", "url": "/d/smelt/smelt", "icon": "dashboard"},
        {"type": "link", "title": "$ticket in Linear", "url": "https://linear.app/smelt-agent/issue/$ticket", "targetBlank": True, "icon": "external link"},
        {"type": "link", "title": "$ticket's pull requests", "url": "https://github.com/cconstantine/smelt/pulls?q=is%3Apr+$ticket", "targetBlank": True, "icon": "external link"}],
    "panels": p,
}, sys.stdout, indent=2, ensure_ascii=False)
print()
