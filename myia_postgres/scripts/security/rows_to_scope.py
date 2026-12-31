"""Turn a scanner row list into the scope table of mask-by-fingerprint.sh (ids and column names only).

Reads either shape produced by the read-only scanner:
  - scan shape:   [{"t": "messages", "per": {"KEY_NAME": ["content", "tool_calls"]}, "meta": {"id": "123", ...}}, ...]
  - list shape:   [{"table": "messages", "id": "123", "task_id": "...", "machine": "...", "names": {"KEY_NAME": ["content"]}}, ...]
Writes one TSV line per row on stdout:  <table>\t<row id>\t<column,column>
and a summary (counts by table and column, key names) on stderr. Never prints a stored value: the lists hold none.

v2 (31/12/2026): every carrier column of the table is written, not only the columns the scanner named.
The scanner's own per-column counts are printed on stderr, to be compared with the counts of the check
run (the tool must see at least what the scanner saw; a difference is said before any write).

Usage: python -I rows_to_scope.py <rows.json> [--exclude-name CONTROL ...] > scope.tsv
Exit 1 on an unknown table, an unexpected column or a missing id.
"""
import csv
import json
import sys
from collections import Counter

# The carrier columns of each table: every column that can hold a value.
COLUMNS = {
    "messages": ("content", "tool_calls"),
    "roosync_messages": ("body", "options"),
    "roosync_dashboard_messages": ("content",),
    "roosync_attachments": ("payload",),
}
ID_IS_BIGINT = {"messages": True, "roosync_messages": False,
                "roosync_dashboard_messages": True, "roosync_attachments": False}


def entries(path):
    with open(path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    for item in data:
        if "t" in item and "per" in item:
            table = str(item["t"])
            ident = item.get("meta", {}).get("id")
            names = item["per"]
        else:
            table = str(item["table"])
            ident = item.get("id")
            names = item["names"]
        yield table, ident, {str(name): [str(c) for c in cols] for name, cols in names.items()}


def main(argv):
    # LF whatever the platform: on Windows a redirected text stdout would end each line with CRLF.
    sys.stdout.reconfigure(newline="\n")
    path = argv[0]
    exclude = set()
    rest = argv[1:]
    while rest:
        if rest[0] == "--exclude-name" and len(rest) > 1:
            exclude.add(rest[1])
            rest = rest[2:]
        else:
            raise SystemExit("unknown argument: %r" % rest[0])
    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    by_table = Counter()
    by_column = Counter()
    by_name = Counter()
    scanner_column = Counter()
    scanner_name = Counter()
    excluded = Counter()
    seen = set()
    for table, ident, names in entries(path):
        if ident is None:
            raise SystemExit("entry without id in %s" % path)
        if table not in COLUMNS:
            raise SystemExit("unexpected table in the list: %s" % table)
        ident = str(ident)
        if ID_IS_BIGINT[table]:
            int(ident)  # raises on anything but an integer
        for name, cols in names.items():
            if name in exclude:
                excluded[(table, name)] += 1
                continue
            scanner_name[(table, name)] += 1
            for col in cols:
                if col not in COLUMNS[table]:
                    raise SystemExit("unexpected column for %s: %s" % (table, col))
                scanner_column[(table, col)] += 1
        kept = {name: cols for name, cols in names.items() if name not in exclude}
        if not kept:
            continue
        key = (table, ident)
        if key in seen:
            raise SystemExit("duplicate row in the list: %s %s" % key)
        seen.add(key)
        # every carrier column of the table, whatever the scanner named
        columns = ",".join(COLUMNS[table])
        writer.writerow([table, ident, columns])
        by_table[table] += 1
        for column in COLUMNS[table]:
            by_column[(table, column)] += 1
        for name in kept:
            by_name[(table, name)] += 1
    sys.stderr.write("scope from %s: %d row(s)\n" % (path, sum(by_table.values())))
    for table in sorted(by_table):
        sys.stderr.write("  %-28s %4d row(s)\n" % (table, by_table[table]))
    for (table, column), count in sorted(by_column.items()):
        sys.stderr.write("  %-28s %-12s %4d row(s)  (portees, toutes colonnes)\n" % (table, column, count))
    sys.stderr.write("  -- ce que la liste du scanner nomme (a comparer avec le check) --\n")
    for (table, column), count in sorted(scanner_column.items()):
        sys.stderr.write("  %-28s %-12s %4d row(s)\n" % (table, column, count))
    for (table, name), count in sorted(scanner_name.items()):
        sys.stderr.write("  key %-28s %-28s %4d row(s)\n" % (table, name, count))
    for (table, name), count in sorted(excluded.items()):
        sys.stderr.write("  excluded (control) %-24s %-28s %4d row(s)\n" % (table, name, count))


if __name__ == "__main__":
    main(sys.argv[1:])
