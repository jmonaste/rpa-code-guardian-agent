# n8n + PostgreSQL/pgvector: data access, onboarding and row-level security

An illustrated design guide for connecting **n8n** workflows (RAG, AI agents, chat memory) to a shared **PostgreSQL + pgvector** database in an enterprise setting, without giving business users personal database accounts.

It covers:

- **Isolation per n8n project**: one credential, one DB role and one schema per project, with `search_path` so the PGVector node works unchanged.
- **The three gates** every query passes (CONNECT, GRANT, RLS) and what happens when each one says no.
- **Connecting n8n in queue mode**: TLS and the CA bundle in every worker, connection budgets.
- **Onboarding and offboarding** a project, with an SQL template.
- **Row-level security**: when you need it, and why an approximate vector index can return fewer results than requested.
- **Data scopes** (*mine*, *shared by me*, *for everyone*) and why the **workflow must be separated from the data**.
- **Who is the caller?** Project identity versus person identity, and what each option needs.
- **How PostgreSQL organises things**: instance, databases, schemas, objects and extensions, and why project roles need `USAGE` on the schema holding the `vector` type.
- **Credential lifecycle**: why the platform team creates credentials, automating it through the n8n public API, personal workflows, rotation (two logins per group role, or external secrets) and automated offboarding.
- **Creating roles without a DBA for every project**: request per role, `CREATEROLE`, a pre-created role pool, or a role "vending" function.
- **Metadata management** with a dataset registry as the single source of truth, and a **tested** SQL implementation of the three scopes with RLS.
- **Gate 3 (RLS) implementation and operations**: how PostgreSQL applies RLS, roles and who uses them, step-by-step implementation, performance, a day-to-day runbook (registration, sharing, reclassification, retention purge, access reviews, health checks, change management, incident kill switch) and common mistakes. Backed by tested operations SQL and an automated 21-check test suite.
- **Building a custom node** (appendix): platform sub-workflow as a tool, a programmatic node with its own credential type, or a vector store sub-node; getting a **verified** user identity from a signed token; delivery in a restricted environment. Includes a type-checked node sketch and a tested SQL contract.

> Design proposal for discussion. Generic example: hosts, names and organisation details are placeholders.
>
> **Target: PostgreSQL 15.** All SQL was tested on PostgreSQL 15.20 with pgvector 0.8.0, with a platform admin **without** `CREATEROLE`, and also on PostgreSQL 16 with pgvector 0.6. On PostgreSQL 15 the DB team creates roles; the platform manages memberships through `ADMIN OPTION`, and each login sets its own password and `search_path`.

## Contents

| Path | What |
|---|---|
| `n8n-pgvector-rls-guide.pdf` | Illustrated guide (with references), printed from the English MkDocs page (2 December 2026; the Markdown page is newer) |
| `diagrams/*.mmd` | The figures as Mermaid sources |
| `mkdocs/n8n-data-access-options.md` | **Start here**: requirements, implementation options and restrictions on one page (also in Spanish: `n8n-acceso-datos-opciones.md`) |
| `sql/demo_session_variable_bypass.sql` | One-minute demo: why free SQL breaks RLS based on a session variable |
| `sql/rag_onboarding_template.sql` | Project onboarding SQL with `<placeholders>`, split into DB team / platform / each login (PostgreSQL 15) |
| `sql/dataset_registry_rls.sql` | Tested dataset registry with RLS (mine / shared / public) |
| `sql/dataset_registry_ops.sql` | Operations: audit trail, loader stamp, auditor and maintainer roles, access matrix, health checks, kill switch |
| `sql/tests/run_rls_tests.sh` | Automated RLS test suite (21 checks) for CI and after every change |
| `custom-node-sketch/` | Custom n8n node sketch (TypeScript + SQL contract + Dockerfile) for approach 2 of the appendix |
| `mkdocs/` | The guide as one Markdown page (English and Spanish) with inline Mermaid, ready for MkDocs Material |

## Diagrams

