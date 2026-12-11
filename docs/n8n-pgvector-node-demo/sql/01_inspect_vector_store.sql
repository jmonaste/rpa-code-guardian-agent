-- pgvector demo - inspect what the PGVector node wrote
-- Run connected as the demo project's DB role (same login as the n8n credential),
-- from psql, DBeaver, or an n8n Postgres node (one statement per node execution).
-- The role's search_path resolves demo_rag_vectors to the project schema.
-- No placeholders needed unless noted.

-- 1. Where the table is, who owns it, and how the vector column is typed.
--    "vector" without a number = created by the node (no dimension, so no HNSW index possible).
--    "vector(1024)" or similar = pre-created by whoever set up the database.
SELECT to_regclass('demo_rag_vectors')::text                   AS table_resolves_to,
       pg_get_userbyid(c.relowner)                              AS table_owner,
       format_type(a.atttypid, a.atttypmod)                     AS embedding_type,
       pg_size_pretty(pg_total_relation_size(c.oid))            AS total_size
FROM pg_class c
JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'embedding'
WHERE c.oid = to_regclass('demo_rag_vectors');

-- 2. Indexes on the table (expect only the primary key if the node created it).
WITH t AS (SELECT n.nspname AS s, c.relname AS r
           FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE c.oid = to_regclass('demo_rag_vectors'))
SELECT indexname, indexdef
FROM pg_indexes, t
WHERE schemaname = t.s AND tablename = t.r;

-- 3. What was ingested: chunks per document, owner and classification.
SELECT metadata->>'demo_tag'       AS demo_tag,
       metadata->>'owner'          AS owner,
       metadata->>'classification' AS classification,
       metadata->>'source_file'    AS source_file,
       count(*)                    AS chunks,
       min(vector_dims(embedding)) AS dims,
       round(avg(length(text)))    AS avg_chunk_chars,
       min(metadata->>'ingested_at') AS first_ingested
FROM demo_rag_vectors
GROUP BY 1, 2, 3, 4
ORDER BY first_ingested;

-- 3b. Sanity check of the vectors themselves. norm = 0 (all zeros) or NaN means the embeddings
--     were decoded wrongly: set Embeddings -> Options -> Encoding Format = Float and re-ingest.
--     Many models return normalised vectors (norm close to 1).
SELECT vector_dims(embedding) AS dims, vector_norm(embedding) AS norm,
       left(embedding::text, 120) AS first_values
FROM demo_rag_vectors
LIMIT 3;

-- 4. Look at a few chunks and the full metadata the node stored.
SELECT id, left(text, 120) AS text_start, metadata
FROM demo_rag_vectors
ORDER BY metadata->>'ingested_at' DESC
LIMIT 5;

-- 5. The same query the node runs for retrieval (cosine distance, ORDER BY, LIMIT k),
--    using the first chunk's embedding as the "question". Distance 0 = identical.
--    The node returns similarity scores; for cosine, score = 1 - distance.
SELECT left(text, 80)                      AS chunk,
       metadata->>'owner'                  AS owner,
       embedding <=> q.e                   AS _distance
FROM demo_rag_vectors,
     (SELECT embedding AS e FROM demo_rag_vectors ORDER BY metadata->>'ingested_at' LIMIT 1) q
ORDER BY _distance
LIMIT 4;

-- 6. Same, with the metadata filter the node adds when "Metadata Filter" is set.
--    Replace <user-email>.
SELECT left(text, 80) AS chunk, metadata->>'owner' AS owner, embedding <=> q.e AS _distance
FROM demo_rag_vectors,
     (SELECT embedding AS e FROM demo_rag_vectors ORDER BY metadata->>'ingested_at' LIMIT 1) q
WHERE metadata->>'owner' = '<user-email>'
ORDER BY _distance
LIMIT 4;

-- 7. Query plan: "Seq Scan" is expected on a node-created table (fine for a demo).
--    With a pre-created vector(N) column and an HNSW index you should see "Index Scan using ..._hnsw".
EXPLAIN
SELECT id FROM demo_rag_vectors
ORDER BY embedding <=> (SELECT embedding FROM demo_rag_vectors LIMIT 1)
LIMIT 4;

-- 8. Who can do what on the table (run as admin to see every grantee).
WITH t AS (SELECT n.nspname AS s, c.relname AS r
           FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE c.oid = to_regclass('demo_rag_vectors'))
SELECT grantee, string_agg(privilege_type, ', ' ORDER BY privilege_type) AS privileges
FROM information_schema.role_table_grants, t
WHERE table_schema = t.s AND table_name = t.r
GROUP BY grantee;

-- 9. Connections currently open by this role (one per worker pool in queue mode).
SELECT usename, application_name, state, count(*)
FROM pg_stat_activity
WHERE usename = current_user
GROUP BY 1, 2, 3;
