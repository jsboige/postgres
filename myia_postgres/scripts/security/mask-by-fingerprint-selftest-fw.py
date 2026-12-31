"""Test differentiel du port SQL (fenetre glissante) contre la REFERENCE JS du porteur.

Ce que ce test prouve : sur des valeurs FAUSES et des textes factices, le port SQL de
mask-by-fingerprint-06-fw.sql produit EXACTEMENT le meme texte, le meme nombre d'occurrences et les memes
noms que mask-rows-lib.ref.mjs (la bibliotheque du porteur, copie de reference). Les deux lectures sont
independantes : le port est ecrit a partir de la description, la reference est executee telle quelle.

Il prouve aussi que le port ne masque RIEN quand la valeur n'est pas dans la liste (temoins negatifs).

Le test tourne sur un conteneur jetable PostgreSQL 18.7 (la meme image que la production) ; il ne touche
jamais la production. Les valeurs factices ne quittent jamais le conteneur.

usage: python -I mask-by-fingerprint-selftest-fw.py [--container NOM]
sortie: 0 si les deux lectures concordent sur tous les cas, 1 sinon (le detail est affiche).
"""
import csv
import hashlib
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))

VALUES = [
    ("VAL_A", "sk-TEST-0123456789abcdef0123456789abcdef"),          # 40
    ("VAL_B", "0123456789abcdef0123456789abcdef"),                    # 32 (hex)
    ("VAL_C", "AKIA-TEST-0000-1111-2222-333333333333"),               # 36
    ("VAL_D", "aaaaaaaaaaaaaaaa"),                                    # 16
    ("VAL_E", "sk-TEST-0123456789abcdef0123456789abcde"),            # 39 : prefixe de VAL_A
]


def cases():
    a, b, c, d, e = [v for _, v in VALUES]
    out = [
        ("valeur seule", a),
        ("valeur collee a un prefixe", "Bearer " + a),
        ("valeur dans une ligne .env", "OPENAI_API_KEY=" + a + "\nOTHER=1\n"),
        ("valeur dans un JSON", '{"cmd":"run","env":{"K":"' + b + '"}}'),
        ("deux valeurs collees", a + b),
        ("valeur dans un jeton plus long", "prefix_" + a + "_suffix"),
        ("valeur pres d un accent", "voici " + a + " éàü fin"),
        ("valeur entre tabulations", "\t" + c + "\t"),
        ("valeur de 16 caracteres", d),
        ("prefixe et version longue au meme endroit", e + "f"),
        ("texte sans valeur", "rien a signaler ici, du tout"),
        ("valeur repetee", a + " et " + a),
        ("jeton trop court", "court" + d),
        ("valeur a la fin du texte", "fin " + a),
        ("valeur seule sur une ligne", a),
    ]
    return [{"id": i + 1, "text": t, "label": lab} for i, (lab, t) in enumerate(out)]


