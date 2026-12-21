#!/usr/bin/env python3
"""Lint an exploratory SQL batch BEFORE it reaches the production store.

Born from errors of this lane that wrote ERROR lines into the production
server log (18/12-21/12): an aggregate inside a numbered GROUP BY, a regex
repetition bound above 255 (PostgreSQL ARE limit), relpages*8192 overflowing
int4. `-v ON_ERROR_STOP=1` stops the batch at the first error and the server
logs it; this check catches the three recurring classes on the client side.

Reads SQL from stdin (or a file path), echoes it UNCHANGED on stdout when
clean (exit 0), prints the offending lines on stderr and prints nothing on
stdout otherwise (exit 1) -- so an empty pipe sends nothing to psql.

Usage (same pipeline as before, one prefix added):

    python -I myia_postgres/scripts/monitoring/sql_precheck.py <<'SQL' | docker exec -i postgres_production psql -U store_admin -d unified_store -At -v ON_ERROR_STOP=1
    SELECT ...
    SQL

--self-test replays the three real failures and clean counterparts.
"""
import re
import sys

AGG = re.compile(
    r"\b(count|sum|max|min|avg|string_agg|array_agg|json_agg|jsonb_agg|"
    r"bool_and|bool_or|every|percentile_cont|percentile_disc|stddev|variance)\s*\(",
    re.I,
)
NUM_GROUP = re.compile(
    r"\bGROUP\s+BY\s+([^;]*?)(?=\bHAVING\b|\bORDER\b|\bLIMIT\b|\bUNION\b|\bWINDOW\b|;|$)",
    re.I | re.S,
)
NUM_TOKEN = re.compile(r"(^|,)\s*\d+\s*(?=,|$)")
BOUND = re.compile(r"\{\s*(\d+)\s*(?:,\s*(\d+)\s*)?\}")
RELPAGES_MUL = re.compile(r"\brelpages\s*\*", re.I)
CASTS = ("::bigint", "::int8", "::numeric", "::float8")

MSGS = {
    "group": "numbered GROUP BY with an aggregate in the statement: name the columns/expressions in GROUP BY",
    "bound": "regex repetition bound > 255 (PostgreSQL ARE limit): use substr()/position() instead",
    "relpages": "relpages is int4: relpages*8192 overflows -- cast relpages::bigint first",
}


def _line(sql, pos):
    return sql.count("\n", 0, pos) + 1


def lint(sql):
    """Return a list of (line_number, kind, message). Pure text scan, no SQL parser."""
    problems = []
    offset = 0
    for stmt in sql.split(";"):
        start = offset
        offset += len(stmt) + 1
        if not stmt.strip():
            continue
        has_agg = bool(AGG.search(stmt))
        for m in NUM_GROUP.finditer(stmt):
            if has_agg and NUM_TOKEN.search(m.group(1)):
                problems.append((_line(sql, start + m.start()), "group", MSGS["group"]))
        for m in BOUND.finditer(stmt):
            hi = [int(g) for g in m.groups() if g is not None]
            if any(v > 255 for v in hi):
                problems.append((_line(sql, start + m.start()), "bound", MSGS["bound"]))
        for m in RELPAGES_MUL.finditer(stmt):
            before = stmt[max(0, m.start() - 14): m.start()].lower()
            if not any(c in before for c in CASTS):
                problems.append((_line(sql, start + m.start()), "relpages", MSGS["relpages"]))
    return problems


CASES = [
    ("ok", "SELECT 'role|' || coalesce(usename,'?') || '=' || count(*) FROM pg_stat_activity GROUP BY usename;"),
    ("ok", "SELECT state, count(*) FROM pg_stat_activity WHERE usename='unified_store' GROUP BY state;"),
    ("ok", "SELECT s.seat || '=' || count(*) FROM (SELECT CASE WHEN application_name LIKE 'roo-state-manager:%' THEN split_part(application_name,':',3) ELSE '(sans nom)' END AS seat FROM pg_stat_activity) s GROUP BY s.seat;"),
    ("ok", "SELECT c.relpages::bigint*8192 FROM pg_class c;"),
    ("ok", "SELECT substring(content from '(?i).{0,200}Q107') FROM roosync_dashboard_messages;"),
    ("ok", "SELECT regexp_replace(content, E'[\\\\n\\\\r]+', ' ', 'g') FROM t;"),
    ("ok", "SELECT left(content, 200) FROM t ORDER BY created_at DESC LIMIT 5;"),
    ("bad", "SELECT coalesce(state,'(null)') || '=' || count(*) FROM pg_stat_activity GROUP BY 1 ORDER BY count(*) DESC;"),
    ("bad", "SELECT round(relpages*8192/1048576.0,1) FROM pg_class;"),
    ("bad", "SELECT substring(content from '(?i).{0,200}Q107.{0,330}') FROM t;"),
    ("bad", "SELECT regexp_replace(content, '^.{1,300}$', '') FROM t;"),
    ("bad", "SELECT x, count(*) FROM t GROUP BY x, 2;"),
]


def self_test():
    failed = 0
    for expect, sql in CASES:
        got = "bad" if lint(sql) else "ok"
        if got != expect:
            failed += 1
            print("FAIL expect=%s got=%s: %s" % (expect, got, sql))
    print("self-test: %d/%d ok" % (len(CASES) - failed, len(CASES)))
    return 1 if failed else 0


def main(argv):
    for stream, newline in ((sys.stdin, None), (sys.stdout, "\n")):
        try:
            stream.reconfigure(encoding="utf-8", newline=newline)
        except (AttributeError, ValueError):
            pass
    if "--self-test" in argv[1:]:
        return self_test()
    args = [a for a in argv[1:] if a not in ("-", "--file")]
    if args:
        with open(args[0], encoding="utf-8") as fh:
            sql = fh.read()
    else:
        sql = sys.stdin.read()
    problems = lint(sql)
    for line, _kind, msg in problems:
        print("sql_precheck: line %d: %s" % (line, msg), file=sys.stderr)
    if problems:
        return 1
    sys.stdout.write(sql)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))