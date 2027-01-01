"""SQL for the smelt ticket dashboard (gen_smelt_ticket.py).

Grafana SQL expressions, run over one whole trace fetched by id: table A, one
row per span, its attributes a JSON list in `tags`. TraceQL can't do this job:
its search stops at 100 spans a trace and its metrics can't say which seat a
span belongs to.

Traps in Grafana 13.2.4's SQL engine: JSON_EXTRACT with a NULL path crashes the
query (so attributes come out through JSON_TABLE), and a query may read at most
100,000 cells, about 5,500 spans of a trace.

And it is slow, so these queries are shaped for it (timed 2026-12-28 on a
1,700-span trace, when Summary and the flame graph hit its 10 s limit):
- It works a WITH table out again at every mention, and a subquery in a SELECT
  list again for every row. So each query mentions sp, the costly part, as few
  times as it can, and output that needs several passes over one table joins a
  table of numbers (lv) instead of a UNION ALL of the same table.
- A window aggregate without ORDER BY costs the square of its partition's rows
  (a seat can have thousands), so seats are found with GROUP BY.
One SQL expression cannot read another's result, so each query repeats BASE.
"""


def _attr(key, name):
    return f"MAX(IF(j.k = '{key}', j.v, '')) AS {name}"


ATTRS = ",\n    ".join(_attr(k, n) for k, n in [
    ("smelt.kind", "kind"), ("smelt.persona", "persona"), ("smelt.conversation_id", "conv"), ("smelt.model", "model"),
    ("smelt.command_kind", "cmd"), ("smelt.command", "txt"), ("smelt.exit_code", "code"), ("gen_ai.tool.name", "tool"),
    ("gen_ai.usage.input_tokens", "tin"), ("gen_ai.usage.cache_read_input_tokens", "tcache"),
    ("gen_ai.usage.cache_creation_input_tokens", "tnew"),
    ("gen_ai.usage.output_tokens", "tout"), ("smelt.cost_usd", "cost"),
    ("smelt.sandbox.memory_request", "mem"), ("smelt.sandbox.cpu_request", "cpu"),
    ("smelt.sandbox.docker_memory_request", "dmem"), ("smelt.sandbox.docker_cpu_request", "dcpu")])

# sp: one row per span, times in ms.
# seat: one row per seat. Every span's parent is its seat (a seat's too, if it
#   has one). A seat's own span is sent only when it ends, so a parent id with
#   no span of its own is a seat still running (persona unknown).
# named: seats numbered per persona in the order they started.
# w: every span of work or waiting, with its seat's name.
BASE = f"""WITH sp AS (
  SELECT a.spanID AS id, a.parentSpanID AS pid, a.operationName AS op, a.statusCode AS st, a.statusMessage AS msg,
    a.startTime AS s, a.startTime + a.duration AS e, a.duration AS d,
    {ATTRS}
  FROM A a, JSON_TABLE(a.tags, '$[*]' COLUMNS (k VARCHAR(100) PATH '$.key', v VARCHAR(2000) PATH '$.value')) j
  WHERE a.serviceName = 'smelt-agent'
  GROUP BY a.spanID, a.parentSpanID, a.operationName, a.statusCode, a.statusMessage, a.startTime, a.duration
), g AS (
  SELECT IF(op = 'seat', id, pid) AS id, MAX(IF(op = 'seat', 1, 0)) AS done,
    MAX(IF(op = 'seat', IF(persona = '', 'no persona', persona), '')) AS persona,
    MAX(IF(op = 'seat', conv, '')) AS conv, MAX(IF(op = 'seat', model, '')) AS own_model, MAX(model) AS any_model,
    MAX(IF(op = 'seat', mem, '')) AS mem, MAX(IF(op = 'seat', cpu, '')) AS cpu,
    MAX(IF(op = 'seat', dmem, '')) AS dmem, MAX(IF(op = 'seat', dcpu, '')) AS dcpu,
    MAX(IF(op = 'seat', s, NULL)) AS own_s, MIN(s) AS first_s, MAX(IF(op = 'seat', e, NULL)) AS owseat_e, MAX(e) AS last_e
  FROM sp WHERE op = 'seat' OR pid <> '' GROUP BY 1
), seat AS (
  SELECT id, IF(done = 1, persona, 'running seat') AS persona, conv, IF(done = 1, own_model, any_model) AS model,
    mem, cpu, dmem, dcpu, IF(done = 1, own_s, first_s) AS s, IF(done = 1, owseat_e, last_e) AS e, done
  FROM g
), named AS (
  SELECT seat.*, CONCAT(persona, ' ', ROW_NUMBER() OVER (PARTITION BY persona ORDER BY s)) AS name FROM seat
), w AS (
  SELECT sp.*, named.name AS seat, named.s AS seat_s, named.e AS seat_e FROM sp JOIN named ON sp.pid = named.id WHERE sp.op <> 'seat'
), lv AS (
  SELECT 0 AS l UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4
)
"""

