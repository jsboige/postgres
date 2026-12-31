-- mask-by-fingerprint, step 6: the WINDOW port (the coordinator's masker, 31/12).
--
-- The reference (roo-extensions .tmp/c51/qd/mask-rows-lib.mjs, myia-ai-01:roo-extensions, 31/12):
--   text.replace(/[^\s"'\\,;<>{}()|`]{12,}/g, tok => { ... })
-- then, inside each token, a sliding window of the EXACT length of every fingerprinted value, compared
-- by SHA-256; at a position the longest match wins; the value becomes <masqué:NAME>; the walk jumps over
-- the matched length (a value glued to another one is masked only once, like the reference).
--
-- Ported here so that the comparison happens INSIDE the server: the value never leaves it, and the
-- fingerprint list (names, lengths, SHA-256) is the only thing that crosses the wire.
--
-- JS \s is a fixed set of characters, written here in full with chr(): tab, LF, VT, FF, CR, space,
-- U+00A0, U+1680, U+2000-U+200A, U+2028, U+2029, U+202F, U+205F, U+3000, U+FEFF. The port also cuts:
-- " ' \ , ; < > { } ( ) |
--
-- Limits, said as they are:
--   - the window is measured in CHARACTERS here and in UTF-16 units in the reference: identical for the
--     ASCII values this list holds; a value carrying a character outside the Basic Multilingual Plane
--     would be measured differently by the two (not in this list);
--   - the reference counts a value of a given length only where the whole value sits inside ONE token:
--     a value holding one of the cut characters would be split by the tokeniser (not in this list);
--   - the marker <masqué:NAME> is what the reference writes; the names come from the list, the last
--     name given to a fingerprint winning (the reference's own rule).
CREATE FUNCTION pg_temp.fw_token_re() RETURNS text
LANGUAGE sql IMMUTABLE AS $fn$
  SELECT '[^' || chr(9) || chr(10) || chr(11) || chr(12) || chr(13) || chr(32)
         || chr(160) || chr(5760) || chr(8192) || '-' || chr(8202)
         || chr(8232) || chr(8233) || chr(8239) || chr(8287) || chr(12288) || chr(65279)
         || '"' || chr(39) || chr(92) || chr(92)
         || ',' || ';' || '<' || '>' || '{' || '}' || '(' || ')' || '|'
         || ']{12,}'
$fn$;

-- The text cut into its parts: [before, token, between, token, ..., after]. A token is at an EVEN index
-- (regexp_split_to_array returns the captured groups as well).
-- NOT USED by fw_apply (measured on a throwaway, 31/12: with a capture group, regexp_split_to_array did
-- NOT return the captured text -- the array came back {"",""} for a full match, so the tokens were lost).
-- fw_apply splits without a capture group (the separators) and takes the tokens from regexp_matches.
CREATE FUNCTION pg_temp.fw_split_arr(t text) RETURNS text[]
LANGUAGE sql STABLE AS $fn$
  SELECT CASE WHEN t IS NULL THEN ARRAY[]::text[]
              ELSE regexp_split_to_array(t, pg_temp.fw_token_re())
         END
$fn$;

-- Every match of a fingerprinted value inside one token: position, length, name.
-- The positions are enumerated per length; the hash is computed inside the server.
CREATE FUNCTION pg_temp.fw_hits(tok text) RETURNS TABLE(i int, len int, name text)
LANGUAGE sql STABLE AS $fn$
  SELECT w.i, L.len, f.name
    FROM (SELECT DISTINCT len FROM fp) L
    CROSS JOIN LATERAL generate_series(1, length(tok) - L.len + 1) AS w(i)
    JOIN fp f ON f.len = L.len
               AND f.h = encode(sha256(convert_to(substr(tok, w.i, L.len), 'UTF8')), 'hex')
   WHERE length(tok) >= L.len
   ORDER BY w.i, L.len DESC, f.ord DESC
$fn$;

-- The masked text, the number of occurrences, the names found.
CREATE FUNCTION pg_temp.fw_apply(t text) RETURNS TABLE(masked text, n int, names text[])
LANGUAGE plpgsql STABLE AS $fn$
DECLARE
  re       text;
  seps     text[];
  k        int;
  tok      text;
  cur      int;
  hit      record;
  outp     text := '';
  cnt      int := 0;
  nms      text[] := '{}';
  tokrec   record;
BEGIN
  IF t IS NULL THEN RETURN QUERY SELECT NULL::text, 0, '{}'::text[]; RETURN; END IF;
  re := pg_temp.fw_token_re();
  -- the separators (no capture group: the pieces between the tokens) and the tokens themselves, in order
  seps := regexp_split_to_array(t, re);
  k := 0;
  FOR tokrec IN SELECT (regexp_matches(t, re, 'g'))[1] AS tok LOOP
    k := k + 1;
    tok := tokrec.tok;
    outp := outp || coalesce(seps[k], '');        -- the separator that precedes the token
    cur := 1;
    FOR hit IN SELECT * FROM pg_temp.fw_hits(tok) LOOP
      IF hit.i >= cur THEN
        outp := outp || substr(tok, cur, hit.i - cur) || '<masqué:' || hit.name || '>';
        cur := hit.i + hit.len;
        cnt := cnt + 1;
        nms := nms || hit.name;
      END IF;
    END LOOP;
    outp := outp || substr(tok, cur);
  END LOOP;
  outp := outp || coalesce(seps[array_length(seps, 1)], '');   -- the last separator
  -- the reference returns the names as an object (its keys are distinct); here too
  nms := ARRAY(SELECT DISTINCT x FROM unnest(nms) AS u(x) ORDER BY 1);
  RETURN QUERY SELECT outp, cnt, nms;
END $fn$;

-- The distinct names found.
CREATE FUNCTION pg_temp.fw_names(t text) RETURNS text[]
LANGUAGE sql STABLE AS $fn$
  SELECT coalesce(array_agg(DISTINCT u.nm ORDER BY u.nm), '{}'::text[])
    FROM unnest((SELECT names FROM pg_temp.fw_apply(t))) AS u(nm)
   WHERE u.nm IS NOT NULL
$fn$;

-- The number of occurrences.
CREATE FUNCTION pg_temp.fw_count(t text) RETURNS int
LANGUAGE sql STABLE AS $fn$
  SELECT (SELECT n FROM pg_temp.fw_apply(t))
$fn$;

-- The masked text.
CREATE FUNCTION pg_temp.fw_mask(t text) RETURNS text
LANGUAGE sql STABLE AS $fn$
  SELECT (SELECT masked FROM pg_temp.fw_apply(t))
$fn$;

-- Same for a jsonb column: the masked text is parsed back inside; if it were not valid JSON, the error
-- carries no detail, so no piece of the text can reach a log or a terminal.
CREATE FUNCTION pg_temp.fw_mask_jsonb(j jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $fn$
BEGIN
  IF j IS NULL THEN RETURN NULL; END IF;
  IF pg_temp.fw_names(j::text) = '{}' THEN RETURN j; END IF;
  RETURN pg_temp.fw_mask(j::text)::jsonb;
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'the masked jsonb is not valid JSON (sqlstate %)', SQLSTATE;
END $fn$;

-- A payload of the scope, read as text. A payload that is not UTF-8 aborts the transaction with a fixed
-- message (no detail, no byte): it is NOT silently skipped.
CREATE FUNCTION pg_temp.fw_text_bytea(b bytea) RETURNS text
LANGUAGE plpgsql STABLE AS $fn$
BEGIN
  RETURN convert_from(b, 'UTF8');
EXCEPTION WHEN others THEN
  RAISE EXCEPTION 'a payload of the scope is not UTF-8 text (sqlstate %)', SQLSTATE;
END $fn$;
