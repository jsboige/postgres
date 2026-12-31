// Masque par EMPREINTE : aucune valeur ici ni dans le fichier d'empreintes (NOM longueur sha256).
// maskText(texte) -> { text, n, names }. Chaque valeur trouvee devient <masqué:NOM>.
//
// COPIE DE REFERENCE (31/12/2026) : roo-extensions .tmp/c51/qd/mask-rows-lib.mjs, ecrit par
// myia-ai-01:roo-extensions pour #5917. Copie ici pour que le test differentiel du port SQL
// (mask-by-fingerprint-selftest-fw.py) tourne contre cette reference, hors de tout autre depot.
// Elle n'est PAS modifiee : c'est la reference.
import * as fs from 'fs'; import { createHash } from 'crypto';
export function loadPrints(file) {
  const by = new Map(); // longueur -> Map(sha256 -> nom)
  for (const l of fs.readFileSync(file, 'utf8').trim().split('\n')) { const [name, len, h] = l.trim().split(/\s+/); if (!by.has(+len)) by.set(+len, new Map()); by.get(+len).set(h, name); }
  return by;
}
export function maskText(t, by) {
  // jetons larges, puis fenetre glissante : une cle collee a un prefixe (Bearer-, KEY=) est trouvee quand meme
  let n = 0; const names = {}; const lens = [...by.keys()].sort((a, b) => b - a);
  const text = t.replace(/[^\s"'\\,;<>{}()|`]{12,}/g, (tok) => {
    let out = ''; let i = 0;
    while (i < tok.length) {
      let hit = null;
      for (const L of lens) { if (i + L > tok.length) continue; const nm = by.get(L).get(createHash('sha256').update(tok.slice(i, i + L)).digest('hex')); if (nm) { hit = [L, nm]; break; } }
      if (hit) { out += `<masqué:${hit[1]}>`; n++; names[hit[1]] = (names[hit[1]] || 0) + 1; i += hit[0]; } else { out += tok[i]; i++; }
    }
    return out;
  });
  return { text, n, names };
}
