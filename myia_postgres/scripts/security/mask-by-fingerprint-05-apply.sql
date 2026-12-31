-- mask-by-fingerprint, step 5: the apply. ONE transaction, UPDATE only, on the scope's rows.
-- Guards (each raises: the exception aborts the transaction, psql stops, nothing is changed):
--   1. every row of the scope still exists (four tables);
--   2. the recount made in this transaction equals the announced numbers (temp table expect);
--   3. each UPDATE touches exactly its recounted number of rows;
--   4. afterwards the WINDOW reader finds no value left in the scope;
--   4b. and the FORMS reader (the independent one of 29/12) finds none either;
--   5. the attachments of the scope keep their conventions: size = octet_length(payload),
--      sha256 = sha256(payload) in lower hex;
--   6. the references that carry the size of a masked attachment carry the NEW size.
--
-- Only UPDATE statements: no row is deleted, no column is emptied, no row is inserted.
BEGIN;
SET LOCAL statement_timeout = '600s';
SET LOCAL lock_timeout = '5s';
DO $body$
DECLARE
  ex         record;
  absent     int;
  n_m        int;
  n_r        int;
  n_d        int;
  n_a        int;
  u          int;
  left_rows  int;
  left_forms int;
  meta_bad   int;
  stale_refs int;
BEGIN
  SELECT * INTO ex FROM expect;
  SELECT count(*) INTO absent FROM scope s
   WHERE (s.table_name = 'messages' AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.id = s.row_id::bigint))
      OR (s.table_name = 'roosync_messages' AND NOT EXISTS (SELECT 1 FROM roosync_messages m WHERE m.id = s.row_id))
      OR (s.table_name = 'roosync_dashboard_messages' AND NOT EXISTS (SELECT 1 FROM roosync_dashboard_messages m WHERE m.id = s.row_id::bigint))
      OR (s.table_name = 'roosync_attachments' AND NOT EXISTS (SELECT 1 FROM roosync_attachments m WHERE m.id = s.row_id));
  IF absent <> 0 THEN RAISE EXCEPTION 'guard 1: % row(s) of the scope no longer exist', absent; END IF;

  SELECT count(*) INTO n_m FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
   WHERE pg_temp.fw_names(m.content) <> '{}' OR pg_temp.fw_names(m.tool_calls::text) <> '{}';
  SELECT count(*) INTO n_r FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
   WHERE pg_temp.fw_names(m.body) <> '{}' OR pg_temp.fw_names(m.options::text) <> '{}';
  SELECT count(*) INTO n_d FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
   WHERE pg_temp.fw_names(m.content) <> '{}';
  SELECT count(*) INTO n_a FROM scope s JOIN roosync_attachments m ON s.table_name = 'roosync_attachments' AND m.id = s.row_id
   WHERE pg_temp.fw_names(pg_temp.fw_text_bytea(m.payload)) <> '{}';
  RAISE NOTICE 'recount in transaction: messages %, roosync_messages %, roosync_dashboard_messages %, roosync_attachments %', n_m, n_r, n_d, n_a;
  IF n_m IS DISTINCT FROM ex.m OR n_r IS DISTINCT FROM ex.r OR n_d IS DISTINCT FROM ex.d OR n_a IS DISTINCT FROM ex.a THEN
    RAISE EXCEPTION 'guard 2: announced (%, %, %, %), read (%, %, %, %) - nothing changed', ex.m, ex.r, ex.d, ex.a, n_m, n_r, n_d, n_a;
  END IF;

  UPDATE messages m
     SET content    = CASE WHEN pg_temp.fw_names(m.content) <> '{}' THEN pg_temp.fw_mask(m.content) ELSE m.content END,
         tool_calls = pg_temp.fw_mask_jsonb(m.tool_calls)
   WHERE m.id IN (SELECT s.row_id::bigint FROM scope s WHERE s.table_name = 'messages')
     AND (pg_temp.fw_names(m.content) <> '{}' OR pg_temp.fw_names(m.tool_calls::text) <> '{}');
  GET DIAGNOSTICS u = ROW_COUNT;
  IF u <> n_m THEN RAISE EXCEPTION 'guard 3: messages updated % row(s) of %', u, n_m; END IF;

  UPDATE roosync_messages m
     SET body    = CASE WHEN pg_temp.fw_names(m.body) <> '{}' THEN pg_temp.fw_mask(m.body) ELSE m.body END,
         options = pg_temp.fw_mask_jsonb(m.options)
   WHERE m.id IN (SELECT s.row_id FROM scope s WHERE s.table_name = 'roosync_messages')
     AND (pg_temp.fw_names(m.body) <> '{}' OR pg_temp.fw_names(m.options::text) <> '{}');
  GET DIAGNOSTICS u = ROW_COUNT;
  IF u <> n_r THEN RAISE EXCEPTION 'guard 3: roosync_messages updated % row(s) of %', u, n_r; END IF;

  UPDATE roosync_dashboard_messages m
     SET content = CASE WHEN pg_temp.fw_names(m.content) <> '{}' THEN pg_temp.fw_mask(m.content) ELSE m.content END
   WHERE m.id IN (SELECT s.row_id::bigint FROM scope s WHERE s.table_name = 'roosync_dashboard_messages')
     AND pg_temp.fw_names(m.content) <> '{}';
  GET DIAGNOSTICS u = ROW_COUNT;
  IF u <> n_d THEN RAISE EXCEPTION 'guard 3: roosync_dashboard_messages updated % row(s) of %', u, n_d; END IF;

  -- the attachment: the payload is masked as text, and its two metadata columns follow the measured
  -- conventions of the table (size = octet_length(payload), sha256 = sha256(payload) in lower hex).
  UPDATE roosync_attachments m
     SET payload = p.new_payload, size = octet_length(p.new_payload), sha256 = encode(sha256(p.new_payload), 'hex')
    FROM (SELECT a.id AS id, convert_to(pg_temp.fw_mask(pg_temp.fw_text_bytea(a.payload)), 'UTF8') AS new_payload
            FROM roosync_attachments a
           WHERE a.id IN (SELECT s.row_id FROM scope s WHERE s.table_name = 'roosync_attachments')
             AND pg_temp.fw_names(pg_temp.fw_text_bytea(a.payload)) <> '{}') p
   WHERE m.id = p.id;
  GET DIAGNOSTICS u = ROW_COUNT;
  IF u <> n_a THEN RAISE EXCEPTION 'guard 3: roosync_attachments updated % row(s) of %', u, n_a; END IF;

  -- the references that carry the size of a masked attachment: they carry the NEW size. The references
  -- that do not point to an attachment of the scope are left untouched (LEFT JOIN, not JOIN).
  UPDATE roosync_messages m
     SET attachment_refs = r.new_refs
    FROM (SELECT x.id AS id,
                 (SELECT coalesce(jsonb_agg(CASE WHEN a.id IS NULL THEN t.e
                                                 ELSE jsonb_set(t.e, '{sizeBytes}', to_jsonb(a.size)) END
                                             ORDER BY t.ord), '[]'::jsonb)
                    FROM jsonb_array_elements(x.attachment_refs) WITH ORDINALITY AS t(e, ord)
                    LEFT JOIN roosync_attachments a ON a.id = t.e->>'uuid') AS new_refs
            FROM roosync_messages x
           WHERE jsonb_typeof(x.attachment_refs) = 'array'
             AND EXISTS (SELECT 1 FROM jsonb_array_elements(x.attachment_refs) el
                          JOIN roosync_attachments a ON a.id = el->>'uuid'
                         WHERE a.id IN (SELECT s.row_id FROM scope s WHERE s.table_name = 'roosync_attachments'))) r
   WHERE m.id = r.id;
  GET DIAGNOSTICS u = ROW_COUNT;
  RAISE NOTICE 'references updated: % row(s)', u;

  SELECT count(*) INTO left_rows FROM (
    SELECT 1 FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
     WHERE pg_temp.fw_names(m.content) <> '{}' OR pg_temp.fw_names(m.tool_calls::text) <> '{}'
    UNION ALL
    SELECT 1 FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
     WHERE pg_temp.fw_names(m.body) <> '{}' OR pg_temp.fw_names(m.options::text) <> '{}'
    UNION ALL
    SELECT 1 FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
     WHERE pg_temp.fw_names(m.content) <> '{}'
    UNION ALL
    SELECT 1 FROM scope s JOIN roosync_attachments m ON s.table_name = 'roosync_attachments' AND m.id = s.row_id
     WHERE pg_temp.fw_names(pg_temp.fw_text_bytea(m.payload)) <> '{}'
  ) l;
  IF left_rows <> 0 THEN RAISE EXCEPTION 'guard 4: % row(s) still carry a value (window reader)', left_rows; END IF;

  SELECT count(*) INTO left_forms FROM (
    SELECT 1 FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
     WHERE pg_temp.fp_names(m.content) <> '{}' OR pg_temp.fp_names(m.tool_calls::text) <> '{}'
    UNION ALL
    SELECT 1 FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
     WHERE pg_temp.fp_names(m.body) <> '{}' OR pg_temp.fp_names(m.options::text) <> '{}'
    UNION ALL
    SELECT 1 FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
     WHERE pg_temp.fp_names(m.content) <> '{}'
    UNION ALL
    SELECT 1 FROM scope s JOIN roosync_attachments m ON s.table_name = 'roosync_attachments' AND m.id = s.row_id
     WHERE pg_temp.fp_names(pg_temp.fw_text_bytea(m.payload)) <> '{}'
  ) l;
  IF left_forms <> 0 THEN RAISE EXCEPTION 'guard 4b: % row(s) still carry a value (forms reader)', left_forms; END IF;

  SELECT count(*) INTO meta_bad FROM roosync_attachments m
   WHERE m.id IN (SELECT s.row_id FROM scope s WHERE s.table_name = 'roosync_attachments')
     AND (m.size IS DISTINCT FROM octet_length(m.payload)
          OR m.sha256 IS DISTINCT FROM encode(sha256(m.payload), 'hex'));
  IF meta_bad <> 0 THEN RAISE EXCEPTION 'guard 5: % attachment(s) do not keep their conventions', meta_bad; END IF;

  SELECT count(*) INTO stale_refs
    FROM roosync_messages m
    CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(m.attachment_refs) = 'array' THEN m.attachment_refs ELSE '[]'::jsonb END) el
    JOIN roosync_attachments a ON a.id = el->>'uuid'
   WHERE a.id IN (SELECT s.row_id FROM scope s WHERE s.table_name = 'roosync_attachments')
     AND (el->>'sizeBytes')::bigint IS DISTINCT FROM a.size;
  IF stale_refs <> 0 THEN RAISE EXCEPTION 'guard 6: % reference(s) still carry the old size', stale_refs; END IF;

  RAISE NOTICE 'masked: messages % row(s), roosync_messages % row(s), roosync_dashboard_messages % row(s), roosync_attachments % row(s)', n_m, n_r, n_d, n_a;
END $body$;
COMMIT;
