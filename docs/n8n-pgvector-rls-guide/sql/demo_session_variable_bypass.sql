-- DEMO: if RLS trusts a session variable, users who can write SQL can change it.
-- Fake data only. Everything is rolled back. Tested on PostgreSQL 15.
BEGIN;

-- SETUP: one private row per person, RLS by owner
CREATE TEMP TABLE notes (owner_email text, note text);
INSERT INTO notes VALUES ('ana@example.com', 'PRIVATE: Ana'), ('ben@example.com', 'PRIVATE: Ben');
ALTER TABLE notes ENABLE ROW LEVEL SECURITY;
ALTER TABLE notes FORCE ROW LEVEL SECURITY;
CREATE POLICY only_mine ON notes USING (owner_email = current_setting('app.user_email', true));

-- RLS never applies to superusers, so an admin session becomes a normal user here
DO $$ BEGIN
  IF (SELECT rolsuper OR rolbypassrls FROM pg_roles WHERE rolname = current_user) THEN
    CREATE ROLE demo_user;
    GRANT SELECT ON notes TO demo_user;
    SET LOCAL ROLE demo_user;
  END IF;
END $$;

SELECT '1. Node sets identity'   AS step, set_config('app.user_email', 'ben@example.com', true) AS result;
SELECT '2. Ben reads the table'  AS step, note AS result FROM notes;   -- only Ben's row: RLS works
SELECT '3. Ben changes identity' AS step, set_config('app.user_email', 'ana@example.com', true) AS result;
SELECT '4. Ben reads again'      AS step, note AS result FROM notes;   -- Ana's private row

ROLLBACK;