def sha256(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def b64(text):
    import base64
    return base64.b64encode(text.encode("utf-8")).decode("ascii")


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def main(argv):
    container = "pg-jettable-fwselftest"
    if "--container" in argv:
        container = argv[argv.index("--container") + 1]
    work = tempfile.mkdtemp(prefix="fwsw-")
    cases_file = os.path.join(work, "cases.json")
    prints_file = os.path.join(work, "prints.txt")
    ref_file = os.path.join(work, "reference.json")
    with open(cases_file, "w", encoding="utf-8") as handle:
        json.dump(cases(), handle, ensure_ascii=False)
    with open(prints_file, "w", encoding="utf-8") as handle:
        for name, value in VALUES:
            handle.write("%s %d %s\n" % (name, len(value), sha256(value)))

    # 1. la reference JS
    node = run(["node", os.path.join(HERE, "mask-by-fingerprint-selftest-fw.mjs"),
                cases_file, prints_file, ref_file])
    if node.returncode != 0:
        print("la reference JS a echoue :\n%s" % node.stderr, file=sys.stderr)
        return 1
    reference = {row["id"]: row for row in json.load(open(ref_file, encoding="utf-8"))}

    # 2. le conteneur jetable
    started = run(["docker", "run", "-d", "--rm", "--name", container,
                   "-e", "POSTGRES_PASSWORD=throwaway-not-a-secret", "postgres:18-trixie"])
    if started.returncode != 0:
        print("conteneur jetable indisponible :\n%s" % started.stderr, file=sys.stderr)
        return 1
    try:
        for _ in range(45):
            if run(["docker", "exec", container, "pg_isready", "-U", "postgres", "-q"]).returncode == 0:
                break
            import time
            time.sleep(2)

        # 3. le port SQL, dans la session
        stream = []
        stream.append("CREATE TEMP TABLE fp(ord serial, name text NOT NULL, len int NOT NULL, h text NOT NULL);")
        stream.append("\\copy fp(name,len,h) FROM STDIN")
        for name, value in VALUES:
            stream.append("%s\t%d\t%s" % (name, len(value), sha256(value)))
        stream.append("\\.")
        stream.append("CREATE TEMP TABLE cases(id int PRIMARY KEY, t_b64 text NOT NULL);")
        stream.append("\\copy cases(id,t_b64) FROM STDIN WITH (FORMAT csv)")
        out = io_string()
        for row in cases():
            # the texts travel in base64: a text may hold a newline, a quote or a tab, and the transport
            # must not change it (measured 31/12: a raw COPY line lost the end of a text with a newline)
            out.write("%d,%s\n" % (row["id"], csv_quote(b64(row["text"]))))
        stream.append(out.getvalue().rstrip("\n"))
        stream.append("\\.")
        for part in ("mask-by-fingerprint-03-funcs.sql", "mask-by-fingerprint-06-fw.sql"):
            with open(os.path.join(HERE, part), encoding="utf-8") as handle:
                stream.append(handle.read().replace("\r\n", "\n"))
        stream.append("SELECT c.id, (SELECT n FROM pg_temp.fw_apply(convert_from(decode(c.t_b64, 'base64'), 'UTF8'))), "
                      "(SELECT (SELECT names FROM pg_temp.fw_apply(convert_from(decode(c.t_b64, 'base64'), 'UTF8')))::text), "
                      "encode(sha256(convert_to((SELECT masked FROM pg_temp.fw_apply(convert_from(decode(c.t_b64, 'base64'), 'UTF8'))), 'UTF8')), 'hex') "
                      "FROM cases c ORDER BY c.id;")
        sql = "\n".join(stream) + "\n"
        proc = run(["docker", "exec", "-i", container, "psql", "-U", "postgres", "-d", "postgres",
                    "-X", "-q", "-A", "-t", "-F", "|", "-v", "ON_ERROR_STOP=1"], input=sql)
        if proc.returncode != 0:
            print("le port SQL a echoue :\n%s" % proc.stderr, file=sys.stderr)
            return 1
        sql_rows = {}
        for line in proc.stdout.splitlines():
            parts = line.split("|")
            if len(parts) != 4:
                continue
            sql_rows[int(parts[0])] = {"n": int(parts[1]), "names": parts[2], "hash": parts[3]}
    finally:
        run(["docker", "stop", container])

    # 4. la comparaison
    bad = 0
    for row in cases():
        cid = row["id"]
        ref = reference.get(cid)
        got = sql_rows.get(cid)
        if ref is None or got is None:
            print("cas %d : lecture manquante" % cid)
            bad += 1
            continue
        ref_names = "{%s}" % ",".join(ref["names"])
        if ref["n"] != got["n"] or ref_names != got["names"] or sha256(ref["text"]) != got["hash"]:
            bad += 1
            print("cas %d (%s) : DIVERGENCE" % (cid, row["label"]))
            print("   reference : n=%d names=%s" % (ref["n"], ref_names))
            print("   port SQL  : n=%d names=%s" % (got["n"], got["names"]))
            print("   textes identiques : %s" % (sha256(ref["text"]) == got["hash"]))
    total = sum(r["n"] for r in reference.values())
    if bad:
        print("DIFFERENTIEL : %d cas divergent(s) sur %d" % (bad, len(cases())))
        return 1
    print("DIFFERENTIEL : %d cas concordants (%d occurrences masquees par la reference)" % (len(cases()), total))
    return 0


def io_string():
    import io
    return io.StringIO()


def csv_quote(text):
    return '"%s"' % text.replace('"', '""')


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
