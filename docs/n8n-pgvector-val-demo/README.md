# n8n PGVector node: validation demo kit

Everything needed for a one-session test of the n8n **Postgres PGVector Store** node in a validation environment: how ingestion and retrieval work, a demo RAG chat, and tests that show whether one user can reach vectors ingested by another.

- 🇬🇧 [GUIDE-EN.md](GUIDE-EN.md)
- 🇪🇸 [GUIA-ES.md](GUIA-ES.md)

Companion to the [n8n + pgvector access and RLS guide](../n8n-pgvector-rls-guide/) (design) and the [connectivity test](../pgvector-connectivity-test/) (network, TLS, login).

> Generic example. No hosts, ports, namespaces, user names or credential names: everything environment-specific is a `<placeholder>` to replace locally.

## Contents

| Path | What |
|---|---|
| `GUIDE-EN.md`, `GUIA-ES.md` | The guide: how the node works, findings to confirm, step-by-step demo, access test matrix, troubleshooting |
| `workflows/00_preflight_checks.json` | DB identity, `search_path`, pgvector version, TLS, schema privileges, and the list of LLM models |
| `workflows/01_ingest_document.json` | Form upload (with n8n login) → loader + splitter → embeddings → PGVector insert, with owner/classification metadata |
| `workflows/02_rag_chat.json` | Chat → AI agent with PGVector as a retrieval tool |
| `workflows/03_retrieval_probe.json` | Raw top-k search with and without a metadata filter, no LLM |
| `sql/01_inspect_vector_store.sql` | What the node wrote: location, owner, type, chunks per document, the node's own search query, plan, grants, connections |
| `sql/02_isolation_tests.sql` | Database-level isolation tests between two project roles, with expected results |
| `sql/03_cleanup.sql` | Remove the demo data |
| `sample-docs/*.txt` | Two fictional handbooks, each with a unique canary passphrase |

Workflows target **n8n 2.44.x** node versions (PGVector 1.3, Default Data Loader 1.1, Form Trigger 2.6, Chat Trigger 1.5, AI Agent 3.1). They contain no credentials: n8n asks for them after import.

## Placeholders

| Placeholder | Meaning | Where |
|---|---|---|
| `<llm-base-url>` | Base URL of the OpenAI-compatible LLM gateway, ending in `/api/v1` | workflow 00 (HTTP node); OpenAI-type credential |
| `<embedding-model>` | Embedding model id served by the gateway | workflows 01, 02, 03 |
| `<chat-model>` | Chat model id served by the gateway | workflow 02 |
| `<user-2-email>` | Email of test user U2 | workflow 03 |
| `<usecase-db>` | Use-case database with pgvector | SQL 02 |
| `<app-db>` | n8n application database | SQL 02 |
| `<db-host>`, `<port>` | Database host and port | SQL 02 (connection test) |
| `<db-role-1>`, `<db-role-2>` | DB roles of project 1 and project 2 | SQL 02 |
| `<proj1-schema>`, `<proj2-schema>` | Schemas of project 1 and project 2 | SQL 02 |
| `<user-email>` | User whose chunks to filter | SQL 01 (query 6) |
| `<demo-tag>` | Tag typed in the ingest form, e.g. `val-demo-1` | SQL 03 |

The demo table is called `demo_rag_vectors` and lands in the schema at the head of the role's `search_path`. Change it in the PGVector nodes and the SQL if needed.

## Verified so far (outside VAL)

- Node behaviour read from the published packages: `@n8n/n8n-nodes-langchain` 2.44.3, `n8n-nodes-base` 2.44.3, `@n8n/ai-utilities` 0.37.3, `@langchain/community` 1.1.27.
- The node's SQL, the inspect queries and the isolation tests were run on PostgreSQL 16.15 + pgvector 0.6.0 with grants like the onboarding template. VAL is PostgreSQL 15: confirm F1 to F3 there.
- Workflow JSON files were checked for structure (unique node names, valid connections). Import them into the target n8n to confirm.
