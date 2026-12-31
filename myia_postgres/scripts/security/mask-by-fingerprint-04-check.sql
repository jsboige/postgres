-- mask-by-fingerprint, step 4: counts, read-only (a READ ONLY transaction: nothing can be written).
-- Run before the apply (the recount that makes the announced numbers) and after it (0 row with a key
-- expected). Output: counts only.
--
-- TWO readers are counted side by side:
--   - the WINDOW reader (step 6, the port of the coordinator's masker of 31/12): it finds a value
--     wherever the whole value sits inside one token;
--   - the FORMS reader (step 3, the scanner of 29/12): it finds a value only in the shapes it knows.
-- The forms reader is the INDEPENDENT reader: after the apply, both must be blind.
BEGIN READ ONLY;
SELECT 'fp' AS what, count(*) AS fingerprints, count(DISTINCT h) AS distinct_values, count(DISTINCT len) AS distinct_lengths FROM fp;
SELECT 'scope' AS what, table_name, count(*) AS rows FROM scope GROUP BY table_name ORDER BY table_name;
SELECT 'missing' AS what, count(*) AS scope_rows_absent FROM scope s
 WHERE (s.table_name = 'messages' AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.id = s.row_id::bigint))
    OR (s.table_name = 'roosync_messages' AND NOT EXISTS (SELECT 1 FROM roosync_messages m WHERE m.id = s.row_id))
    OR (s.table_name = 'roosync_dashboard_messages' AND NOT EXISTS (SELECT 1 FROM roosync_dashboard_messages m WHERE m.id = s.row_id::bigint))
    OR (s.table_name = 'roosync_attachments' AND NOT EXISTS (SELECT 1 FROM roosync_attachments m WHERE m.id = s.row_id));
SELECT 'messages' AS what, count(*) AS scope_rows,
       count(*) FILTER (WHERE x.c1 <> '{}' OR x.c2 <> '{}') AS rows_with_key,
       count(*) FILTER (WHERE x.c1 <> '{}') AS content_rows,
       count(*) FILTER (WHERE x.c2 <> '{}') AS tool_calls_rows,
       coalesce(sum(x.n1), 0) AS occurrences,
       coalesce(sum(x.f1), 0) AS forms_rows
  FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
 CROSS JOIN LATERAL (SELECT pg_temp.fw_names(m.content) AS c1, pg_temp.fw_names(m.tool_calls::text) AS c2,
                            pg_temp.fw_count(m.content) + pg_temp.fw_count(m.tool_calls::text) AS n1,
                            (CASE WHEN pg_temp.fp_names(m.content) <> '{}' OR pg_temp.fp_names(m.tool_calls::text) <> '{}' THEN 1 ELSE 0 END) AS f1) x;
SELECT 'roosync_messages' AS what, count(*) AS scope_rows,
       count(*) FILTER (WHERE x.c1 <> '{}' OR x.c2 <> '{}') AS rows_with_key,
       count(*) FILTER (WHERE x.c1 <> '{}') AS body_rows,
       count(*) FILTER (WHERE x.c2 <> '{}') AS options_rows,
       coalesce(sum(x.n1), 0) AS occurrences,
       coalesce(sum(x.f1), 0) AS forms_rows
  FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
 CROSS JOIN LATERAL (SELECT pg_temp.fw_names(m.body) AS c1, pg_temp.fw_names(m.options::text) AS c2,
                            pg_temp.fw_count(m.body) + pg_temp.fw_count(m.options::text) AS n1,
                            (CASE WHEN pg_temp.fp_names(m.body) <> '{}' OR pg_temp.fp_names(m.options::text) <> '{}' THEN 1 ELSE 0 END) AS f1) x;
SELECT 'roosync_dashboard_messages' AS what, count(*) AS scope_rows,
       count(*) FILTER (WHERE x.c1 <> '{}') AS rows_with_key,
       count(*) FILTER (WHERE x.c1 <> '{}') AS content_rows,
       coalesce(sum(x.n1), 0) AS occurrences,
       coalesce(sum(x.f1), 0) AS forms_rows
  FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
 CROSS JOIN LATERAL (SELECT pg_temp.fw_names(m.content) AS c1, pg_temp.fw_count(m.content) AS n1,
                            (CASE WHEN pg_temp.fp_names(m.content) <> '{}' THEN 1 ELSE 0 END) AS f1) x;
