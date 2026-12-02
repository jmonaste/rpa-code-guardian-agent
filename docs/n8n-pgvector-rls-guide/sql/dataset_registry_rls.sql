-- n8n use-case DB - dataset registry with row-level security (option A: the project role is the caller)
-- Tested on PostgreSQL 15.20 with pgvector 0.8.0, and on PostgreSQL 16 with pgvector 0.6.
-- Run as <admin-role> on <usecase-db>.
-- Placeholders: <admin-role>, <dims>, <max-rank>
--
-- Scopes: a row is visible if the caller owns its dataset, the dataset is public,
-- or the owner granted it to the caller. The classification must be within the ceiling.
--
-- Principals are PostgreSQL roles. Use a NOLOGIN group role per project (e.g. rag_a)
-- as owner/principal, with login roles (rag_a_1, rag_a_2) as members: this allows
-- password rotation without downtime.
--
-- Note: inside SECURITY DEFINER functions current_user is the function owner,
-- so the caller is taken from session_user (the login role n8n connected with).

CREATE SCHEMA kb AUTHORIZATION <admin-role>;

-- ===== Registry =====
CREATE TABLE kb.datasets (
  dataset_id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name                text NOT NULL,
  owner               text NOT NULL,                 -- group role of the owning project
  classification_rank int  NOT NULL,                 -- higher = more restricted
  scope               text NOT NULL CHECK (scope IN ('private', 'shared', 'public')),
  source              text,
  retention_until     date
);

CREATE TABLE kb.grants (
  dataset_id uuid NOT NULL REFERENCES kb.datasets ON DELETE CASCADE,
  principal  text NOT NULL,                          -- group role that may read
  granted_by text NOT NULL,
  granted_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (dataset_id, principal)
);

-- ===== Shared vector table (n8n PGVector default column names) =====
CREATE TABLE kb.n8n_vectors (
  id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  text      text,
  metadata  jsonb,                                   -- must contain "dataset_id"
  embedding vector(<dims>)
);
CREATE INDEX ON kb.n8n_vectors USING hnsw (embedding vector_cosine_ops);
CREATE INDEX ON kb.n8n_vectors ((metadata ->> 'dataset_id'));

-- ===== Helper functions =====
CREATE FUNCTION kb.max_rank() RETURNS int LANGUAGE sql STABLE
  AS $$ SELECT <max-rank> $$;                         -- classification ceiling of this environment

CREATE FUNCTION kb.is_me(p_principal text) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM pg_roles r
                 WHERE r.rolname = p_principal
                   AND pg_has_role(session_user, r.oid, 'MEMBER')) $$;

CREATE FUNCTION kb.visible(p_ds uuid) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = kb, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1 FROM kb.datasets d
    WHERE d.dataset_id = p_ds
      AND d.classification_rank <= kb.max_rank()
      AND (   kb.is_me(d.owner)                                  -- mine
           OR d.scope = 'public'                                 -- for everyone
           OR EXISTS (SELECT 1 FROM kb.grants g                  -- shared with me
                      WHERE g.dataset_id = d.dataset_id AND kb.is_me(g.principal)))) $$;

CREATE FUNCTION kb.owns(p_ds uuid) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = kb, pg_temp AS $$
  SELECT EXISTS (SELECT 1 FROM kb.datasets d
                 WHERE d.dataset_id = p_ds
                   AND kb.is_me(d.owner)
                   AND d.classification_rank <= kb.max_rank()) $$;

-- Only the owner grants and revokes. Roles never write kb.grants directly.
CREATE FUNCTION kb.grant_dataset(p_ds uuid, p_principal text) RETURNS void
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = kb, pg_temp AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM kb.datasets WHERE dataset_id = p_ds AND kb.is_me(owner)) THEN
    RAISE EXCEPTION 'only the owner can grant';
  END IF;
  INSERT INTO kb.grants (dataset_id, principal, granted_by)
  VALUES (p_ds, p_principal, session_user) ON CONFLICT DO NOTHING;
  UPDATE kb.datasets SET scope = 'shared' WHERE dataset_id = p_ds AND scope = 'private';
END $$;

CREATE FUNCTION kb.revoke_dataset(p_ds uuid, p_principal text) RETURNS void
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = kb, pg_temp AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM kb.datasets WHERE dataset_id = p_ds AND kb.is_me(owner)) THEN
    RAISE EXCEPTION 'only the owner can revoke';
  END IF;
  DELETE FROM kb.grants WHERE dataset_id = p_ds AND principal = p_principal;
END $$;
-- Registering datasets and publishing "for everyone" go through the platform team (approval step).

-- ===== Row-level security =====
ALTER TABLE kb.n8n_vectors ENABLE ROW LEVEL SECURITY;
ALTER TABLE kb.n8n_vectors FORCE ROW LEVEL SECURITY;

CREATE POLICY read_scoped  ON kb.n8n_vectors FOR SELECT USING      (kb.visible((metadata ->> 'dataset_id')::uuid));
CREATE POLICY write_owner  ON kb.n8n_vectors FOR INSERT WITH CHECK (kb.owns((metadata ->> 'dataset_id')::uuid));
CREATE POLICY update_owner ON kb.n8n_vectors FOR UPDATE USING      (kb.owns((metadata ->> 'dataset_id')::uuid))
                                                         WITH CHECK (kb.owns((metadata ->> 'dataset_id')::uuid));
CREATE POLICY delete_owner ON kb.n8n_vectors FOR DELETE USING      (kb.owns((metadata ->> 'dataset_id')::uuid));

-- ===== Privileges (repeat per project group role) =====
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA kb FROM PUBLIC;
-- GRANT USAGE ON SCHEMA kb TO rag_<proj>;
-- GRANT SELECT, INSERT, UPDATE, DELETE ON kb.n8n_vectors TO rag_<proj>;
-- GRANT SELECT ON kb.datasets TO rag_<proj>;
-- GRANT EXECUTE ON FUNCTION kb.max_rank(), kb.is_me(text), kb.visible(uuid), kb.owns(uuid),
--                           kb.grant_dataset(uuid, text), kb.revoke_dataset(uuid, text) TO rag_<proj>;

-- ===== Checks performed (expected results) =====
-- owner loads into own dataset ............... OK
-- another project loads into it .............. new row violates row-level security policy
-- dataset above the ceiling / unregistered ... new row violates row-level security policy
-- non-owner calls kb.grant_dataset ........... ERROR: only the owner can grant
-- direct INSERT into kb.grants ............... permission denied
-- after grant / revoke ....................... rows appear / disappear on the next query
-- similarity search .......................... returns only visible rows
-- DELETE by another project .................. removes only its own rows
-- second login of the same group (rotation) .. same visibility as the first
