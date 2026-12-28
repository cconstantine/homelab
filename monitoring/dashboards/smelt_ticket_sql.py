"""SQL for the smelt ticket dashboard (gen_smelt_ticket.py).

Grafana SQL expressions, run over one whole trace fetched by id: table A, one
row per span, its attributes a JSON list in `tags`. TraceQL can't do this job:
its search stops at 100 spans a trace and its metrics can't say which seat a
span belongs to.

Traps in Grafana 13.2.4's SQL engine: JSON_EXTRACT with a NULL path crashes the
query (so attributes come out through JSON_TABLE), and a query may read at most
100,000 cells, about 5,500 spans of a trace.
"""


def _attr(key, name):
    return f"MAX(IF(j.k = '{key}', j.v, '')) AS {name}"


ATTRS = ",\n    ".join(_attr(k, n) for k, n in [
    ("smelt.kind", "kind"), ("smelt.persona", "persona"), ("smelt.conversation_id", "conv"), ("smelt.model", "model"),
    ("smelt.command_kind", "cmd"), ("smelt.exit_code", "code"), ("gen_ai.tool.name", "tool"),
    ("gen_ai.usage.input_tokens", "tin"), ("gen_ai.usage.cache_read_input_tokens", "tcache"),
    ("gen_ai.usage.cache_creation_input_tokens", "tnew"),
    ("gen_ai.usage.output_tokens", "tout"), ("smelt.cost_usd", "cost"),
    ("smelt.sandbox.memory_request", "mem"), ("smelt.sandbox.cpu_request", "cpu"),
    ("smelt.sandbox.docker_memory_request", "dmem"), ("smelt.sandbox.docker_cpu_request", "dcpu")])

# sp: one row per span, times in ms.
# seat: one row per seat. A seat's own span is sent only when it ends, so a
#   parent id with no span of its own is a seat still running (persona unknown).
# named: seats numbered per persona in the order they started.
# w: every span of work or waiting, with its seat's name.
BASE = f"""WITH sp AS (
  SELECT a.spanID AS id, a.parentSpanID AS pid, a.operationName AS op, a.statusCode AS st, a.statusMessage AS msg,
    a.startTime AS s, a.startTime + a.duration AS e, a.duration AS d,
    {ATTRS}
  FROM A a, JSON_TABLE(a.tags, '$[*]' COLUMNS (k VARCHAR(100) PATH '$.key', v VARCHAR(300) PATH '$.value')) j
  WHERE a.serviceName = 'smelt-agent'
  GROUP BY a.spanID, a.parentSpanID, a.operationName, a.statusCode, a.statusMessage, a.startTime, a.duration
), seat AS (
  SELECT id, IF(persona = '', 'no persona', persona) AS persona, conv, model, mem, cpu, dmem, dcpu, s, e, 1 AS done FROM sp WHERE op = 'seat'
  UNION ALL
  SELECT pid, 'running seat', '', MAX(model), '', '', '', '', MIN(s), MAX(e), 0 FROM sp
  WHERE pid <> '' AND pid NOT IN (SELECT id FROM sp WHERE op = 'seat') GROUP BY pid
), named AS (
  SELECT seat.*, CONCAT(persona, ' ', ROW_NUMBER() OVER (PARTITION BY persona ORDER BY s)) AS name FROM seat
), w AS (
  SELECT sp.*, named.name AS seat, named.s AS seat_s FROM sp JOIN named ON sp.pid = named.id WHERE sp.op <> 'seat'
)
"""

NUM = "CAST({} AS DOUBLE)".format
DAY = "CAST(FROM_UNIXTIME({} / 1000) AS DATETIME)".format

SUMMARY = BASE + f"""SELECT
  IF((SELECT MIN(done) FROM seat) = 1, 'Finished', 'Running') AS `Status`,
  (SELECT {DAY("MIN(s)")} FROM seat) AS `Started`,
  (SELECT MAX(e) - MIN(s) FROM seat) AS `Elapsed`,
  (SELECT COUNT(*) FROM seat) AS `Seats`,
  (SELECT COUNT(*) FROM seat WHERE persona = 'code-reviewer') AS `Reviews`,
  SUM(IF(op = 'inference', d, 0)) AS `Model time`,
  SUM(IF(op = 'command', d, 0)) AS `Command time`,
  SUM(IF(cmd = 'ci-wait', d, 0)) AS `CI wait`,
  SUM(IF(op = 'command' AND code NOT IN ('', '0'), 1, 0)) AS `Failed commands`,
  SUM(IF(op = 'inference', 1, 0)) AS `Model calls`,
  SUM({NUM("tout")}) AS `Output tokens`,
  NULLIF(SUM({NUM("cost")}), 0) AS `Cost`
FROM w"""

# The flame chart. Two lanes a seat, since commands run while the model works.
# A row is a change of state: each span's start, and 'idle' where a lane has
# nothing until its next span.
TIMELINE = BASE + """, lane AS (
  SELECT CONCAT(seat, IF(op = 'command', ' · commands', '')) AS lane, seat_s, s, e,
    CASE WHEN op = 'inference' THEN 'model'
      WHEN op = 'command' THEN IF(cmd IN ('test', 'ci-wait', 'build'), cmd, 'other command')
      WHEN op = 'wait' THEN CASE kind WHEN 'wait.child' THEN 'waiting on a child' WHEN 'wait.parent' THEN 'waiting on its parent'
        WHEN 'wait.user' THEN 'waiting on you' ELSE 'waiting for room' END
      ELSE op END AS state
  FROM w
), run AS (
  SELECT lane.*, MAX(e) OVER (PARTITION BY lane ORDER BY s ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS upto,
    LEAD(s) OVER (PARTITION BY lane ORDER BY s) AS nxt
  FROM lane
), pts AS (
  SELECT s AS t, lane, seat_s, state FROM run
  UNION ALL
  SELECT upto, lane, seat_s, 'idle' FROM run WHERE nxt IS NULL OR nxt > upto
)
SELECT CAST(t AS SIGNED) AS t, lane, state FROM pts ORDER BY seat_s, lane, t"""

