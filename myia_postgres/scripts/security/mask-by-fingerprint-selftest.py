"""Corpus of the differential test between the scanner's regexes (JavaScript) and the SQL port.

Fake values only, generated here: no stored value is read or written.
Writes in the work directory: synth-corpus.json, synth-labels.json, fp-test.txt, synth.csv, synth-values.txt
"""
import csv
import hashlib
import json
import random
import secrets
import string
import sys
from pathlib import Path

here = Path(sys.argv[0]).resolve().parent
work = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else here
rnd = secrets.SystemRandom()
alpha = string.ascii_letters + string.digits + "-_"


def tok(n):
    return "".join(rnd.choice(alpha) for _ in range(n))


V = {
    "hex32": secrets.token_hex(16),
    "hex40": secrets.token_hex(20),
    "hex64": secrets.token_hex(32),
    "upper64": secrets.token_hex(32).upper(),
    "tok43": tok(43),
    "tok32": tok(32),
    "jwt": "eyJ" + tok(17) + "." + tok(20) + "." + tok(20),
    # values only the fourth pattern (key word + separator) can see: non-token characters, non-hex, not a JWT
    "b64": "Zm9vK2Jhci9iYXo9PQ" + tok(4) + "==",
    "utf8": "cléééééééééééééé",
    "dotted": "aaaa.bbbb.cccc.dddd.eeee",
    "t121": tok(121),
    "long260": tok(260),
}
FP = [
    ("T_HEX32", V["hex32"]),
    ("T_HEX40", V["hex40"]),
    ("T_HEX64", V["hex64"]),
    ("T_HEX64_ALIAS", V["hex64"]),
    ("T_TOK43", V["tok43"]),
    ("T_TOK32", V["tok32"]),
    ("T_JWT", V["jwt"]),
    ("T_UPPER64", V["upper64"]),
    ("T_B64", V["b64"]),
    ("T_UTF8", V["utf8"]),
    ("T_DOTTED", V["dotted"]),
    ("T_121", V["t121"]),
    ("T_LONG260", V["long260"]),
]

C = []


def add(label, text):
    C.append((label, text))


add("gh_token_env", "GH_TOKEN=%s" % V["tok43"])
add("bearer_jwt", "Authorization: Bearer %s" % V["jwt"])
add("proxy_header", "X-Proxy-Key: %s" % V["hex64"])
add("json_api_key", '{"api_key": "%s", "x": 1}' % V["hex32"])
add("json_api_key_compact", '{"api_key":"%s","x":1}' % V["hex32"])
add("query_amp", "?token=%s&scope=read" % V["tok43"])
add("cookie_semicolon", "secret=%s; Path=/" % V["hex40"])
add("bare_hex", "value %s end" % V["hex64"])
add("hyphen_wrapped", "prefix-%s-suffix" % V["tok43"])
add("adjacent_hex", V["hex32"] + V["hex32"])
add("bearer_newline", "Bearer\n%s\n" % V["jwt"])
add("token_quote", 'token:%s]"quoted"' % V["tok32"])
add("secret_single_quote", "secret:'%s'" % V["hex64"])
add("xproxy_comma", "x-proxy-key=%s, other=1" % V["hex32"])
add("api_key_spaces", "API_KEY = %s" % V["hex32"])
add("apikey_noseparator", "apikey%s" % V["hex32"])
add("jwt_in_token", "abc_%s_def" % V["jwt"])
add("nonascii_ctx", "clé secrète : %s" % V["hex64"])
add("nbsp_after", "token = %s\u00a0fin" % V["hex32"])
add("upper_keyword", "BEARER %s" % V["jwt"])
add("titlecase_keyword", "Token:%s" % V["tok43"])
add("long_group", "secret: " + "a" * 250)
add("hex130", V["hex64"] + V["hex64"] + "ab")
add("jwt_trailing_dot", V["jwt"] + ".")
add("empty", "")
add("plain", "Nothing to see here, just a sentence about tokens and secrets.")
add("upperhex_bare", "upper %s end" % V["upper64"])
add("upperhex_in_token", "pre_%s_post" % V["upper64"])
add("alias_last_name", "alias %s here" % V["hex64"])
add("two_values", "%s and %s" % (V["tok43"], V["jwt"]))
add("value_twice", "%s … %s" % (V["hex32"], V["hex32"]))
add("tok_in_json", '{"token": "%s"}' % V["tok43"])
add("jsonb_pg_form", '{"name": "run", "arguments": {"cmd": "export LOCAL_API_KEY=%s"}}' % V["tok32"])
add("keyword_in_value", "Bearer sk-%s" % V["tok43"])
add("crlf", "token: %s\r\nnext" % V["hex32"])
add("tab_sep", "token\t%s" % V["hex32"])
add("equals_quote", 'token="%s"' % V["hex32"])
add("secret_brace", "secret: {%s}" % V["hex32"])
add("pg_url", "postgres://user:%s@host:5432/db" % V["hex32"])
add("jwt_in_quotes_comma", '{"a": "%s", "b": 2}' % V["jwt"])
add("secret_in_backslash", "secret: %s\\n" % V["tok32"])
add("token_then_semicolon", "token %s; expires=1" % V["tok43"])
add("marker_after_mask", "value <masqué:T_HEX32> end")
add("multiline_yaml", "env:\n  LOCAL_API_KEY: %s\n  OTHER: x\n" % V["tok32"])
add("hex40_upper_ctx", "id %s id" % V["hex40"])
add("digits_then_hex", "12345678%s" % V["hex32"])

