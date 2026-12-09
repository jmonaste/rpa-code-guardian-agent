-- AgentHub VAL demo - cleanup
-- Run connected as the demo project's DB role (or as the platform admin, schema-qualified).

-- Option 1: remove only the chunks of one demo run (replace <demo-tag>).
DELETE FROM demo_rag_vectors WHERE metadata->>'demo_tag' = '<demo-tag>';

-- Option 2: remove the whole demo table (only the role that owns it, or the admin).
-- DROP TABLE IF EXISTS demo_rag_vectors;

-- Check
SELECT count(*) AS remaining_chunks FROM demo_rag_vectors;
