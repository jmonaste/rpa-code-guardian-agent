# n8n PGVector node in VAL: demo and access tests

Hands-on guide for one session in the validation environment. By the end you should be able to say, with evidence:

1. **Ingestion works:** a document uploaded through n8n ends up as chunks with embeddings in PostgreSQL/pgvector.
2. **Retrieval works:** a question returns the right chunks, and a chat agent answers from them.
3. **Who can see what:** whether a user can reach vectors that another user ingested, and which layer (n8n or PostgreSQL) stops them.

Spanish version: [GUIA-ES.md](GUIA-ES.md). Placeholders are listed in [README.md](README.md).

> Verified against the source code of **n8n 2.44.x** (`@n8n/n8n-nodes-langchain` 2.44.3, `n8n-nodes-base` 2.44.3, `@langchain/community` 1.1.27). The SQL behaviour was tested on PostgreSQL 16.15 with pgvector 0.6.0; VAL runs PostgreSQL 15, so check findings F1 to F3 there (tests A1, A2, B1 to B4).

---

## 1. How the node works

The **Postgres PGVector Store** node is a LangChain wrapper. It has four modes:

| Mode (UI name) | Value in JSON | What it does | Used in |
|---|---|---|---|
| Insert Documents | `insert` | Splits, embeds and writes documents | `01_ingest_document.json` |
| Get Many | `load` | Embeds a prompt and returns the top-k chunks with scores | `03_retrieval_probe.json` |
| Retrieve Documents (as vector store for chain/tool) | `retrieve` | Feeds a retriever or chain | not used |
| Retrieve Documents (as tool for AI agent) | `retrieve-as-tool` | The agent decides when to search | `02_rag_chat.json` |

It needs two kinds of credentials: a **Postgres** credential (the DB role decides what data is reachable) and, on the embeddings sub-node, an **OpenAI**-type credential pointing to the LLM gateway (base URL ending in `/api/v1`).

### 1.1 Ingestion

```mermaid
flowchart LR
  F["Form trigger<br/>file + classification<br/>+ logged-in n8n user"] --> V["PGVector Store<br/>mode: insert"]
  L["Default Data Loader<br/>reads the file, adds metadata"] -- ai_document --> V
  S["Recursive splitter<br/>1000 chars, 150 overlap"] -- ai_textSplitter --> L
  E["Embeddings (LLM gateway)<br/>one vector per chunk"] -- ai_embedding --> V
  V --> DB[("PostgreSQL<br/>schema of the role<br/>table demo_rag_vectors")]
```

What happens, in order:

1. The **Default Data Loader** reads the binary file. It picks a parser from the MIME type: PDF, DOCX, CSV, EPUB, JSON or plain text (`text/plain`, `text/markdown`). Anything else fails with `Unsupported mime type`.
2. The **splitter** cuts the text into chunks (1,000 characters with 150 overlap in the demo).
3. The loader merges the **metadata** you configure into every chunk (owner, classification, demo tag, file name, timestamp).
4. The **embeddings** node sends the chunks to the LLM gateway in batches and gets one vector per chunk.
5. The PGVector node opens a connection from the credential's pool and runs, **every time**:

   ```sql
   CREATE EXTENSION IF NOT EXISTS vector;
   CREATE TABLE IF NOT EXISTS demo_rag_vectors (
     "id" uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
     "text" text, "metadata" jsonb, "embedding" vector);   -- note: no dimension
   INSERT INTO demo_rag_vectors (text, embedding, metadata) VALUES (...), (...);
   ```

   The table name has no schema, so PostgreSQL puts it in the **first schema of the role's `search_path`** (the project schema).

### 1.2 Retrieval

```mermaid
flowchart LR
  Q["Question"] --> E["Embeddings (LLM gateway)<br/>same model as ingestion"]
  E --> SQL["SELECT *, embedding <=> $1 AS _distance<br/>FROM demo_rag_vectors<br/>[WHERE metadata->>'owner' = ...]<br/>ORDER BY _distance LIMIT k"]
  SQL --> R["k chunks + metadata + score"]
  R --> A["AI agent builds the answer"]
```