# A command's text on one line. smelt sends it from 2026-12-31 (SME-1509), with
# the secrets it recognises taken out; older spans have none.
LINE = "REPLACE(txt, '\n', ' ')"

NUM = "CAST({} AS DOUBLE)".format
DAY = "CAST(FROM_UNIXTIME({} / 1000) AS DATETIME)".format

SUMMARY = BASE + f""", t AS (
  SELECT MIN(done) AS done, MIN(s) AS s, MAX(e) AS e, COUNT(*) AS n, SUM(IF(persona = 'code-reviewer', 1, 0)) AS reviews FROM named
)
SELECT
  IF(MIN(t.done) = 1, 'Finished', 'Running') AS `Status`,
  {DAY("MIN(t.s)")} AS `Started`,
  MIN(t.e) - MIN(t.s) AS `Elapsed`,
  MIN(t.n) AS `Seats`,
  MIN(t.reviews) AS `Reviews`,
  SUM(IF(op = 'inference', d, 0)) AS `Model time`,
  SUM(IF(op = 'command', d, 0)) AS `Command time`,
  SUM(IF(cmd LIKE 'ci-wait%' OR cmd LIKE 'ci_wait%' OR txt LIKE '%scripts/ci-wait %', d, 0)) AS `CI wait`,
  SUM(IF(op = 'command' AND code NOT IN ('', '0'), 1, 0)) AS `Failed commands`,
  SUM(IF(op = 'inference', 1, 0)) AS `Model calls`,
  SUM({NUM("tout")}) AS `Output tokens`,
  NULLIF(SUM({NUM("cost")}), 0) AS `Cost`
FROM t LEFT JOIN w ON TRUE"""

# The flame chart. Two lanes a seat, since commands run while the model works.
# A row is a change of state: each span's start, and 'idle' where a lane has
# nothing until its next span.
TIMELINE = BASE + """, lane AS (
  SELECT CONCAT(seat, IF(op = 'command', ' · commands', '')) AS lane, seat_s, s, e,
    CASE WHEN op = 'inference' THEN 'model'
      WHEN op = 'command' THEN cmd
      WHEN op = 'wait' THEN CASE kind WHEN 'wait.child' THEN 'waiting on a child' WHEN 'wait.parent' THEN 'waiting on its parent'
        WHEN 'wait.user' THEN 'waiting on you' WHEN 'wait.room' THEN 'waiting for room'
        WHEN 'wait.work' THEN 'waiting for more work' ELSE 'waiting to call the model' END
      ELSE op END AS state
  FROM w
), run AS (
  SELECT lane.*, MAX(e) OVER (PARTITION BY lane ORDER BY s ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS upto,
    LEAD(s) OVER (PARTITION BY lane ORDER BY s) AS nxt
  FROM lane
), pts AS (
  SELECT IF(l = 0, s, upto) AS t, lane, seat_s, IF(l = 0, state, 'idle') AS state
  FROM run JOIN lv ON l = 0 OR (l = 1 AND (nxt IS NULL OR nxt > upto))
)
SELECT CAST(t AS SIGNED) AS t, lane, state FROM pts ORDER BY seat_s, lane, t"""

# The flame graph: seat > kind > detail (> a command's text), as nested sets (depth first, by path).
FLAME = BASE + f""", leaf AS (
  SELECT seat, seat_s,
    CASE WHEN op = 'inference' THEN 'model calls' WHEN op = 'command' THEN 'commands' WHEN op = 'tool' THEN 'tools'
      WHEN op = 'wait' THEN 'waiting' ELSE op END AS grp,
    CASE WHEN op = 'inference' THEN model WHEN op = 'command' THEN cmd WHEN op = 'tool' THEN tool
      WHEN op = 'wait' THEN REPLACE(kind, 'wait.', 'on ') ELSE 'compaction' END AS detail,
    IF(op = 'command', SUBSTRING({LINE}, 1, 200), '') AS line, SUM(d) AS v
  FROM w GROUP BY 1, 2, 3, 4, 5
), rnk AS (
  SELECT leaf.*, DENSE_RANK() OVER (ORDER BY seat_s, seat) AS r FROM leaf
), node AS (
  SELECT l AS level, IF(l > 0, r, 0) AS r, IF(l > 1, grp, '') AS g, IF(l > 2, detail, '') AS x, IF(l > 3, line, '') AS c,
    MAX(CASE l WHEN 0 THEN 'all seats' WHEN 1 THEN seat WHEN 2 THEN grp WHEN 3 THEN detail ELSE line END) AS label,
    SUM(v) AS value, SUM(IF(l = IF(line = '', 3, 4), v, 0)) AS self
  FROM rnk JOIN lv ON l < 4 OR line <> '' GROUP BY 1, 2, 3, 4, 5
)
SELECT level, value * 1000000 AS value, self * 1000000 AS self, label FROM node ORDER BY r, g, x, level, c"""

