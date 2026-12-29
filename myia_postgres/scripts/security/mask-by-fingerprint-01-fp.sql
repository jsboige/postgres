-- mask-by-fingerprint, step 1: the fingerprint list (key name, SHA-256 of the value). Session-local.
-- mask-by-fingerprint.sh feeds the lines "<name>\t<sha256 hex>" right after the \copy, then a lone "\.".
CREATE TEMP TABLE fp(ord serial, name text NOT NULL, h text NOT NULL);
\copy fp(name,h) FROM STDIN
