-- mask-by-fingerprint, step 3: session-local functions (schema pg_temp: gone with the session, nothing is left
-- in the database). Candidates are cut and hashed inside the server; a value never leaves it.
--
-- The four candidate patterns and the lookup are those of the read-only scanner of the coordinator
-- (roo-extensions .tmp/c41/nc-where.mjs, 29/12): same cut, SHA-256 of each candidate compared with the
-- fingerprint list. What that scanner cannot see, these functions cannot see either.
-- Ported as they stand:
--   - the first pattern cuts lower-case hex only (its body is not its look-arounds);
--   - the fourth pattern's \s is the scanner's engine's (JavaScript), a fixed set of characters written here
--     in full: the server's own \s is another set (no U+00A0, no U+FEFF). A bracket expression holds its
--     characters flat, so the same list stands in both of its classes:
--     \t \n \v \f \r, U+0020, \u00a0, \u1680, \u2000-\u200a, \u2028, \u2029, \u202f, \u205f, \u3000, \ufeff;
--   - the text of a jsonb column is the server's own (tool_calls::text), as the scanner reads it.
CREATE FUNCTION pg_temp.fp_values(t text) RETURNS TABLE(v text)
LANGUAGE sql STABLE AS $fn$
  SELECT m[1] FROM regexp_matches(t, '(?<![0-9a-fA-F])[0-9a-f]{32,128}(?![0-9a-fA-F])', 'g') AS m
  UNION
  SELECT m[1] FROM regexp_matches(t, '(?<![A-Za-z0-9_\-])[A-Za-z0-9_\-]{16,120}(?![A-Za-z0-9_\-])', 'g') AS m
  UNION
  SELECT m[1] FROM regexp_matches(t, 'eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}', 'g') AS m
  UNION
  SELECT m[1] FROM regexp_matches(
    t,
    '(?:bearer|token|api[_-]?key|apikey|secret|x-proxy-key)["''\t\n\v\f\r \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff:=]+([^\t\n\v\f\r \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff"''\\,;}]{8,200})',
    'gi') AS m
$fn$;

-- The name of a value: the last name given to its fingerprint in the list (the scanner's own rule when one
-- value has several names). NULL when the value is not in the list.
CREATE FUNCTION pg_temp.fp_name(v text) RETURNS text
LANGUAGE sql STABLE AS $fn$
  SELECT f.name FROM fp f
   WHERE f.h = encode(sha256(convert_to(v, 'UTF8')), 'hex') ORDER BY f.ord DESC LIMIT 1
$fn$;

-- Names of the fingerprinted values found in t (one per value). An empty array when t carries none.
CREATE FUNCTION pg_temp.fp_names(t text) RETURNS text[]
LANGUAGE sql STABLE AS $fn$
  SELECT coalesce(array_agg(n.nm ORDER BY n.nm), '{}'::text[])
  FROM (SELECT pg_temp.fp_name(c.v) AS nm FROM pg_temp.fp_values(t) c) n
  WHERE n.nm IS NOT NULL
$fn$;

-- Every occurrence of a fingerprinted value in t is replaced by <masqué:NAME>.
-- The list is applied again as long as one is found: two values glued together make a single candidate, so
-- the second one is invisible to the scanner as long as the first stands and shows once it is replaced.
-- The longest candidates go first, a value never hides in the remainder of another one.
CREATE FUNCTION pg_temp.fp_mask(t text) RETURNS text
LANGUAGE plpgsql AS $fn$
DECLARE
  v     text;
  nm    text;
  found int;
  round int := 0;
BEGIN
  IF t IS NULL THEN RETURN NULL; END IF;
  LOOP
    found := 0;
    FOR v, nm IN
      SELECT c.v, pg_temp.fp_name(c.v) FROM pg_temp.fp_values(t) c
       WHERE pg_temp.fp_name(c.v) IS NOT NULL ORDER BY length(c.v) DESC
    LOOP
      t := replace(t, v, '<masqué:' || nm || '>');
      found := found + 1;
    END LOOP;
    EXIT WHEN found = 0;
    round := round + 1;
    IF round > 100 THEN RAISE EXCEPTION 'the mask does not come to an end (%d rounds)', round; END IF;
  END LOOP;
  RETURN t;
END $fn$;

-- Same for a jsonb column. The masked text is parsed back inside the function: if it were not valid JSON,
-- the error carries no detail, so no piece of the text can reach a log or a terminal.
CREATE FUNCTION pg_temp.fp_mask_jsonb(j jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $fn$
BEGIN
  IF j IS NULL OR pg_temp.fp_names(j::text) = '{}' THEN RETURN j; END IF;
  RETURN pg_temp.fp_mask(j::text)::jsonb;
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'the masked tool_calls is not valid JSON (sqlstate %)', SQLSTATE;
END $fn$;

-- Number of occurrences, in t, of the fingerprinted values the scanner's forms see there (0 on a masked text).
CREATE FUNCTION pg_temp.fp_count(t text) RETURNS int
LANGUAGE plpgsql AS $fn$
DECLARE
  v text;
  n int := 0;
BEGIN
  IF t IS NULL THEN RETURN 0; END IF;
  FOR v IN SELECT c.v FROM pg_temp.fp_values(t) c WHERE pg_temp.fp_name(c.v) IS NOT NULL LOOP
    n := n + (length(t) - length(replace(t, v, ''))) / length(v);
  END LOOP;
  RETURN n;
END $fn$;