SEATS = BASE + f"""SELECT n.name AS `Seat`, IF(n.done = 1, 'finished', 'running') AS `Status`, {DAY("n.s")} AS `Started`,
  n.e - n.s AS `Length`,
  SUM(IF(w.op = 'inference', 1, 0)) AS `Calls`, SUM({NUM("w.tout")}) AS `Tokens out`, NULLIF(SUM({NUM("w.cost")}), 0) AS `Cost`,
  SUM(IF(w.op = 'compaction', 1, 0)) AS `Compacted`,
  n.model AS `Model name`, IF(n.mem = '', '', CONCAT(n.cpu, ' / ', n.mem)) AS `Sandbox`,
  IF(n.dmem = '', '', CONCAT(n.dcpu, ' / ', n.dmem)) AS `Docker`, n.conv AS `Conversation`
FROM named n LEFT JOIN w ON w.pid = n.id
GROUP BY n.name, n.done, n.s, n.e, n.model, n.mem, n.cpu, n.dmem, n.dcpu, n.conv ORDER BY n.s"""

# What a seat can be doing or waiting for: (smelt.kind, column). First is what
# counts when several happen at once, in WALL: a compaction's span encloses its
# model calls and their waits, so it comes after them. smelt sends wait.slot, .pacing,
# .retry and .work only from the build that added them (2027-01).
PARTS = [("inference", "Inference"), ("wait.slot", "Model slot"), ("wait.pacing", "Pacing"), ("wait.retry", "Retry delay"), ("compaction", "Compaction"),
         ("wait.room", "Cluster room"), ("wait.user", "You"), ("wait.parent", "Parent"), ("tool", "Tools"), ("command", "Command"),
         ("wait.child", "Child"), ("wait.work", "More work")]

# Each moment of a seat's life under one heading, so a row adds up to the seat's
# length. A span adds 20^rank at its start and takes it away at its end; the
# running sum's highest power of 20 is then the first of PARTS under way (fewer
# than 20 of a kind run at once). One sum, not one per kind, to be quick. Not a
# bigger base: SUM is a double, exact only up to 2^53.
_RANK = [(20 ** (len(PARTS) - 1 - i), k, n) for i, (k, n) in enumerate(PARTS)]
WALL = BASE + f""", ev AS (
  SELECT pid, id, l, IF(l = 0, s, IF(e > seat_e, seat_e, e)) AS t,
    IF(l = 0, 1, -1) * CASE kind {" ".join(f"WHEN '{k}' THEN {r}" for r, k, _ in _RANK)} ELSE 0 END AS v, seat, seat_s, seat_e
  FROM w JOIN lv ON l < 2
), run AS (
  SELECT seat, seat_s, seat_e, LEAD(t) OVER (PARTITION BY pid ORDER BY t, id, l) - t AS d,
    SUM(v) OVER (PARTITION BY pid ORDER BY t, id, l ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS x
  FROM ev
), lab AS (
  SELECT seat, seat_s, seat_e, d, CASE {" ".join(f"WHEN x >= {r} THEN '{k}'" for r, k, _ in _RANK)} ELSE '' END AS k FROM run
)
SELECT seat AS `Seat`, seat_e - seat_s AS `Wall clock`,
  {", ".join(f"NULLIF(SUM(IF(k = '{k}', d, 0)), 0) AS `{n}`" for k, n in PARTS)},
  seat_e - seat_s - SUM(IF(k <> '', d, 0)) AS `Not recorded`
FROM lab GROUP BY seat, seat_s, seat_e ORDER BY seat_s"""

# The same kinds, each in full: they overlap, so a row can exceed the length.
TOTALS = BASE + f"""SELECT seat AS `Seat`, SUM(d) AS `All together`,
  {", ".join(f"NULLIF(SUM(IF(kind = '{k}', d, 0)), 0) AS `{n}`" for k, n in PARTS)}
FROM w GROUP BY seat, seat_s ORDER BY seat_s"""

COMMANDS = BASE + f"""SELECT {DAY("s")} AS `Started`, seat AS `Seat`, cmd AS `Kind`, {LINE} AS `Command`, d AS `Length`, code AS `Exit code`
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
  CASE WHEN op = 'inference' THEN CONCAT('model call, ', tout, ' tokens out') WHEN op = 'command' THEN CONCAT(cmd, IF(txt = '', ' command', CONCAT(': ', {LINE})))
    WHEN op = 'tool' THEN CONCAT('tool: ', tool) WHEN op = 'wait' THEN REPLACE(kind, 'wait.', 'waiting on ') ELSE op END AS `Step`,
  d AS `Length`, IF(st = 2, CONCAT('error: ', msg), '') AS `Error`
FROM w ORDER BY d DESC LIMIT 25"""

ALL = {k: v for k, v in globals().items() if k in
       ("SUMMARY", "TIMELINE", "FLAME", "SEATS", "WALL", "TOTALS", "COMMANDS", "COMMAND_KINDS", "TOOLS", "MODELS", "LONGEST")}
