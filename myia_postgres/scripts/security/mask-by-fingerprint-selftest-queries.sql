-- Queries of the differential test. Sent after the fingerprints (01-fp.sql), the corpus and the
-- functions (03-funcs.sql). Counts and names only; the corpus holds fake values.
\echo ==names
SELECT i || E'\t' || array_to_string(pg_temp.fp_names(t), ',') FROM synth ORDER BY i;
\echo ==counts
SELECT i || E'\t' || pg_temp.fp_count(t) FROM synth ORDER BY i;
\echo ==masked
SELECT json_agg(json_build_object('i', i, 't', pg_temp.fp_mask(t)) ORDER BY i) FROM synth;
\echo ==left
SELECT count(*) FROM synth WHERE pg_temp.fp_names(pg_temp.fp_mask(t)) <> '{}';
\echo ==markers_per_string
SELECT i || E'\t' || ((length(pg_temp.fp_mask(t)) - length(replace(pg_temp.fp_mask(t), '<masqué:', ''))) / 8) FROM synth ORDER BY i;
\echo ==jsonb_null
SELECT coalesce(pg_temp.fp_mask_jsonb(NULL)::text, 'NULL'), coalesce(pg_temp.fp_mask_jsonb('{"a": "plain text", "b": [1, 2]}'::jsonb)::text, 'NULL');
\echo ==end
