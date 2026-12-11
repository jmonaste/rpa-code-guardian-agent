# n8n PGVector node demo

Hands-on kit for the n8n **Postgres PGVector Store** node: see how ingestion and retrieval work, build a small RAG chat, and test whether one user can read vectors uploaded by another.

- 🇬🇧 [GUIDE-EN.md](GUIDE-EN.md)
- 🇪🇸 [GUIA-ES.md](GUIA-ES.md)

Related: [n8n + pgvector access and RLS guide](../n8n-pgvector-rls-guide/) (design) and [connectivity test](../pgvector-connectivity-test/) (network, TLS, login).

## What's inside

| Path | What |
|---|---|
| `GUIDE-EN.md`, `GUIA-ES.md` | How the node works, things worth knowing, step-by-step demo, access tests, troubleshooting |
| `workflows/00_preflight_checks.json` | DB role, `search_path`, pgvector version, TLS, schema privileges, and the list of available models |
| `workflows/01_ingest_document.json` | Upload form (with n8n login) → loader + splitter → embeddings → PGVector insert, with owner/classification metadata |
| `workflows/01b_ingest_document_manual.json` | Same ingestion with a manual trigger and a Set node, for instances where the Form Trigger is not allowed |
| `workflows/02_rag_chat.json` | Chat → AI agent with PGVector as a retrieval tool |
| `workflows/03_retrieval_probe.json` | Raw top-k search with and without a metadata filter, no LLM |
| `sql/00_setup_project_roles.sql` | Create one DB role + one schema per project (run as the admin role) |
| `sql/01_inspect_vector_store.sql` | What the node wrote: location, owner, column type, chunks per document, the node's own search query, plan, grants, connections |
| `sql/02_isolation_tests.sql` | Access tests between two DB roles, with expected results |
| `sql/03_cleanup.sql` | Remove the demo data |
| `sample-docs/*.txt` | Two made-up handbooks, each with a unique canary passphrase |
| `SCREENSHOTS.md`, `images/` | List of the screenshots referenced in the guides (📸 placeholders) |

Workflows use the node versions of **n8n 2.44.x** (PGVector 1.3, Default Data Loader 1.1, Form Trigger 2.6, Chat Trigger 1.5, AI Agent 3.1). They contain no credentials: n8n asks for them after import.

## Placeholders

Replace these with your own values.

| Placeholder | Meaning | Where |
|---|---|---|
| `<llm-base-url>` | Base URL of your OpenAI-compatible API | workflow 00 (HTTP node); OpenAI-type credential |
| `<embedding-model>` | Embedding model id | workflows 01, 02, 03 |
| `<chat-model>` | Chat model id | workflow 02 |
| `<user-2-email>` | Email of test user U2 | workflow 03 |
| `<usecase-db>` | Database with pgvector | SQL 02 |
| `<app-db>` | n8n's own database | SQL 02 |
| `<db-host>`, `<port>` | Database host and port | SQL 02 (connection test) |
| `<db-role-1>`, `<db-role-2>` | DB roles of project 1 and project 2 | SQL 02 |
| `<proj1-schema>`, `<proj2-schema>` | Schemas of project 1 and project 2 | SQL 02 |
| `<user-email>` | User whose chunks to filter | SQL 01 (query 6) |
| `<demo-tag>` | Tag typed in the ingest form, e.g. `demo-1` | SQL 03 |

The demo table is `demo_rag_vectors` and is created in the first schema of the role's `search_path`. Rename it in the PGVector nodes and the SQL if you like.

## Tested so far

- Node behaviour read from the published packages: `@n8n/n8n-nodes-langchain` 2.44.3, `n8n-nodes-base` 2.44.3, `@n8n/ai-utilities` 0.37.3, `@langchain/community` 1.1.27.
- The node's SQL, the inspect queries and the access tests were run on PostgreSQL 16.15 + pgvector 0.6.0, with grants like the onboarding SQL in the rls-guide.
- Run end to end on n8n 2.44.5 + PostgreSQL 17.12 + pgvector 0.8.7 with an OpenAI-compatible LiteLLM gateway: role setup, preflight, ingestion (01b) and inspection. Findings are in section 10 of the guides.
- Embeddings nodes need **Encoding Format = Float** (set in the workflow files); without it the gateway's vectors were decoded as zeros.
