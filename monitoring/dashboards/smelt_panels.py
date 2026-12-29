"""Panels and queries shared by the smelt dashboards (gen_smelt.py, gen_smelt_ticket.py)."""

import json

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


def spans(name, what="calls_total", window="$__range", by="", service="smelt", extra="", offset=""):
    """increase() of a span metric; name is a regex."""
    group = f" by ({by})" if by else ""
    shift = f" offset {offset}" if offset else ""
    return f'sum{group} (increase(traces_spanmetrics_{what}{{service="{service}", span_name=~"{name}"{extra}}}[{window}]{shift}))'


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


def sql(ref, expression):
    return {"refId": ref, "datasource": {"type": "__expr__", "uid": "__expr__"}, "type": "sql", "expression": expression}


MIXED = {"type": "datasource", "uid": "-- Mixed --"}
SHARED = {"type": "datasource", "uid": "-- Dashboard --"}


def shared(source, title, name, kind, pos, desc, options, defaults, overrides=(), then=()):
    """A panel showing the result called `name` of the panel with id `source`, so
    that Tempo is asked once: many heavy queries at a time run it out of memory."""
    return panel(kind, title, pos, [{"refId": "A", "datasource": SHARED, "panelId": source, "withTransforms": False}], desc, options, defaults, overrides,
                 ds=SHARED, transformations=[{"id": "filterByRefId", "options": {"include": name}}, *then])


def by_name(name, **props):
    return {"matcher": {"id": "byName", "options": name},
            "properties": [{"id": k.replace("__", "."), "value": v} for k, v in props.items()]}


HIDDEN = {"custom__hideFrom": {"viz": True, "legend": True, "tooltip": True}, "custom__hidden": True}

# ---- Links to a ticket's own dashboard
#
# That dashboard draws whole traces, fetched by id, and Grafana can't look an id
# up from a ticket by itself. So a link carries them all, with a time range that
# holds them: a query's `link` column, hidden, ending the URL.
TICKET_LINK = [{"title": "Everything about ${__data.fields.Ticket}",
                "url": "/d/smelt-ticket/smelt-ticket?var-ticket=${__data.fields.Ticket}${__data.fields.link:raw}"}]


# Label values arrive in quotes. seen_at's points are `step` apart: pad by one each side.
def ticket_sql(source, columns, order):
    return f"""WITH v AS (
  SELECT REPLACE(`span.smelt.prop.ticket`, '"', '') AS ticket, {source}.* FROM {source}
), seen AS (
  SELECT REPLACE(`span.smelt.prop.ticket`, '"', '') AS ticket, REPLACE(`trace:id`, '"', '') AS trace,
    UNIX_TIMESTAMP(time) * 1000 AS t, __value__ AS n FROM seen_at
), step AS (
  SELECT IF(COUNT(DISTINCT t) > 1, (MAX(t) - MIN(t)) / (COUNT(DISTINCT t) - 1), 3600000) AS ms FROM seen
), tr AS (
  SELECT ticket, trace, MIN(t) AS t0, MAX(t) AS t1 FROM seen WHERE n > 0 GROUP BY ticket, trace
), link AS (
  SELECT ticket, CONCAT(GROUP_CONCAT(CONCAT('&var-trace=', trace) ORDER BY t0 SEPARATOR ''),
    '&from=', CAST(MIN(t0 - ms) AS SIGNED), '&to=', CAST(MAX(t1 + ms) AS SIGNED)) AS link
  FROM tr CROSS JOIN step GROUP BY ticket
)
SELECT v.ticket AS `Ticket`, {columns}, link.link AS link
FROM v JOIN link ON v.ticket = link.ticket GROUP BY v.ticket, link.link ORDER BY {order}"""


def ticket_tables(*tables):
    """Tables with a row per ticket, each {title, pos, desc, selector, fn, by, columns, order, defaults, overrides}.
    The first one runs the queries for all of them."""
    source, targets, panels = nid(), [], []
    for i, t in enumerate(tables):
        keys = "span.smelt.prop.ticket, trace:id" + (f", {t['by']}" if "by" in t else "")
        targets += [{**traceql(f"{{{AGENT} && {t['selector']}}} | {t['fn']} by ({keys})", metricsQueryType="instant"), "refId": f"v{i}", "hide": True},
                    sql(f"table{i}", ticket_sql(f"v{i}", t["columns"], t["order"]))]
        panels.append(shared(source, t["title"], f"table{i}", "table", t["pos"], t["desc"] + SHORT, {"showHeader": True, "cellHeight": "sm"},
                             {"custom": {"align": "auto", "minWidth": 70}, "noValue": "", **t["defaults"]},
                             [by_name("Ticket", unit="string", links=TICKET_LINK, custom__minWidth=90), by_name("link", **HIDDEN), *t.get("overrides", ())]))
    # When each trace had work. Its cells count against the SQL limit (100,000),
    # so few points: enough for about 900 traces.
    targets.append({**traceql(f"{{{AGENT} && {TICKET}}} | count_over_time() by (span.smelt.prop.ticket, trace:id)", metricsQueryType="range"), "refId": "seen_at", "hide": True})
    panels[0].update(id=source, targets=targets, datasource=MIXED, maxDataPoints=16)
    return panels
