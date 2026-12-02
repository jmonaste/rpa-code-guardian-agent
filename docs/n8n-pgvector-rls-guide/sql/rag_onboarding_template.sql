-- n8n use-case DB (pgvector) - project onboarding template
-- Run as the platform admin role on <usecase-db> (psql).
-- Placeholders: <usecase-db>, <admin-role>, <proj>, <env>, <dims>, <conn-limit>,
--               <data-owner>, <classification>, <n8n-project>, <intake-ref>
-- Never write a password in this file. Set it interactively with \password.

-- ===== 0. One-off, per database =====
-- (DBA) CREATE EXTENSION IF NOT EXISTS vector;
REVOKE ALL ON DATABASE <usecase-db> FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;   -- keep USAGE: the vector type lives in public

-- ===== 1. Role (skip if the DB team created it by ticket) =====
CREATE ROLE rag_<proj>_<env> LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE
  CONNECTION LIMIT <conn-limit>;
\password rag_<proj>_<env>
GRANT CONNECT ON DATABASE <usecase-db> TO rag_<proj>_<env>;

-- ===== 2. Schema =====
CREATE SCHEMA <proj> AUTHORIZATION <admin-role>;
GRANT USAGE, CREATE ON SCHEMA <proj> TO rag_<proj>_<env>;   -- drop CREATE if test T3 allows it
ALTER ROLE rag_<proj>_<env> IN DATABASE <usecase-db> SET search_path = <proj>, public;  -- own schema first; public only for the vector type
COMMENT ON SCHEMA <proj> IS
  'owner=<data-owner>; classification=<classification>; n8n_project=<n8n-project>; intake=<intake-ref>';

-- ===== 3. Tables (n8n default names - confirm in the node options) =====
CREATE TABLE <proj>.n8n_vectors (
  id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  text      text,
  metadata  jsonb,
  embedding vector(<dims>)
);
CREATE INDEX ON <proj>.n8n_vectors USING hnsw (embedding vector_cosine_ops);
CREATE INDEX ON <proj>.n8n_vectors USING gin (metadata jsonb_path_ops);

CREATE TABLE <proj>.n8n_chat_histories (
  id         serial PRIMARY KEY,
  session_id varchar(255) NOT NULL,
  message    jsonb NOT NULL
);
CREATE INDEX ON <proj>.n8n_chat_histories (session_id);

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA <proj> TO rag_<proj>_<env>;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA <proj> TO rag_<proj>_<env>;
ALTER DEFAULT PRIVILEGES FOR ROLE <admin-role> IN SCHEMA <proj>
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO rag_<proj>_<env>;

-- ===== 4. Checks (connect as rag_<proj>_<env>) =====
-- SHOW search_path;                         -- expect <proj>, public
-- SELECT '[1,2,3]'::vector;                  -- expect [1,2,3] (vector type found)
-- SELECT count(*) FROM n8n_vectors;          -- expect 0, no error
-- SELECT count(*) FROM <other-proj>.n8n_vectors;  -- expect: permission denied

-- ===== 5. Offboarding =====
-- REVOKE CONNECT ON DATABASE <usecase-db> FROM rag_<proj>_<env>;
-- ALTER ROLE rag_<proj>_<env> NOLOGIN;
-- (after retention) DROP SCHEMA <proj> CASCADE; DROP ROLE rag_<proj>_<env>;