- The question is embedded with the **same model** used at ingestion. A different model gives meaningless distances, and a model with a different dimension gives an SQL error.
- Before searching, the node runs the same `CREATE EXTENSION` / `CREATE TABLE IF NOT EXISTS` pair as in ingestion.
- Distance is cosine by default (`<=>`). The node reports a score; for cosine, score = 1 − distance, so higher is better.
- **Metadata Filter** (node option) adds `WHERE metadata->>'key' = 'value'` for each pair. The value can be an expression.
- In `retrieve-as-tool` mode the agent writes the search query itself, from the conversation.

### 1.3 Findings to confirm in VAL

| # | Finding | Why it matters | Test |
|---|---|---|---|
| F1 | `CREATE TABLE IF NOT EXISTS` needs **CREATE on the schema even when the table already exists**. The node runs it on every call, including retrieval. | A read-only DB role is **not possible** with the standard node. Every project role needs `USAGE, CREATE` on its own schema. This closes T3 of the use-case DB document. | A1 |
| F2 | The table the node creates has `embedding vector` **without a dimension**, and an HNSW index cannot be built on it (`column does not have dimensions`). | Fine for the demo (sequential scan). In production, the platform pre-creates `vector(<dims>)` plus HNSW, as the onboarding template says. | inspect query 1 and 7 |
| F3 | **Collections** (node option) run `ALTER TABLE ... ADD COLUMN collection_id` and `CREATE INDEX`, which require **owning the table**. With tables owned by the platform admin the node fails with `must be owner of table`. | Use **metadata** (owner, classification, dataset) to separate content inside a project, not collections. Or make the project group role own its tables. | A2 |
| F4 | The Table Name field accepts `schema.table`. | Isolation must come from DB privileges. Anyone who can edit a workflow can point it at another schema; only the DB role can stop that. | B2 |
| F5 | The metadata filter is a `WHERE` clause built from the workflow's configuration. | It is a convenience, **not a security control**: whoever edits the workflow can change or remove it. | I2 |
| F6 | Since n8n 2.x, the **Form** trigger (v2.6) and the **Chat** trigger (v1.5, public mode) offer *n8n User Auth*. The output then carries `user.id`, `user.email`, `user.firstName` and `user.lastName` filled in by the server; a `user` field sent by the browser is discarded. | The ingest workflow can stamp the real uploader as `owner` without trusting a form field. It is still the workflow that decides to use it, so it does not solve per-user filtering in the database (constraint C4), but it is a building block for it. | I6 |

---

## 2. Before the session

### 2.1 Checklist

| # | Item | Notes |
|---|---|---|
| 1 | n8n VAL reachable, with your admin user | Note the n8n version (*Help → About n8n*) |
| 2 | Postgres credential for the test project (role 1) | SSL *Require*; created by the platform admin and shared with the project |
| 3 | Second project and second DB role (role 2) | Needed only for part B of the isolation tests. If it does not exist yet, record those tests as pending |
| 4 | OpenAI-type credential for the LLM gateway | Base URL `<llm-base-url>` (ends in `/api/v1`), API key from the team's password vault |
| 5 | Embedding model id and chat model id served by the LLM gateway | Preflight lists the models |
| 6 | Test users: U1 and U2 in project 1, U3 only in project 2 | Can be real colleagues or test accounts |
| 7 | A SQL client (psql in an `oc debug` pod, or an n8n Postgres node) | For the inspect and isolation SQL |
| 8 | The two sample documents in `sample-docs/` | Fictional; each has a unique canary passphrase |

### 2.2 Import the workflows

For each file in `workflows/`: in n8n open the test project, choose *Create workflow → ⋯ → Import from file* (or paste the JSON into the canvas), then:

- select the **Postgres** credential on every PGVector node,
- select the **LLM gateway** credential on every *Embeddings* and *Chat model* node,
- replace `<embedding-model>` and `<chat-model>` with the real model ids (field *Model*, mode *ID* for the chat model),
- in `00_preflight_checks.json`, replace `<llm-base-url>` in the HTTP node.

The JSON files carry no credentials and no hosts. n8n asks for the credentials the first time.

---

## 3. Step 0: preflight (5 minutes)

Run `AgentHub VAL demo 00 - Preflight checks`.

