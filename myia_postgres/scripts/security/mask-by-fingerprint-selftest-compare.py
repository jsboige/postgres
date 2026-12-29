"""Compare the SQL port with the JavaScript reference on the corpus of the differential test.

   mask-by-fingerprint-selftest-compare.py extract <work-dir>   cut the masked corpus out of the SQL output
   mask-by-fingerprint-selftest-compare.py compare <work-dir>   compare and report (exit 1 on a difference)

Prints labels and counts only (the values are fake, the labels are enough to read).
"""
import json
import sys
from pathlib import Path


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def sections(work):
    out = {}
    current = None
    # split on \n only: the corpus holds U+0085 and other separators that str.splitlines() would cut
    for line in (work / "synth-sql.out").read_bytes().decode("utf-8").split("\n"):
        if line.startswith("=="):
            current = line[2:]
            out[current] = []
        elif current is not None and line != "":
            out[current].append(line)
    return out


def extract(work):
    body = (work / "synth-sql.out").read_bytes().decode("utf-8").split("==masked\n", 1)[1].split("\n==left", 1)[0]
    (work / "synth-masked.json").write_text(body, encoding="utf-8", newline="\n")
    print("masked corpus extracted")


def compare(work):
    labels = read(work / "synth-labels.json")
    corpus = read(work / "synth-corpus.json")
    js = {x["i"]: x["names"] for x in read(work / "synth-js-names.json")}
    after = {x["i"]: x["names"] for x in read(work / "synth-js-after.json")}
    parts = sections(work)
    sql_names = {}
    sql_counts = {}
    for line in parts["names"]:
        i, names = line.split("\t")
        sql_names[int(i)] = sorted(n for n in names.split(",") if n)
    for line in parts["counts"]:
        i, n = line.split("\t")
        sql_counts[int(i)] = int(n)
    masked = {x["i"]: x["t"] for x in json.loads(parts["masked"][0])}
    markers_before = {i: t.count("<masqué:") for i, t in enumerate(corpus)}
    markers_after = {int(a): int(b) for a, b in (line.split("\t") for line in parts["markers_per_string"])}
    left = int(parts["left"][0])

    fail = 0
    named = blind = 0
    for i, label in enumerate(labels):
        random_case = label.startswith("rnd_")
        # a mask can uncover a glued value (the scanner is blind to it before): markers may exceed the count
        ok = (js[i] == sql_names[i] and after[i] == []
              and markers_after[i] >= markers_before[i] + (sql_counts[i] if js[i] else 0))
        named += 1 if js[i] else 0
        blind += 0 if js[i] else 1
        if not ok:
            fail += 1
            print("%-26s %-3d %-24s %-24s %-4d %-4d %s" % (
                label, i, ",".join(js[i]) or "-", ",".join(sql_names[i]) or "-", sql_counts[i], markers_after[i],
                "DIFF names_js=%s names_sql=%s after=%s markers=%d/%d"
                % (js[i], sql_names[i], after[i], markers_before[i], markers_after[i])))
        elif not random_case:
            print("%-26s %-3d %-24s %-24s %-4d %-4d %s" % (
                label, i, ",".join(js[i]) or "-", ",".join(sql_names[i]) or "-", sql_counts[i], markers_after[i],
                "" if js[i] else "(blind: the value stays, the scanner cannot see it)"))
    print("strings %d (hand-written %d, random %d): %d with a name, %d blind, %d differing (names or mask or leftovers)"
          % (len(labels), len(labels) - 3000, 3000, named, blind, fail))
    print("rows still carrying a value by the SQL functions after the mask: %d" % left)
    print("strings still carrying a value by the JavaScript regexes after the mask: %d"
          % sum(1 for i in after if after[i]))
    print("jsonb: %s" % " | ".join(parts["jsonb_null"]))
    sys.exit(1 if fail or left or any(after[i] for i in after) else 0)


if __name__ == "__main__":
    mode = sys.argv[1]
    work = Path(sys.argv[2]).resolve()
    if mode == "extract":
        extract(work)
    else:
        compare(work)