# The flame graph: seat > kind > detail, as nested sets (depth first, by path).
FLAME = BASE + """, leaf AS (
  SELECT seat, seat_s,
    CASE WHEN op = 'inference' THEN 'model calls' WHEN op = 'command' THEN 'commands' WHEN op = 'tool' THEN 'tools'
      WHEN op = 'wait' THEN 'waiting' ELSE op END AS grp,
    CASE WHEN op = 'inference' THEN model WHEN op = 'command' THEN cmd WHEN op = 'tool' THEN tool
      WHEN op = 'wait' THEN REPLACE(kind, 'wait.', 'on ') ELSE 'compaction' END AS detail, SUM(d) AS v
  FROM w GROUP BY 1, 2, 3, 4
), rnk AS (
  SELECT leaf.*, DENSE_RANK() OVER (ORDER BY seat_s, seat) AS r FROM leaf
), node AS (
  SELECT 0 AS level, SUM(v) AS value, 0 AS self, 'all seats' AS label, 0 AS r, '' AS g, '' AS x FROM rnk
  UNION ALL SELECT 1, SUM(v), 0, seat, r, '', '' FROM rnk GROUP BY seat, r
  UNION ALL SELECT 2, SUM(v), 0, grp, r, grp, '' FROM rnk GROUP BY r, grp
  UNION ALL SELECT 3, v, v, detail, r, grp, detail FROM rnk
)
SELECT level, value * 1000000 AS value, self * 1000000 AS self, label FROM node ORDER BY r, g, level, x"""

SEATS = BASE + f"""SELECT n.name AS `Seat`, IF(n.done = 1, 'finished', 'running') AS `Status`, {DAY("n.s")} AS `Started`,
  n.e - n.s AS `Length`,
  SUM(IF(w.op = 'inference', w.d, 0)) AS `Model`, NULLIF(SUM(IF(w.op = 'command', w.d, 0)), 0) AS `Commands`,
  SUM(IF(w.op = 'tool', w.d, 0)) AS `Tools`, NULLIF(SUM(IF(w.op = 'wait', w.d, 0)), 0) AS `Waiting`,
  SUM(IF(w.op = 'inference', 1, 0)) AS `Calls`, SUM({NUM("w.tout")}) AS `Tokens out`, NULLIF(SUM({NUM("w.cost")}), 0) AS `Cost`,
  SUM(IF(w.op = 'compaction', 1, 0)) AS `Compacted`,
  n.model AS `Model name`, IF(n.mem = '', '', CONCAT(n.cpu, ' / ', n.mem)) AS `Sandbox`,
  IF(n.dmem = '', '', CONCAT(n.dcpu, ' / ', n.dmem)) AS `Docker`, n.conv AS `Conversation`
FROM named n LEFT JOIN w ON w.pid = n.id
GROUP BY n.name, n.done, n.s, n.e, n.model, n.mem, n.cpu, n.dmem, n.dcpu, n.conv ORDER BY n.s"""

COMMANDS = BASE + f"""SELECT {DAY("s")} AS `Started`, seat AS `Seat`, cmd AS `Kind`, d AS `Length`, code AS `Exit code`
FROM w WHERE op = 'command' ORDER BY s DESC"""

COMMAND_KINDS = BASE + """SELECT cmd AS `Kind`, SUM(d) AS `Total`, COUNT(*) AS `Runs`,
  SUM(IF(code NOT IN ('', '0'), 1, 0)) AS `Failed`, MAX(d) AS `Longest`
FROM w WHERE op = 'command' GROUP BY cmd ORDER BY 2 DESC"""

TOOLS = BASE + """SELECT tool AS `Tool`, COUNT(*) AS `Calls`, SUM(d) AS `Total`, MAX(d) AS `Longest`
FROM w WHERE op = 'tool' GROUP BY tool ORDER BY 2 DESC"""

MODELS = BASE + f"""SELECT model AS `Model`, COUNT(*) AS `Calls`, SUM(d) AS `Total`, AVG(d) AS `Average`, MAX(d) AS `Longest`,
  SUM({NUM("tin")}) AS `New input`, SUM({NUM("tcache")}) AS `Cached input`, SUM({NUM("tnew")}) AS `Cache writes`,
  SUM({NUM("tout")}) AS `Output`, NULLIF(SUM({NUM("cost")}), 0) AS `Cost`
FROM w WHERE op = 'inference' GROUP BY model ORDER BY 3 DESC"""

LONGEST = BASE + f"""SELECT {DAY("s")} AS `Started`, seat AS `Seat`,
  CASE WHEN op = 'inference' THEN CONCAT('model call, ', tout, ' tokens out') WHEN op = 'command' THEN CONCAT('command: ', cmd)
    WHEN op = 'tool' THEN CONCAT('tool: ', tool) WHEN op = 'wait' THEN REPLACE(kind, 'wait.', 'waiting on ') ELSE op END AS `Step`,
  d AS `Length`, IF(st = 2, CONCAT('error: ', msg), '') AS `Error`
FROM w ORDER BY d DESC LIMIT 25"""

ALL = {k: v for k, v in globals().items() if k in
       ("SUMMARY", "TIMELINE", "FLAME", "SEATS", "COMMANDS", "COMMAND_KINDS", "TOOLS", "MODELS", "LONGEST")}
