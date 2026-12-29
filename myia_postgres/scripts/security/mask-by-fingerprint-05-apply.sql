-- mask-by-fingerprint, step 5: the apply. ONE transaction, UPDATE only, on the scope's rows.
-- Guards (each raises: the exception aborts the transaction, psql stops, nothing is changed):
--   1. every row of the scope still exists;
--   2. the recount made in this transaction equals the announced numbers (temp table expect);
--   3. each UPDATE touches exactly its recounted number of rows;
--   4. afterwards the scanner's forms find no value left in the scope.
-- The list is masked only where a fingerprinted value stands: a column without one is returned unchanged
-- (content by its CASE, tool_calls by fp_mask_jsonb). tool_calls is jsonb: if the masked text were not valid
-- JSON, the exception would abort the whole transaction.
BEGIN;
SET LOCAL statement_timeout = '300s';
SET LOCAL lock_timeout = '5s';
DO $body$
DECLARE
  e         record;
  absent    int;
  n_m       int;
  n_r       int;
  n_d       int;
  u         int;
  left_rows int;
BEGIN
  SELECT * INTO e FROM expect;
  SELECT count(*) INTO absent FROM scope s
   WHERE (s.table_name = 'messages' AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.id = s.row_id::bigint))
      OR (s.table_name = 'roosync_messages' AND NOT EXISTS (SELECT 1 FROM roosync_messages m WHERE m.id = s.row_id))
      OR (s.table_name = 'roosync_dashboard_messages' AND NOT EXISTS (SELECT 1 FROM roosync_dashboard_messages m WHERE m.id = s.row_id::bigint));
  IF absent <> 0 THEN RAISE EXCEPTION 'guard 1: % row(s) of the scope no longer exist', absent; END IF;

  SELECT count(*) INTO n_m FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
   WHERE pg_temp.fp_names(m.content) <> '{}' OR pg_temp.fp_names(m.tool_calls::text) <> '{}';
  SELECT count(*) INTO n_r FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
   WHERE pg_temp.fp_names(m.body) <> '{}';
  SELECT count(*) INTO n_d FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
   WHERE pg_temp.fp_names(m.content) <> '{}';
  RAISE NOTICE 'recount in transaction: messages %, roosync_messages %, roosync_dashboard_messages %', n_m, n_r, n_d;
  IF n_m IS DISTINCT FROM e.m OR n_r IS DISTINCT FROM e.r OR n_d IS DISTINCT FROM e.d THEN
    RAISE EXCEPTION 'guard 2: announced (%, %, %), read (%, %, %) - nothing changed', e.m, e.r, e.d, n_m, n_r, n_d;
  END IF;

  UPDATE messages m
     SET content    = CASE WHEN pg_temp.fp_names(m.content) <> '{}' THEN pg_temp.fp_mask(m.content) ELSE m.content END,
         tool_calls = pg_temp.fp_mask_jsonb(m.tool_calls)
   WHERE m.id IN (SELECT s.row_id::bigint FROM scope s WHERE s.table_name = 'messages')
     AND (pg_temp.fp_names(m.content) <> '{}' OR pg_temp.fp_names(m.tool_calls::text) <> '{}');
  GET DIAGNOSTICS u = ROW_COUNT;
  IF u <> n_m THEN RAISE EXCEPTION 'guard 3: messages updated % row(s) of %', u, n_m; END IF;

  UPDATE roosync_messages m
     SET body = pg_temp.fp_mask(m.body)
   WHERE m.id IN (SELECT s.row_id FROM scope s WHERE s.table_name = 'roosync_messages')
     AND pg_temp.fp_names(m.body) <> '{}';
  GET DIAGNOSTICS u = ROW_COUNT;
  IF u <> n_r THEN RAISE EXCEPTION 'guard 3: roosync_messages updated % row(s) of %', u, n_r; END IF;

  UPDATE roosync_dashboard_messages m
     SET content = pg_temp.fp_mask(m.content)
   WHERE m.id IN (SELECT s.row_id::bigint FROM scope s WHERE s.table_name = 'roosync_dashboard_messages')
     AND pg_temp.fp_names(m.content) <> '{}';
  GET DIAGNOSTICS u = ROW_COUNT;
  IF u <> n_d THEN RAISE EXCEPTION 'guard 3: roosync_dashboard_messages updated % row(s) of %', u, n_d; END IF;

  SELECT count(*) INTO left_rows FROM (
    SELECT 1 FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
     WHERE pg_temp.fp_names(m.content) <> '{}' OR pg_temp.fp_names(m.tool_calls::text) <> '{}'
    UNION ALL
    SELECT 1 FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
     WHERE pg_temp.fp_names(m.body) <> '{}'
    UNION ALL
    SELECT 1 FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
     WHERE pg_temp.fp_names(m.content) <> '{}'
  ) l;
  IF left_rows <> 0 THEN RAISE EXCEPTION 'guard 4: % row(s) still carry a value by the scanner''s forms', left_rows; END IF;
  RAISE NOTICE 'masked: messages % row(s), roosync_messages % row(s), roosync_dashboard_messages % row(s)', n_m, n_r, n_d;
END $body$;
COMMIT;
