-- pgvector demo - one DB role + one schema per n8n project
-- Run connected as your admin role (the one that owns the database and has CREATEROLE).
-- Tested on PostgreSQL 16; the WITH INHERIT/SET syntax needs PostgreSQL 16+.
--
-- Placeholders:
--   <db>          database with pgvector
--   <admin-role>  the role you are connected as
--   <password-1>, <password-2>  passwords for the two project roles (keep them out of git)

-- 0. Can you create roles? Need rolcreaterole = true (or rolsuper).
SELECT rolsuper, rolcreaterole FROM pg_roles WHERE rolname = current_user;

-- 1. One login role per project. CONNECTION LIMIT caps the n8n pool for that credential.
CREATE ROLE rag_demo1 LOGIN PASSWORD '<password-1>' CONNECTION LIMIT 5;
CREATE ROLE rag_demo2 LOGIN PASSWORD '<password-2>' CONNECTION LIMIT 5;

-- 2. One schema per project, owned by the admin. The project role gets USAGE + CREATE:
--    CREATE is required because the PGVector node runs CREATE TABLE IF NOT EXISTS on every call.
CREATE SCHEMA demo1;
CREATE SCHEMA demo2;
GRANT USAGE, CREATE ON SCHEMA demo1 TO rag_demo1;
GRANT USAGE, CREATE ON SCHEMA demo2 TO rag_demo2;

-- 3. Each role lands in its own schema. Keep "public" after it: the vector type lives there
--    (where the extension was installed). Without it the node fails with: type "vector" does not exist.
--    USAGE on public is fine: it lets the role use the vector type, operators and functions, but gives
--    no access to table data (that needs SELECT on each table). CREATE on public stays off (default
--    since PostgreSQL 15). Keep no data in public. See GUIDE section 2.2.
ALTER ROLE rag_demo1 IN DATABASE <db> SET search_path = demo1, public;
ALTER ROLE rag_demo2 IN DATABASE <db> SET search_path = demo2, public;

-- 4. Allow login to this database.
GRANT CONNECT ON DATABASE <db> TO rag_demo1, rag_demo2;

-- 5. Optional: let the admin act as a project role for SQL tests (SET ROLE ...; RESET ROLE;)
--    without knowing its password. The admin still cannot read project tables directly:
--    tables created by the node belong to the project role.
GRANT rag_demo1, rag_demo2 TO <admin-role> WITH INHERIT FALSE, SET TRUE;

-- 6. Check
SELECT r.rolname, r.rolconnlimit, s.setconfig
FROM pg_roles r
LEFT JOIN pg_db_role_setting s ON s.setrole = r.oid
WHERE r.rolname LIKE 'rag_demo%';

-- 7. Optional hardening (needs the extension's owner, usually the DBA): move pgvector out of public.
--    Existing vector columns keep working; roles just need the new schema in search_path.
-- CREATE SCHEMA extensions;
-- ALTER EXTENSION vector SET SCHEMA extensions;
-- GRANT USAGE ON SCHEMA extensions TO rag_demo1, rag_demo2;
-- REVOKE ALL ON SCHEMA public FROM PUBLIC;
-- ALTER ROLE rag_demo1 IN DATABASE <db> SET search_path = demo1, extensions;
-- ALTER ROLE rag_demo2 IN DATABASE <db> SET search_path = demo2, extensions;

-- Undo everything (only after the tests):
-- DROP SCHEMA demo1 CASCADE; DROP SCHEMA demo2 CASCADE;
-- DROP ROLE rag_demo1; DROP ROLE rag_demo2;