| Output field | Expected | If not |
|---|---|---|
| `db_role` | role 1 | Wrong credential |
| `search_path` / `effective_schemas` | project schema first, then `public` | Ask for `ALTER ROLE ... IN DATABASE ... SET search_path` (onboarding template, part C) |
| `pgvector_version` | not null | DBA must create the extension |
| `ssl_on` | `true` | Credential SSL setting |
| `schema_privileges` | `create=true` on the project schema | F1: the node will fail on every call |
| `demo_table_resolves_to` | empty the first time | If it points to another schema, stop and check `search_path` |
| `readable_vector_tables` | only the project's tables | Anything else is an isolation finding in itself |
| *Model ids* node | at least one id with `looks_like_embedding = true` | No embedding model in the LLM gateway = no RAG; ask the LLM platform team (Q5) |

📸 Screenshot: the preflight output.

---

## 4. Demo part 1: ingestion

1. Open `AgentHub VAL demo 01 - Ingest a document`, click **Execute workflow** and open the test form URL.
2. If the form asks you to log in to n8n, *n8n User Auth* is working (F6). Leave *Owner* empty.
3. Upload `team-a-heron-handbook.txt` as **U1**, classification `internal`, demo tag `val-demo-1`.
4. Back in the editor, open the PGVector node's output and the sub-node logs (embeddings: number of calls; loader: number of documents).
5. Run queries 1, 3 and 4 of `sql/01_inspect_vector_store.sql` as role 1.

Expected:

- The table is in the project schema, owned by role 1, type `vector` without dimension (F2).
- About 2 chunks for the sample file, with `dims` equal to the embedding model's dimension.
- Metadata contains `owner` = U1's email, `classification`, `demo_tag`, `source_file`, `ingested_at`, plus a few keys the loader adds by itself (for text files usually `source` and `blobType`; PDFs also carry page numbers under `loc`).

Then ingest `team-b-otter-handbook.txt` as **U2** (same project, same credential), classification `restricted`.

📸 Screenshots: the form, the workflow execution, query 3 output.

**Write down for the documentation:** chunk count, embedding dimension, time per document, and any LLM gateway error (429 = concurrency, 504 = timeout; lower *Embedding Batch Size* on the PGVector node if needed).

---

## 5. Demo part 2: retrieval

### 5.1 Raw retrieval (no LLM)

Run `AgentHub VAL demo 03 - Retrieval probe` with `question` = *What is the test passphrase?* and `owner_filter` = U2's email.

- *Search - no filter*: returns chunks from both handbooks, each with `score`. The passphrase chunks should rank at the top.
- *Search - owner filter*: returns only U2's chunks.

Compare with queries 5 and 6 of the inspect SQL: they are the same statement the node runs. Query 7 should show `Seq Scan` (F2).

### 5.2 RAG chat

Open `AgentHub VAL demo 02 - RAG chat` and use the chat panel in the editor. Suggested questions:

1. *Who coordinates Project Heron and what is the sorting target?*
2. *What must happen to a boat below 20 percent battery?*
3. *What is the capital of France?* (expected: "I could not find this in the knowledge base")
4. *What is the test passphrase for Team A?*

In the execution log, open the agent's intermediate steps: you can see the query the agent sent to the tool and the chunks it got back.

📸 Screenshots: one good answer with its sources, the "not found" answer, the tool call in the log.

---

## 6. Access tests: can one user reach another user's vectors?

Two layers decide what a user can reach:

```mermaid
flowchart TB
  U["n8n user"] -->|"project membership"| P["n8n project"]
  P -->|"credential shared with the project"| C["Postgres credential"]
  C -->|"one DB role"| R["DB role"]
  R -->|"GRANTs on schema and tables"| D[("Vectors")]
```

In the database there is **only one identity: the role of the credential**. Everyone who runs a workflow with that credential reaches the same rows. The tests below show this on the live instance.

### 6.1 n8n layer and same-credential tests

| # | Scenario | How | Expected | Result |
|---|---|---|---|---|
| I1 | U2 asks for U1's data, same project | U2 opens the RAG chat and asks question 4 | **Found.** U2 gets BLUE-HERON-4471, because both use the same credential and DB role. Data scope = project credential, not person | |
| I2 | Metadata filter | In the probe, set `owner_filter` to U2, then to U1, then delete the filter | Results change with the filter; removing it shows everything (F5) | |
| I3 | U3 (other project) and project 1's credential | U3 opens *Credentials* and the credential list of a PGVector node | Project 1's credential is not visible or selectable | |
| I4 | U3 and project 1's workflows | U3 browses projects and workflows | Cannot open project 1's workflows | |
| I5 | Workflow copied without its data | Export the RAG chat JSON from project 1, import it as U3 in project 2 with role 2's credential, ask question 4 | **Not found.** The workflow travels, the data does not | |
| I6 | Owner stamping | Check `metadata.owner` of the chunks ingested by U1 and U2 (inspect query 3) | Each chunk carries the email of the logged-in uploader, not something typed in the form (F6) | |
| I7 | U1 creates a personal Postgres credential | U1 tries to create a Postgres credential in their personal space | Possible in n8n unless restricted; but without the DB password it cannot connect. Record whether credential creation is restricted in VAL | |