SELECT 'roosync_attachments' AS what, count(*) AS scope_rows,
       count(*) FILTER (WHERE x.c1 <> '{}') AS rows_with_key,
       coalesce(sum(x.n1), 0) AS occurrences,
       coalesce(sum(x.f1), 0) AS forms_rows
  FROM scope s JOIN roosync_attachments m ON s.table_name = 'roosync_attachments' AND m.id = s.row_id
 CROSS JOIN LATERAL (SELECT pg_temp.fw_names(pg_temp.fw_text_bytea(m.payload)) AS c1,
                            pg_temp.fw_count(pg_temp.fw_text_bytea(m.payload)) AS n1,
                            (CASE WHEN pg_temp.fp_names(pg_temp.fw_text_bytea(m.payload)) <> '{}' THEN 1 ELSE 0 END) AS f1) x;
-- per column, so that the numbers can be compared with the scanner's own list, column by column
SELECT 'column' AS what, n.table_name, n.col, count(*) AS rows_with_key, sum(n.n) AS occurrences FROM (
    SELECT s.table_name, 'content' AS col, pg_temp.fw_count(m.content) AS n FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint WHERE pg_temp.fw_names(m.content) <> '{}'
    UNION ALL
    SELECT s.table_name, 'tool_calls', pg_temp.fw_count(m.tool_calls::text) FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint WHERE pg_temp.fw_names(m.tool_calls::text) <> '{}'
    UNION ALL
    SELECT s.table_name, 'body', pg_temp.fw_count(m.body) FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id WHERE pg_temp.fw_names(m.body) <> '{}'
    UNION ALL
    SELECT s.table_name, 'options', pg_temp.fw_count(m.options::text) FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id WHERE pg_temp.fw_names(m.options::text) <> '{}'
    UNION ALL
    SELECT s.table_name, 'content', pg_temp.fw_count(m.content) FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint WHERE pg_temp.fw_names(m.content) <> '{}'
    UNION ALL
    SELECT s.table_name, 'payload', pg_temp.fw_count(pg_temp.fw_text_bytea(m.payload)) FROM scope s JOIN roosync_attachments m ON s.table_name = 'roosync_attachments' AND m.id = s.row_id WHERE pg_temp.fw_names(pg_temp.fw_text_bytea(m.payload)) <> '{}'
  ) n GROUP BY n.table_name, n.col ORDER BY n.table_name, n.col;
-- per name (the window reader)
SELECT 'names' AS what, n.table_name, n.name, count(*) AS rows FROM (
    SELECT s.table_name, unnest(pg_temp.fw_names(m.content)) AS name FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fw_names(m.tool_calls::text)) FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fw_names(m.body)) FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fw_names(m.options::text)) FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fw_names(m.content)) FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fw_names(pg_temp.fw_text_bytea(m.payload))) FROM scope s JOIN roosync_attachments m ON s.table_name = 'roosync_attachments' AND m.id = s.row_id
  ) n GROUP BY n.table_name, n.name ORDER BY n.table_name, n.name;
-- per name (the forms reader, the independent one)
SELECT 'names_forms' AS what, n.table_name, n.name, count(*) AS rows FROM (
    SELECT s.table_name, unnest(pg_temp.fp_names(m.content)) AS name FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fp_names(m.tool_calls::text)) FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fp_names(m.body)) FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fp_names(m.options::text)) FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fp_names(m.content)) FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fp_names(pg_temp.fw_text_bytea(m.payload))) FROM scope s JOIN roosync_attachments m ON s.table_name = 'roosync_attachments' AND m.id = s.row_id
  ) n GROUP BY n.table_name, n.name ORDER BY n.table_name, n.name;
-- the conventions of the attachments (measured on the whole table on 31/12: size = octet_length(payload),
-- sha256 = sha256(payload) in lower hex) and the references that carry a size
SELECT 'attachments_meta' AS what, count(*) AS n,
       count(*) FILTER (WHERE size = octet_length(payload)) AS size_ok,
       count(*) FILTER (WHERE lower(sha256) = encode(sha256(payload), 'hex')) AS sha_ok
  FROM roosync_attachments m
 WHERE m.id IN (SELECT s.row_id FROM scope s WHERE s.table_name = 'roosync_attachments');
SELECT 'refs' AS what, count(*) AS refs_to_scope,
       count(*) FILTER (WHERE (e->>'sizeBytes')::bigint IS DISTINCT FROM a.size) AS size_stale
  FROM roosync_messages m
  CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(m.attachment_refs) = 'array' THEN m.attachment_refs ELSE '[]'::jsonb END) e
  JOIN roosync_attachments a ON a.id = e->>'uuid'
 WHERE a.id IN (SELECT s.row_id FROM scope s WHERE s.table_name = 'roosync_attachments');
COMMIT;
