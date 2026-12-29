-- mask-by-fingerprint, step 4: counts, read-only (a READ ONLY transaction: nothing can be written).
-- Run before the apply (the recount that makes the announced numbers) and after it (0 row with a key expected).
-- Output: counts only. The functions see what the scanner sees: "0" means "0 by the scanner's forms".
BEGIN READ ONLY;
SELECT 'fp' AS what, count(*) AS fingerprints, count(DISTINCT h) AS distinct_values FROM fp;
SELECT 'scope' AS what, table_name, count(*) AS rows FROM scope GROUP BY table_name ORDER BY table_name;
SELECT 'missing' AS what, count(*) AS scope_rows_absent FROM scope s
 WHERE (s.table_name = 'messages' AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.id = s.row_id::bigint))
    OR (s.table_name = 'roosync_messages' AND NOT EXISTS (SELECT 1 FROM roosync_messages m WHERE m.id = s.row_id))
    OR (s.table_name = 'roosync_dashboard_messages' AND NOT EXISTS (SELECT 1 FROM roosync_dashboard_messages m WHERE m.id = s.row_id::bigint));
SELECT 'messages' AS what, count(*) AS scope_rows,
       count(*) FILTER (WHERE x.c1 <> '{}' OR x.c2 <> '{}') AS rows_with_key,
       count(*) FILTER (WHERE x.c1 <> '{}') AS content_rows,
       count(*) FILTER (WHERE x.c2 <> '{}') AS tool_calls_rows,
       coalesce(sum(pg_temp.fp_count(m.content)), 0) AS content_occurrences,
       coalesce(sum(pg_temp.fp_count(m.tool_calls::text)), 0) AS tool_calls_occurrences,
       coalesce(sum((length(m.content) - length(replace(m.content, '<masqué:', ''))) / 8), 0) AS content_markers,
       coalesce(sum((length(m.tool_calls::text) - length(replace(m.tool_calls::text, '<masqué:', ''))) / 8), 0) AS tool_calls_markers
  FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
 CROSS JOIN LATERAL (SELECT pg_temp.fp_names(m.content) AS c1, pg_temp.fp_names(m.tool_calls::text) AS c2) x;
SELECT 'roosync_messages' AS what, count(*) AS scope_rows,
       count(*) FILTER (WHERE x.c1 <> '{}') AS rows_with_key,
       count(*) FILTER (WHERE x.c1 <> '{}') AS body_rows,
       coalesce(sum(pg_temp.fp_count(m.body)), 0) AS body_occurrences,
       coalesce(sum((length(m.body) - length(replace(m.body, '<masqué:', ''))) / 8), 0) AS body_markers
  FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
 CROSS JOIN LATERAL (SELECT pg_temp.fp_names(m.body) AS c1) x;
SELECT 'roosync_dashboard_messages' AS what, count(*) AS scope_rows,
       count(*) FILTER (WHERE x.c1 <> '{}') AS rows_with_key,
       count(*) FILTER (WHERE x.c1 <> '{}') AS content_rows,
       coalesce(sum(pg_temp.fp_count(m.content)), 0) AS content_occurrences,
       coalesce(sum((length(m.content) - length(replace(m.content, '<masqué:', ''))) / 8), 0) AS content_markers
  FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
 CROSS JOIN LATERAL (SELECT pg_temp.fp_names(m.content) AS c1) x;
SELECT 'names' AS what, n.table_name, n.name, count(*) AS rows FROM (
    SELECT s.table_name, unnest(pg_temp.fp_names(m.content)) AS name FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fp_names(m.tool_calls::text)) FROM scope s JOIN messages m ON s.table_name = 'messages' AND m.id = s.row_id::bigint
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fp_names(m.body)) FROM scope s JOIN roosync_messages m ON s.table_name = 'roosync_messages' AND m.id = s.row_id
    UNION ALL
    SELECT s.table_name, unnest(pg_temp.fp_names(m.content)) FROM scope s JOIN roosync_dashboard_messages m ON s.table_name = 'roosync_dashboard_messages' AND m.id = s.row_id::bigint
  ) n GROUP BY n.table_name, n.name ORDER BY n.table_name, n.name;
COMMIT;
