-- n8n use-case DB - day-to-day operations for the dataset registry with RLS
-- Run AFTER dataset_registry_rls.sql, as <admin-role> on <usecase-db>.
-- Tested on PostgreSQL 15.20 with pgvector 0.8.0, and on PostgreSQL 16 with pgvector 0.6.
-- Placeholders: <admin-role>, <auditor-login>
-- The admin login used by the tests and by operations must be a member of kb_auditor and kb_maintainer.

-- ===== 1. Audit trail: every change to datasets and grants =====
CREATE TABLE kb.audit_log (
  id      bigserial   PRIMARY KEY,
  at      timestamptz NOT NULL DEFAULT now(),
  actor   text        NOT NULL DEFAULT session_user,   -- login that made the change
  tbl     text        NOT NULL,
  action  text        NOT NULL,
  old_row jsonb,
  new_row jsonb
);

CREATE FUNCTION kb.audit() RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = kb, pg_temp AS $$
BEGIN
  INSERT INTO kb.audit_log (tbl, action, old_row, new_row)
  VALUES (TG_TABLE_NAME, TG_OP,
          CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) END,
          CASE WHEN TG_OP IN ('INSERT', 'UPDATE') THEN to_jsonb(NEW) END);
  RETURN COALESCE(NEW, OLD);
END $$;

CREATE TRIGGER datasets_audit AFTER INSERT OR UPDATE OR DELETE ON kb.datasets
  FOR EACH ROW EXECUTE FUNCTION kb.audit();
CREATE TRIGGER grants_audit AFTER INSERT OR UPDATE OR DELETE ON kb.grants
  FOR EACH ROW EXECUTE FUNCTION kb.audit();

-- ===== 2. Stamp who loaded each vector row (cannot be faked by the loader) =====
CREATE FUNCTION kb.stamp_row() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.metadata := COALESCE(NEW.metadata, '{}'::jsonb)
                  || jsonb_build_object('ingested_by', session_user::text, 'ingested_at', now());
  RETURN NEW;
END $$;
CREATE TRIGGER vectors_stamp BEFORE INSERT ON kb.n8n_vectors
  FOR EACH ROW EXECUTE FUNCTION kb.stamp_row();

-- ===== 0. DB team (PostgreSQL 15: the platform admin has no CREATEROLE) =====
-- CREATE ROLE kb_auditor NOLOGIN;
-- CREATE ROLE kb_maintainer NOLOGIN;
-- GRANT kb_auditor, kb_maintainer TO <admin-role> WITH ADMIN OPTION;   -- admin can then add members

-- ===== 3. Auditor: reads every row for health checks, never used by n8n =====
-- A policy that targets only the auditor role. Project roles must never be members.
GRANT USAGE ON SCHEMA kb TO kb_auditor;
GRANT SELECT ON kb.n8n_vectors, kb.datasets, kb.grants, kb.audit_log TO kb_auditor;
CREATE POLICY audit_read ON kb.n8n_vectors FOR SELECT TO kb_auditor USING (true);
-- GRANT kb_auditor TO <auditor-login>;

-- ===== 3b. Maintainer: platform deletions (retention purge, offboarding, data deletion requests) =====
-- With FORCE ROW LEVEL SECURITY even the table owner is filtered, so maintenance needs an explicit path.
GRANT USAGE ON SCHEMA kb TO kb_maintainer;
GRANT SELECT, DELETE ON kb.n8n_vectors TO kb_maintainer;
CREATE POLICY maintainer_read   ON kb.n8n_vectors FOR SELECT TO kb_maintainer USING (true);
CREATE POLICY maintainer_delete ON kb.n8n_vectors FOR DELETE TO kb_maintainer USING (true);
-- GRANT kb_maintainer TO <admin-role>;   -- platform operations login only

-- ===== 4. Access matrix: who can read which dataset =====
CREATE VIEW kb.access_matrix WITH (security_invoker = true) AS
  SELECT d.dataset_id, d.name, d.owner, d.classification_rank, d.scope, 'owner'  AS access, d.owner     AS principal FROM kb.datasets d
  UNION ALL
  SELECT d.dataset_id, d.name, d.owner, d.classification_rank, d.scope, 'grant'  AS access, g.principal            FROM kb.datasets d JOIN kb.grants g USING (dataset_id)
  UNION ALL
  SELECT d.dataset_id, d.name, d.owner, d.classification_rank, d.scope, 'public' AS access, '*'         AS principal FROM kb.datasets d WHERE d.scope = 'public';
GRANT SELECT ON kb.access_matrix TO kb_auditor;

-- ===== 5. Health checks (run as the auditor; each should return 0 rows unless noted) =====
-- a) Vector rows whose dataset is not registered
--    SELECT count(*) FROM kb.n8n_vectors v
--    WHERE NOT EXISTS (SELECT 1 FROM kb.datasets d WHERE d.dataset_id = (v.metadata ->> 'dataset_id')::uuid);
-- b) Datasets above the environment ceiling
--    SELECT dataset_id, name FROM kb.datasets WHERE classification_rank > kb.max_rank();
-- c) Datasets without retention
--    SELECT dataset_id, name FROM kb.datasets WHERE retention_until IS NULL;
-- d) Datasets past retention (to delete)
--    SELECT dataset_id, name FROM kb.datasets WHERE retention_until < current_date;
-- e) Grants older than 180 days (to re-confirm with the owner)
--    SELECT * FROM kb.grants WHERE granted_at < now() - interval '180 days';
-- f) Application roles that could bypass RLS (must return 0 rows)
--    SELECT rolname FROM pg_roles WHERE (rolsuper OR rolbypassrls) AND rolname LIKE 'rag\_%';
-- g) Tables in kb without FORCE ROW LEVEL SECURITY (must return 0 rows)
--    SELECT relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
--    WHERE n.nspname = 'kb' AND c.relname = 'n8n_vectors' AND NOT (c.relrowsecurity AND c.relforcerowsecurity);

-- ===== 6. Emergency: hide all governed data at once (data kill switch) =====
-- CREATE OR REPLACE FUNCTION kb.max_rank() RETURNS int LANGUAGE sql STABLE AS $$ SELECT -1 $$;
-- Restore with the environment's normal ceiling. The auditor still sees everything.