| File | Figure |
|---|---|
| `01_big_picture.mmd` | One project = one credential = one DB role = one schema |
| `02_three_gates.mmd` | CONNECT → GRANT → RLS |
| `03_queue_mode_connection.mmd` | main and workers connecting over TLS |
| `04_rls_fewer_results.mmd` | HNSW picks first, RLS filters after |
| `05_data_scopes.mmd` | Mine, shared by me, for everyone |
| `06_workflow_vs_data.mmd` | Sharing a workflow with vs. without its credential |
| `07_caller_options.mmd` | Project as caller vs. person as caller |
| `08_postgresql_structure.mmd` | Instance, databases, schemas and objects |

Render them on GitHub by pasting into a `mermaid` code block, or locally with `npx @mermaid-js/mermaid-cli -i file.mmd -o file.svg`.

## References

Official documentation the guide relies on (numbers match the `[n]` markers in the PDF):

1. [n8n — Share credentials securely](https://docs.n8n.io/administer/manage-credentials/share-credentials-securely)
2. [n8n — Share workflows with others](https://docs.n8n.io/build/manage-workflows/share-with-others)
3. [n8n — Use personal credentials in projects](https://docs.n8n.io/administer/manage-credentials/use-personal-credentials-in-projects)
4. [n8n — End-user credentials](https://docs.n8n.io/administer/manage-credentials/end-user-credentials)
5. [n8n — PGVector Vector Store node](https://docs.n8n.io/integrations/builtin/cluster-nodes/root-nodes/n8n-nodes-langchain.vectorstorepgvector/)
6. [n8n — Queue mode](https://docs.n8n.io/hosting/scaling/queue-mode/)
7. [PostgreSQL — Row Security Policies](https://www.postgresql.org/docs/current/ddl-rowsecurity.html)
8. [PostgreSQL — CREATE POLICY](https://www.postgresql.org/docs/current/sql-createpolicy.html)
9. [PostgreSQL — Schemas and the search path](https://www.postgresql.org/docs/current/ddl-schemas.html)
10. [PostgreSQL — Privileges](https://www.postgresql.org/docs/current/ddl-priv.html)
11. [PostgreSQL 16 release notes — CREATEROLE restrictions](https://www.postgresql.org/docs/16/release-16.html)
12. [PostgreSQL — CREATE FUNCTION (SECURITY DEFINER)](https://www.postgresql.org/docs/current/sql-createfunction.html)
13. [pgvector README](https://github.com/pgvector/pgvector)
14. [n8n — Role types (RBAC)](https://docs.n8n.io/user-management/rbac/role-types/)
15. [n8n — Public API: credentials](https://docs.n8n.io/connect/n8n-api/credential)
16. [n8n — External secrets](https://docs.n8n.io/external-secrets/)
17. [PostgreSQL — Role membership](https://www.postgresql.org/docs/current/role-membership.html)
18. [PostgreSQL — ALTER ROLE](https://www.postgresql.org/docs/current/sql-alterrole.html)
19. [n8n — Built-in metadata variables](https://docs.n8n.io/build/code-in-n8n/use-built-in-shortcuts/n8n-metadata/)
20. [n8n — Using the n8n-node tool](https://docs.n8n.io/connect/create-nodes/build-your-node/using-the-n8n-node-tool)
21. [n8n — Tutorial: build a programmatic-style node](https://docs.n8n.io/connect/create-nodes/build-your-node/tutorial-build-a-programmatic-style-node)
22. [LangChain JS — Custom vector stores](https://js.langchain.com/docs/modules/data_connection/vectorstores/custom)
23. [n8n community — Custom AI tool (`usableAsTool`)](https://community.n8n.io/t/custom-ai-tool/81925) *(community source)*
24. [n8n-nodes-mcp — README](https://github.com/nerding-io/n8n-nodes-mcp) *(community source)*
25. [n8n community — Getting authentication data from the Chat Trigger](https://community.n8n.io/t/getting-authentication-data-from-chat-trigger-node/194016) *(community source)*
26. [n8n — Workflow settings](https://docs.n8n.io/workflows/settings/)
27. [n8n — Install private nodes](https://docs.n8n.io/connect/create-nodes/deploy-your-node/install-private-nodes)
28. [PostgreSQL — CREATE VIEW (`security_invoker`)](https://www.postgresql.org/docs/current/sql-createview.html)

n8n behaviour can differ between versions; verify on the version you run.
