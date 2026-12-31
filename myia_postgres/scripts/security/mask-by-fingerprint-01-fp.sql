-- mask-by-fingerprint, step 1: the fingerprint list (key name, LENGTH of the value, SHA-256 of the value).
-- Session-local. The length is the one of the reference masker (the length of the value, in characters):
-- the window port of step 6 needs it, and a value shorter than 12 characters could never be found by
-- the tokeniser (the reference ignores the tokens below 12 characters) -- hence the CHECK.
-- The lines fed by mask-by-fingerprint.sh are "<name> <length> <sha256 hex>", then a lone "\.".
CREATE TEMP TABLE fp(ord serial, name text NOT NULL, len int NOT NULL CHECK (len >= 12), h text NOT NULL);
\copy fp(name,len,h) FROM STDIN
