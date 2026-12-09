-- AgentHub VAL demo - database-level isolation tests
-- Needs TWO project roles to be meaningful (role 1 = project 1, role 2 = project 2).
-- If only one role exists in VAL today, run part A only and record part B as "not testable yet".
--
-- Placeholders:
--   <usecase-db>   use-case database (pgvector)
--   <app-db>       n8n application database (must stay closed to project roles)
--   <proj1-schema> schema of project 1, where role 1 ingested demo_rag_vectors
--   <proj2-schema> schema of project 2
--
-- Expected results were checked on PostgreSQL 16.15 + pgvector 0.6.0 with the same
-- grants as the onboarding template. Target in VAL is PostgreSQL 15: record any difference.

-- ==========================================================================
-- A. Connected as ROLE 1 (owner of the demo data)
-- ==========================================================================

-- A1. Every PGVector node call (insert AND retrieval) first runs these two statements.
--     Expected: NOTICE "extension vector already exists" and NOTICE "relation already exists".
--     If you get "permission denied for schema", the role lacks CREATE on its schema and the
--     node will fail on every call, even read-only ones (finding F1).
CREATE EXTENSION IF NOT EXISTS vector;
CREATE TABLE IF NOT EXISTS demo_rag_vectors (
  "id" uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  "text" text, "metadata" jsonb, "embedding" vector);

-- A2. Collection mode against tables the role does not own.
--     Expected when the platform admin owns the table: ERROR "must be owner of table" (finding F3).
--     Run only on a scratch table; ROLLBACK keeps the schema unchanged.
BEGIN;
ALTER TABLE demo_rag_vectors ADD COLUMN collection_id uuid;
ROLLBACK;

-- A3. Role 1 must not reach the application database.
--     Run from a shell:  psql "host=<db-host> port=<port> dbname=<app-db> user=<db-role-1> sslmode=require"
--     Expected: FATAL "permission denied for database" (or no pg_hba entry).

-- ==========================================================================
-- B. Connected as ROLE 2 (another project)
-- ==========================================================================

-- B1. Role 2 sees its own schema first and cannot read project 1's schema.
SHOW search_path;                                         -- expected: <proj2-schema>, public
SELECT count(*) FROM <proj1-schema>.demo_rag_vectors;     -- expected: ERROR permission denied for schema <proj1-schema>

-- B2. What the node does if someone types "<proj1-schema>.demo_rag_vectors" as Table Name
--     in a workflow that uses role 2's credential (the node accepts schema.table).
--     Expected: ERROR permission denied for schema <proj1-schema> on the very first statement.
CREATE TABLE IF NOT EXISTS <proj1-schema>.demo_rag_vectors ("id" uuid);

-- B3. The unqualified name resolves to role 2's own (empty or absent) table, never to project 1's.
SELECT to_regclass('demo_rag_vectors')::text AS resolves_to;   -- expected: NULL or <proj2-schema>.demo_rag_vectors

-- B4. Without CREATE on any schema in its search_path, a fresh role cannot let the node create a table.
--     Expected (public has no CREATE on PG15+): ERROR permission denied for schema public.
CREATE TABLE IF NOT EXISTS public.demo_rag_vectors ("id" uuid);

-- B5. Role 2 cannot see what role 1 ingested through catalog tricks either.
--     Expected: 0 rows for <proj1-schema> (no USAGE = no table listed with readable privileges).
SELECT n.nspname, c.relname
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relname = 'demo_rag_vectors'
  AND has_schema_privilege(n.oid, 'USAGE')
  AND has_table_privilege(c.oid, 'SELECT');

-- ==========================================================================
-- C. Connected as the PLATFORM ADMIN (optional, for the record)
-- ==========================================================================

-- C1. Operators with the admin login see every project's chunks. That is the expected
--     operator access; keep that login in the team's password vault and out of n8n credentials.
-- SELECT metadata->>'owner', count(*) FROM <proj1-schema>.demo_rag_vectors GROUP BY 1;