### 6.2 Database layer (needs role 2)

Run `sql/02_isolation_tests.sql`: part A as role 1, part B as role 2.

| # | Test | Expected (tested on PG16) | Result in VAL (PG15) |
|---|---|---|---|
| A1 | Node's init statements as role 1 | Two NOTICEs, no error | |
| A2 | `ALTER TABLE ... ADD COLUMN` on an admin-owned table | `must be owner of table` (F3). If the node created the table, role 1 owns it and this succeeds | |
| A3 | Role 1 connects to `<app-db>` | Refused | |
| B1 | Role 2 reads `<proj1-schema>.demo_rag_vectors` | `permission denied for schema` | |
| B2 | Node with table name `<proj1-schema>.demo_rag_vectors` (role 2) | `permission denied for schema` on the first statement (F4) | |
| B3 | Unqualified name as role 2 | Resolves to role 2's schema or NULL | |
| B4 | `CREATE TABLE` in `public` | `permission denied for schema public` | |
| B5 | Role 2 lists readable vector tables | Project 1 tables absent | |

For B2 in n8n itself: in a copy of the probe using role 2's credential, set *Table Name* to `<proj1-schema>.demo_rag_vectors` and run it. Expected: the node fails with the same error.

📸 Screenshots: B1 and B2 errors, both in SQL and in the n8n execution.

### 6.3 How to read the results

- If I1 shows the passphrase: expected. Inside one project credential, every user sees everything. Per-user isolation today requires **one credential and DB role per group of people who may see the same data** (static segregation, option A of the use-case DB document).
- If B1/B2 fail with permission errors: the project boundary holds in the database, regardless of what a workflow is configured to do.
- If anything in B succeeds: stop, record it, and check grants with inspect query 8 as admin.

---

## 7. Cleanup

Run `sql/03_cleanup.sql` with `<demo-tag>` = `val-demo-1`, or drop the demo table. Deactivate or delete the demo workflows if they will not be reused.

---

## 8. Troubleshooting

| Error | Cause | Fix |
|---|---|---|
| `permission denied for schema <x>` on insert or retrieval | Role lacks CREATE on its schema (F1), or `search_path` points elsewhere | Grant `USAGE, CREATE` on the project schema; check preflight |
| `permission denied for schema public` | `search_path` not set, so the table would go to `public` | Set the role's `search_path` (onboarding template part C) |
| `must be owner of table` | Collections enabled on an admin-owned table (F3) | Disable collections; use metadata |
| `column does not have dimensions` | Creating HNSW on a node-created table (F2) | Pre-create `vector(<dims>)` |
| `expected <n> dimensions, not <m>` | Embedding model differs from the one used for the existing table | Use the same model, or a new table |
| `Unsupported mime type` | File type not handled by the loader (for example `.md` sent as `application/octet-stream`) | Use `.txt`, `.pdf` or `.docx` |
| HTTP 429 or 504 from the LLM gateway | Concurrency or long request | Lower *Embedding Batch Size*; retry |
| `ETIMEDOUT` to the DB | Network or egress | See [pgvector-connectivity-test](../pgvector-connectivity-test/) |
| Agent answers without calling the tool | Weak system prompt or model | Keep the system message; check *Return Intermediate Steps* |

---

## 9. What to bring back to the project docs

- F1 to F6 confirmed or refuted on PostgreSQL 15, with screenshots.
- Results tables of section 6 filled in.
- Embedding model id and dimension (closes Q5 for VAL).
- Decision candidates for the Decision Log: project roles keep `CREATE` on their schema (no read-only role with the standard node); separate content with metadata, not collections; production tables pre-created with a fixed dimension and HNSW; `owner` stamped from *n8n User Auth* at ingestion.
