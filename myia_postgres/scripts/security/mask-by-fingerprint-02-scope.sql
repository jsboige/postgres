-- mask-by-fingerprint, step 2: the scope (table, row id, columns). Session-local.
-- Written by rows_to_scope.py from the read-only scanner's list: ids and column names only.
-- mask-by-fingerprint.sh feeds the TSV lines right after the \copy, then a lone "\.".
CREATE TEMP TABLE scope(
  table_name text NOT NULL CHECK (table_name IN ('messages', 'roosync_messages', 'roosync_dashboard_messages', 'roosync_attachments')),
  row_id     text NOT NULL,
  cols       text NOT NULL,
  PRIMARY KEY (table_name, row_id));
\copy scope FROM STDIN WITH (FORMAT csv, DELIMITER E'\t')
