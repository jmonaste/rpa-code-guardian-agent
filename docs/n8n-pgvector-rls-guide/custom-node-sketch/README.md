# Custom node sketch: Governed Knowledge

Starting point for **approach 2** in the guide (§9): a programmatic n8n node with its **own credential type**, fixed operations and a **verified user identity**.

| File | What |
|---|---|
| `credentials/GovernedPostgresApi.credentials.ts` | Credential type only this node can use (DB, CA, identity provider, embeddings endpoint) |
| `nodes/GovernedKnowledge/GovernedKnowledge.node.ts` | Node: verifies the user's signed token, gets the embedding, calls `kb.search` / `kb.ingest` |
| `sql/kb_node_contract_option_b.sql` | Database contract: the node's role can only `EXECUTE` two functions; RLS by verified user |
| `package.json` | Package manifest (`n8n` section registers node and credential) |
| `Dockerfile.example` | Baking the compiled node into the n8n image |

Status: **sketch for discussion**.
- The TypeScript type-checks against `n8n-workflow` 2.44.2 (the version used by n8n 2.44.5) and 3.4.1.
- The SQL contract was tested on PostgreSQL 15.20 with pgvector 0.8.0, and on PostgreSQL 16 with pgvector 0.6.
- Not tested inside a running n8n, and not production-hardened. Missing: an icon, unit tests, connection pooling and retries.

Scaffold the real project with the official CLI (`npm create @n8n/node`, template "Other" / programmatic) and copy these files in.
