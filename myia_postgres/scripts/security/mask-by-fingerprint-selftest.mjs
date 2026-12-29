// Reference side of the differential test: the scanner's own regexes, loop and hashing, on files
// (never on a database). The values are the fake ones of mask-by-fingerprint-selftest.py.
//   node mask-by-fingerprint-selftest.mjs names <corpus.json> <fp.txt> <out.json>   corpus = array of strings or of {i, t}
import * as fs from 'fs';
import { createHash } from 'crypto';
const [, , mode, corpusPath, fpPath, outPath] = process.argv;
const RX = [
  /(?<![0-9a-fA-F])[0-9a-f]{32,128}(?![0-9a-fA-F])/g,
  /(?<![A-Za-z0-9_\-])[A-Za-z0-9_\-]{16,120}(?![A-Za-z0-9_\-])/g,
  /eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}/g,
  /(?:bearer|token|api[_-]?key|apikey|secret|x-proxy-key)["'\s:=]+([^\s"'\\,;}]{8,200})/gi,
];
const H = Object.fromEntries(
  fs.readFileSync(fpPath, 'utf8').trim().split(/\r?\n/).map((l) => l.trim().split(/\s+/)).map(([n, h]) => [h, n]));
const seen = new Map();
const scan = (t) => {
  const o = new Set();
  for (const r of RX) for (const m of t.matchAll(r)) {
    const v = m[1] ?? m[0];
    let h = seen.get(v);
    if (h === undefined) {
      h = H[createHash('sha256').update(v).digest('hex')] ?? null;
      if (seen.size < 3e6) seen.set(v, h);
    }
    if (h) o.add(h);
  }
  return [...o].sort();
};
const raw = JSON.parse(fs.readFileSync(corpusPath, 'utf8'));
const items = raw.length && typeof raw[0] === 'object' ? raw : raw.map((t, i) => ({ i, t }));
const out = items.map((x) => ({ i: x.i, names: x.t == null ? [] : scan(x.t) }));
fs.writeFileSync(outPath, JSON.stringify(out));
console.log('js %s: %d string(s), %d with a name, %d candidate(s) hashed', mode, out.length, out.filter((x) => x.names.length).length, seen.size);
