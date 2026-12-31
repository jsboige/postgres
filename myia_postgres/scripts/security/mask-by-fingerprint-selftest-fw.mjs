// Test differentiel, cote JS : la REFERENCE (mask-rows-lib.ref.mjs, copie de la bibliotheque du porteur)
// appliquee aux cas factices. Ecrit reference.json : { id, text, n, names }.
//
// usage: node mask-by-fingerprint-selftest-fw.mjs <cases.json> <prints.txt> <reference.json>
import * as fs from 'fs';
import { loadPrints, maskText } from './mask-rows-lib.ref.mjs';

const [casesFile, printsFile, outFile] = process.argv.slice(2);
if (!casesFile || !printsFile || !outFile) { console.error('usage: node selftest-fw.mjs cases.json prints.txt reference.json'); process.exit(1); }
const by = loadPrints(printsFile);
const cases = JSON.parse(fs.readFileSync(casesFile, 'utf8'));
const out = cases.map((c) => {
  const m = maskText(c.text, by);
  return { id: c.id, text: m.text, n: m.n, names: Object.keys(m.names).sort() };
});
fs.writeFileSync(outFile, JSON.stringify(out, null, 1));
console.error(`reference: ${out.length} cas, ${out.reduce((a, b) => a + b.n, 0)} occurrence(s) au total`);