# fourth pattern alone: non-token characters, reachable by no other pattern
add("r4_b64_token", "token: %s end" % V["b64"])
add("r4_b64_json", '"password": "%s"' % V["b64"])
add("r4_b64_xproxy", "x-proxy-key=%s;" % V["b64"])
add("r4_utf8", "secret: %s end" % V["utf8"])
add("r4_dotted", "token: %s end" % V["dotted"])
add("r4_t121", "token: %s end" % V["t121"])
add("r4_long260", "token: %s end" % V["long260"])
add("r4_b64_comma_inside", "token: %s, %s" % (V["b64"], V["b64"]))
add("r4_b64_twice", "token: %s token: %s" % (V["b64"], V["utf8"]))
add("r4_b64_nbsp", "token:%s\u00a0fin" % V["b64"])
add("r4_b64_emspace", "token:%s\u2003fin" % V["b64"])
add("r4_b64_idespace", "token:%s\u3000fin" % V["b64"])
add("r4_b64_bom", "token:%s\ufefffin" % V["b64"])
add("r4_b64_nel", "token:%s\u0085fin" % V["b64"])
add("r4_b64_zwsp", "token:%s\u200bfin" % V["b64"])
add("r4_b64_backtick", "token:`%s`" % V["b64"])

# glued values: one candidate while both stand, the second one visible once the first is replaced
add("glued_hex_tok", V["hex32"] + V["tok43"])
add("glued_three", V["hex40"] + V["tok32"] + V["hex64"])
add("glued_prefix_tok", "x" + V["tok43"] + V["tok32"])
add("glued_jwt_tok", V["jwt"] + V["tok43"])

# random strings: engine differences the hand-written cases would not think of
R = random.Random(5917)
keywords = ["bearer", "Bearer", "BEARER", "token", "Token", "TOKEN", "api_key", "api-key", "apikey",
            "API_KEY", "secret", "Secret", "x-proxy-key", "X-Proxy-Key", "wrongkey", "tokens", "secretary"]
seps = [": ", "=", '="', "=", ":", " := ", "\n", "\t", ' "', "': ", ":\u00a0", "=", ": ", ": ", "=", '" = "']
noise = ["export", "env", "user", "postgres", "http://host:5432/x", ",", ";", "}", "]", ")", "\\", "'", " ",
         "\n", "\t", "a", "id", "12345678", "--", "_", "…", "é", "{", '{"k": "', '"}', "fin", "next", "\r\n"]
vals = [V["hex32"], V["hex40"], V["hex64"], V["upper64"], V["tok43"], V["tok32"], V["jwt"], V["b64"],
        V["utf8"], V["dotted"], V["t121"]]


def mutate(v):
    kind = R.randrange(8)
    if kind == 0:
        return v
    if kind == 1:
        return v[:-1]
    if kind == 2:
        return v + "x"
    if kind == 3:
        return "x" + v
    if kind == 4:
        return v.upper()
    if kind == 5:
        return v[:len(v) // 2]
    if kind == 6:
        return v + "="
    return "_" + v + "_"


for n in range(3000):
    parts = []
    for _ in range(R.randrange(1, 7)):
        pick = R.randrange(10)
        if pick < 3:
            parts.append(R.choice(keywords))
        elif pick < 5:
            parts.append(R.choice(seps))
        elif pick < 8:
            parts.append(mutate(R.choice(vals)))
        else:
            parts.append(R.choice(noise))
    add("rnd_%04d" % n, "".join(parts))

(work / "synth-corpus.json").write_text(json.dumps([t for _, t in C], ensure_ascii=False), encoding="utf-8", newline="\n")
(work / "synth-labels.json").write_text(json.dumps([l for l, _ in C], ensure_ascii=False), encoding="utf-8", newline="\n")
(work / "fp-test.txt").write_text(
    "".join("%s\t%s\n" % (name, hashlib.sha256(value.encode("utf-8")).hexdigest()) for name, value in FP),
    encoding="utf-8", newline="\n")
with open(work / "synth.csv", "w", encoding="utf-8", newline="") as handle:
    writer = csv.writer(handle, delimiter=",", quotechar='"', quoting=csv.QUOTE_ALL, lineterminator="\n")
    for i, (_, text) in enumerate(C):
        writer.writerow([i, text])
with open(work / "synth-values.txt", "w", encoding="utf-8", newline="\n") as handle:
    for name, value in FP:
        handle.write("%s\t%s\n" % (name, value))
print("corpus %d string(s) (%d hand-written, 3000 random), %d fingerprint line(s), %d distinct fake value(s)"
      % (len(C), len(C) - 3000, len(FP), len(set(V.values()))))
