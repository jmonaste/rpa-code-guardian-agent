-- Contract between the Governed Knowledge node and the database (option B: the person is the caller).
-- Tested on PostgreSQL 15.20 with pgvector 0.8.0, and on PostgreSQL 16 with pgvector 0.6.
-- Run as <admin-role> on <usecase-db>.
-- Placeholders: <admin-role>, <usecase-db>, <dims>, <max-rank>, <node-login-role>, <fn-owner-role>
--
-- <fn-owner-role> is a NOLOGIN role created by the DB team; <admin-role> is a member of it.
-- It owns kb.search and kb.ingest and must NOT be a member of kb_auditor or kb_maintainer:
-- the functions would inherit their policies and return every row.
--
-- The node's login role has NO table privileges: it can only EXECUTE kb.search and kb.ingest.
-- Each function sets app.user for the current transaction only (set_config(..., true)),
-- so the identity never leaks to the next execution on a pooled connection.
-- Principals are user IDs (the token's "sub"), not database roles.

CREATE SCHEMA kb AUTHORIZATION <admin-role>;

CREATE TABLE kb.datasets (
  dataset_id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner               text NOT NULL,                         -- user ID of the data owner
  classification_rank int  NOT NULL,
  scope               text NOT NULL CHECK (scope IN ('private', 'shared', 'public'))
);
CREATE TABLE kb.grants (
  dataset_id uuid NOT NULL REFERENCES kb.datasets ON DELETE CASCADE,
  principal  text NOT NULL,                                  -- user ID that may read
  PRIMARY KEY (dataset_id, principal)
);
CREATE TABLE kb.n8n_vectors (
  id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  text      text,
  metadata  jsonb,
  embedding vector(<dims>)
);
CREATE INDEX ON kb.n8n_vectors USING hnsw (embedding vector_cosine_ops);
CREATE INDEX ON kb.n8n_vectors ((metadata ->> 'dataset_id'));

CREATE FUNCTION kb.caller() RETURNS text LANGUAGE sql STABLE
  AS $$ SELECT nullif(current_setting('app.user', true), '') $$;

CREATE FUNCTION kb.visible(p_ds uuid) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT kb.caller() IS NOT NULL AND EXISTS (
    SELECT 1 FROM kb.datasets d
    WHERE d.dataset_id = p_ds
      AND d.classification_rank <= <max-rank>
      AND (   d.owner = kb.caller()
           OR d.scope = 'public'
           OR EXISTS (SELECT 1 FROM kb.grants g WHERE g.dataset_id = d.dataset_id AND g.principal = kb.caller()))) $$;

ALTER TABLE kb.n8n_vectors ENABLE ROW LEVEL SECURITY;
ALTER TABLE kb.n8n_vectors FORCE ROW LEVEL SECURITY;            -- applies to the function owner too
CREATE POLICY read_scoped ON kb.n8n_vectors FOR SELECT USING (kb.visible((metadata ->> 'dataset_id')::uuid));
CREATE POLICY write_owner ON kb.n8n_vectors FOR INSERT WITH CHECK (EXISTS (
  SELECT 1 FROM kb.datasets d
  WHERE d.dataset_id = (metadata ->> 'dataset_id')::uuid
    AND d.owner = kb.caller()
    AND d.classification_rank <= <max-rank>));

-- The only entry points for the node
CREATE FUNCTION kb.search(p_user text, p_embedding vector, p_k int)
  RETURNS TABLE (text text, metadata jsonb, distance float8)
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = kb, public, pg_temp AS $$
BEGIN
  PERFORM set_config('app.user', p_user, true);
  RETURN QUERY
    SELECT v.text, v.metadata, (v.embedding <=> p_embedding)::float8
    FROM kb.n8n_vectors v
    ORDER BY v.embedding <=> p_embedding
    LIMIT least(p_k, 20);
END $$;

CREATE FUNCTION kb.ingest(p_user text, p_dataset uuid, p_text text, p_embedding vector) RETURNS void
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = kb, public, pg_temp AS $$
BEGIN
  PERFORM set_config('app.user', p_user, true);
  INSERT INTO kb.n8n_vectors (text, metadata, embedding)
  VALUES (p_text, jsonb_build_object('dataset_id', p_dataset, 'ingested_by', p_user), p_embedding);
END $$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA kb FROM PUBLIC;
GRANT CONNECT ON DATABASE <usecase-db> TO <node-login-role>;
GRANT USAGE ON SCHEMA kb TO <node-login-role>;
GRANT EXECUTE ON FUNCTION kb.search(text, vector, int), kb.ingest(text, uuid, text, vector) TO <node-login-role>;

-- Function owner: only what the two functions need
GRANT USAGE, CREATE ON SCHEMA kb TO <fn-owner-role>;
GRANT SELECT, INSERT ON kb.n8n_vectors TO <fn-owner-role>;
GRANT SELECT ON kb.datasets, kb.grants TO <fn-owner-role>;
GRANT EXECUTE ON FUNCTION kb.caller(), kb.visible(uuid) TO <fn-owner-role>;
ALTER FUNCTION kb.search(text, vector, int) OWNER TO <fn-owner-role>;
ALTER FUNCTION kb.ingest(text, uuid, text, vector) OWNER TO <fn-owner-role>;
REVOKE CREATE ON SCHEMA kb FROM <fn-owner-role>;

-- ===== Checks performed (expected results) =====
-- alice ingests into her dataset ............. OK
-- alice ingests into bob's dataset ............ new row violates row-level security policy
-- alice / bob search .......................... own rows + public rows only
-- empty identity .............................. no rows
-- node role SELECTs the table directly ........ permission denied
-- app.user after the call ..................... unset (transaction-local)
