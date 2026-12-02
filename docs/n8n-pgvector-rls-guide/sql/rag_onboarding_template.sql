-- n8n use-case DB (pgvector) - project onboarding template
-- Written for PostgreSQL 15, where the platform admin has NO CREATEROLE.
-- Tested on PostgreSQL 15.20 with pgvector 0.8.0, and on PostgreSQL 16 with pgvector 0.6.
--
-- Three parts, run by different people:
--   A. DB team (ticket, once per project or once per batch of pooled logins)
--   B. Platform admin <admin-role> on <usecase-db>
--   C. Each project login itself, once (PostgreSQL 15 only lets a role change its
--      own password and settings unless the changer has CREATEROLE)
--
-- Placeholders: <usecase-db>, <admin-role>, <proj>, <env>, <dims>, <conn-limit>,
--               <data-owner>, <classification>, <n8n-project>, <intake-ref>
-- Never write a password in this file. Use \password interactively.

-- ===================================================================
-- A. DB TEAM (superuser or CREATEROLE)
-- ===================================================================
-- One NOLOGIN group role per project holds every privilege.
-- Two login roles per project (for rotation without downtime) are its members.
-- The platform admin gets ADMIN OPTION on the group so it can add and remove members.
--
-- CREATE ROLE rag_<proj>_<env> NOLOGIN;
-- CREATE ROLE rag_<proj>_<env>_1 LOGIN CONNECTION LIMIT <conn-limit>;
-- CREATE ROLE rag_<proj>_<env>_2 LOGIN CONNECTION LIMIT <conn-limit>;
-- GRANT rag_<proj>_<env> TO <admin-role> WITH ADMIN OPTION;
-- (deliver the initial passwords securely; they are changed in part C)
--
-- One-off per database (DBA):
-- CREATE EXTENSION IF NOT EXISTS vector;

-- ===================================================================
-- B. PLATFORM ADMIN
-- ===================================================================

-- ----- B0. One-off, per database -----
REVOKE ALL ON DATABASE <usecase-db> FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;   -- already the default on PG15; keep USAGE: the vector type lives in public

-- ----- B1. Memberships and connection (possible thanks to ADMIN OPTION) -----
GRANT rag_<proj>_<env> TO rag_<proj>_<env>_1, rag_<proj>_<env>_2;
GRANT CONNECT ON DATABASE <usecase-db> TO rag_<proj>_<env>;

-- ----- B2. Schema -----
CREATE SCHEMA <proj> AUTHORIZATION <admin-role>;
GRANT USAGE, CREATE ON SCHEMA <proj> TO rag_<proj>_<env>;   -- drop CREATE if test T3 allows it
COMMENT ON SCHEMA <proj> IS
  'owner=<data-owner>; classification=<classification>; n8n_project=<n8n-project>; intake=<intake-ref>';

-- ----- B3. Tables (n8n default names - confirm in the node options) -----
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

-- ----- B4. Privileges go to the GROUP role, never to a login -----
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA <proj> TO rag_<proj>_<env>;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA <proj> TO rag_<proj>_<env>;
ALTER DEFAULT PRIVILEGES FOR ROLE <admin-role> IN SCHEMA <proj>
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO rag_<proj>_<env>;

-- ===================================================================
-- C. EACH PROJECT LOGIN, ONCE (connect as rag_<proj>_<env>_1, then as _2)
-- ===================================================================
-- \password                                                   -- replace the initial password
-- ALTER ROLE CURRENT_USER IN DATABASE <usecase-db>
--   SET search_path = <proj>, public;                         -- own schema first; public only for the vector type
--
-- Checks (still connected as the login):
-- SHOW search_path;                               -- expect <proj>, public
-- SELECT '[1,2,3]'::vector;                       -- expect [1,2,3] (vector type found)
-- SELECT count(*) FROM n8n_vectors;               -- expect 0, no error
-- SELECT count(*) FROM <other-proj>.n8n_vectors;  -- expect: permission denied

-- ===================================================================
-- OFFBOARDING
-- ===================================================================
-- Platform admin (immediate; works on PG15 thanks to ADMIN OPTION):
--   REVOKE rag_<proj>_<env> FROM rag_<proj>_<env>_1, rag_<proj>_<env>_2;   -- logins lose all access at once
-- After retention:
--   DROP SCHEMA <proj> CASCADE;
-- DB team (ticket, can be batched): DROP ROLE for the logins and the group, or return the logins to the pool.
