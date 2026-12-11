# The n8n PGVector node, hands-on

A practical walkthrough of the **Postgres PGVector Store** node in n8n: what it actually does when you ingest a document, what it runs when you ask a question, and what decides whether one user can read another user's vectors.

You will:

1. **Ingest** a document and look at the rows it creates in PostgreSQL.
2. **Retrieve**: run a raw similarity search, then chat with an AI agent that uses the vector store as a tool.
3. **Test access**: check whether a user can reach vectors uploaded by someone else, and which layer (n8n or PostgreSQL) stops them.

Spanish version: [GUIA-ES.md](GUIA-ES.md). Placeholders are listed in the [README](README.md).

> Based on the source code of **n8n 2.44.x** (`@n8n/n8n-nodes-langchain` 2.44.3, `n8n-nodes-base` 2.44.3, `@langchain/community` 1.1.27), and run end to end on **n8n 2.44.5 + PostgreSQL 17.12 + pgvector 0.8.7** with an OpenAI-compatible LiteLLM gateway. Problems found during that run and their fixes are in the steps below and in [section 10](#10-field-notes-from-a-real-run).

---

## 1. How the node works

The node is a wrapper around LangChain's `PGVectorStore`. It has four modes:

| Mode (UI name) | Value in JSON | What it does | Demo workflow |
|---|---|---|---|
| Insert Documents | `insert` | Splits, embeds and writes documents | `01_ingest_document.json` |
| Get Many | `load` | Embeds a prompt and returns the top-k chunks with scores | `03_retrieval_probe.json` |
| Retrieve Documents (as vector store for chain/tool) | `retrieve` | Feeds a retriever or chain | not used |
| Retrieve Documents (as tool for AI agent) | `retrieve-as-tool` | Lets an agent decide when to search | `02_rag_chat.json` |

You need two credentials: a **Postgres** credential (its DB role decides which data is reachable) and, on the embeddings sub-node, an **OpenAI**-type credential. Any OpenAI-compatible API works (OpenAI, Azure OpenAI, LiteLLM, vLLM, Ollama...): set its base URL in the credential.

### 1.1 Ingestion

```mermaid
flowchart LR
  F["Form trigger<br/>file + classification<br/>+ logged-in n8n user"] --> V["PGVector Store<br/>mode: insert"]
  L["Default Data Loader<br/>reads the file, adds metadata"] -- ai_document --> V
  S["Recursive splitter<br/>1000 chars, 150 overlap"] -- ai_textSplitter --> L
  E["Embeddings<br/>one vector per chunk"] -- ai_embedding --> V
  V --> DB[("PostgreSQL<br/>schema of the role<br/>table demo_rag_vectors")]
```

Step by step:

1. The **Default Data Loader** reads the binary file and picks a parser from the MIME type: PDF, DOCX, CSV, EPUB, JSON or plain text (`text/plain`, `text/markdown`). Anything else fails with `Unsupported mime type`.
2. The **splitter** cuts the text into chunks (1,000 characters with 150 overlap here).
3. The loader adds your **metadata** to every chunk (owner, classification, demo tag, file name, timestamp).
4. The **embeddings** node sends the chunks to the model in batches and gets one vector per chunk.
5. The PGVector node takes a connection from the credential's pool and runs, **every time**:

   ```sql
   CREATE EXTENSION IF NOT EXISTS vector;
   CREATE TABLE IF NOT EXISTS demo_rag_vectors (
     "id" uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
     "text" text, "metadata" jsonb, "embedding" vector);   -- note: no dimension
   INSERT INTO demo_rag_vectors (text, embedding, metadata) VALUES (...), (...);
   ```

   The table name has no schema, so PostgreSQL creates it in the **first schema of the role's `search_path`**.

### 1.2 Retrieval

```mermaid
flowchart LR
  Q["Question"] --> E["Embeddings<br/>same model as ingestion"]
  E --> SQL["SELECT *, embedding <=> $1 AS _distance<br/>FROM demo_rag_vectors<br/>[WHERE metadata->>'owner' = ...]<br/>ORDER BY _distance LIMIT k"]
  SQL --> R["k chunks + metadata + score"]
  R --> A["AI agent writes the answer"]
```

- The question is embedded with the **same model** used at ingestion. Another model gives meaningless distances; a different dimension gives an SQL error.
- Before searching, the node runs the same `CREATE EXTENSION` / `CREATE TABLE IF NOT EXISTS` pair.
- Default distance is cosine (`<=>`). The node returns a score; for cosine, score = 1 − distance, so higher is better.
- **Metadata Filter** (node option) adds `WHERE metadata->>'key' = 'value'` for each pair. Values can be expressions.
- In `retrieve-as-tool` mode the agent writes the search query itself, based on the conversation.

### 1.3 Things worth knowing

| # | Note | Why it matters | Test |
|---|---|---|---|
| N1 | `CREATE TABLE IF NOT EXISTS` requires **CREATE on the schema even when the table already exists**, and the node runs it on every call, retrieval included. | A read-only DB role does **not** work with the standard node. The role needs `USAGE, CREATE` on its schema. | A1 |
| N2 | The table the node creates has `embedding vector` **without a dimension**, and HNSW cannot index it (`column does not have dimensions`). | Fine for a demo (sequential scan). For real volumes, create the table yourself as `vector(<dims>)` with an HNSW index. | inspect queries 1 and 7 |
| N3 | **Collections** (node option) run `ALTER TABLE ... ADD COLUMN collection_id` and `CREATE INDEX`, which require **owning the table**. If another role owns it, the node fails with `must be owner of table`. | Use **metadata** (owner, classification, dataset) to separate content, or let the role that uses the table own it. | A2 |
| N4 | Table Name accepts `schema.table`. | Isolation has to come from DB privileges: anyone editing a workflow can point it at another schema, and only the DB role can stop that. | B2 |
| N5 | The metadata filter is a `WHERE` clause built from the workflow's settings. | Handy, but **not a security control**: whoever edits the workflow can change or remove it. | I2 |
| N6 | The **Form** trigger (v2.6) and the **Chat** trigger (v1.5, public mode) support *n8n User Auth*. Their output then includes `user.id`, `user.email`, `user.firstName` and `user.lastName`, set by the server; a `user` field sent by the browser is dropped. | The ingest workflow can stamp the real uploader as `owner` without trusting a form field. The database still only sees the credential's role, so this does not give per-user filtering in PostgreSQL on its own. | I6 |

---

## 2. Setup

### 2.1 What you need

| # | Item | Notes |
|---|---|---|
| 1 | An n8n instance (2.44.x or close) with an admin user | Check the version in *Help → About n8n* |
| 2 | PostgreSQL with the `vector` extension, and a Postgres credential in n8n (role 1) | SSL on if your server supports it |
| 3 | A second n8n project with its own credential and DB role (role 2) | Only for part B of the access tests |
| 4 | An OpenAI-type credential | Base URL `<llm-base-url>` and API key |
| 5 | An embedding model id and a chat model id | The preflight workflow lists the models |
| 6 | Three users: U1 and U2 in project 1, U3 only in project 2 | Test accounts are fine |
| 7 | A SQL client (psql, DBeaver, or an n8n Postgres node) | For the inspect and access-test SQL |
| 8 | The two files in `sample-docs/` | Fictional; each one has a unique "canary" passphrase |

### 2.2 One DB role and one schema per project

Don't run the demo with the database owner or any admin login. Create a dedicated role and schema for each n8n project with [`sql/00_setup_project_roles.sql`](sql/00_setup_project_roles.sql), run as the admin role (it needs `CREATEROLE`). Each project role ends up with:

| Schema | USAGE | CREATE | Why |
|---|---|---|---|
| its own (`demo1`) | yes | yes | The node creates and uses its table here (N1) |
| `public` | yes | **no** | Gives access to the `vector` type, operators and functions; nothing can be created here |
| other projects' schemas (`demo2`) | no | no | Invisible: this is the boundary between projects |

`search_path` is `<own schema>, public`. Keep `public` in it: without it the node fails with `type "vector" does not exist`.

#### Why USAGE on `public` is fine

The extension was installed in `public`, so every role that uses pgvector needs USAGE there. USAGE on a schema only lets a role look up objects in it (names, types, functions). It **does not** give access to table data: reading a table still needs `SELECT` granted on that table, and project roles get none in `public`.

What matters is how `public` is used:

- **CREATE stays off** for project roles (`public` has no CREATE for `PUBLIC` by default since PostgreSQL 15). That stops projects from leaving tables in a shared place.
- **Keep no data in `public`.** Only the extension lives there.

#### Optional hardening: a dedicated schema for extensions

To take `public` out of the picture, move the extension to its own schema and close `public`:

```sql
CREATE SCHEMA extensions;
ALTER EXTENSION vector SET SCHEMA extensions;   -- extension owner (DBA / superuser) only
GRANT USAGE ON SCHEMA extensions TO rag_demo1, rag_demo2;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
ALTER ROLE rag_demo1 IN DATABASE <db> SET search_path = demo1, extensions;
ALTER ROLE rag_demo2 IN DATABASE <db> SET search_path = demo2, extensions;
```

`ALTER EXTENSION ... SET SCHEMA` can only be run by the extension's owner, usually whoever installed it, not a delegated admin role. Existing `vector` columns keep working after the move; roles just need the new schema in their `search_path`.

> 📸 **Screenshot:** Output of step 6 of `00_setup_project_roles.sql` (roles, connection limit, search_path) → `images/01-setup-roles-check.png`

### 2.3 Import the workflows

For each file in `workflows/`: open the project in n8n, *Create workflow → ⋯ → Import from file* (or paste the JSON into the canvas), then:

- select the **Postgres** credential on every PGVector node,
- select the **OpenAI-type** credential on every *Embeddings* and *Chat model* node,
- replace `<embedding-model>` and `<chat-model>` with real model ids (field *Model*; mode *ID* for the chat model),
- in `00_preflight_checks.json`, replace `<llm-base-url>` in the HTTP node.

The JSON files contain no credentials. n8n asks for them the first time.

**No Form Trigger?** If the imported `01_ingest_document.json` shows its first node as a grey **"?"**, or the node panel says *"No n8n Form Triggers available"* when you search for `form`, your instance excludes `n8n-nodes-base.formTrigger` (allowed-node list, `NODES_EXCLUDE` / `NODES_INCLUDE`). Use **`01b_ingest_document_manual.json`** instead: a manual trigger plus an *Edit Fields (Set)* node where you paste the document text. Everything else is the same, except that the owner comes from a typed field instead of the logged-in user, so test I6 can't be run.

> 📸 **Screenshot:** Node panel: no n8n Form Triggers available → `images/02-form-trigger-missing.png`

### 2.4 Connect the embeddings to an OpenAI-compatible API

> 📸 **Screenshot:** OpenAI-type credential with the Base URL of the OpenAI-compatible API → `images/03a-openai-credential.png`

1. On any *Embeddings* node, **Credential → Create new** (type *OpenAI*):
   - **API Key**: your key.
   - **Base URL**: the API's base URL, e.g. ending in `/v1` or `/api/v1`. No trailing slash, no `/models`.
2. Save. n8n calls `<base>/models` to test it; if it works, the *Model* dropdown lists the models.
3. Pick an **embedding** model, not a chat model. A chat model fails on insert with:
   ```
   400 litellm.BadRequestError: Unmapped LLM provider for this endpoint.
   You passed model=<chat-model> ...
   ```
4. **Options → Add Option → Encoding Format → Float.** Without it the client asks for base64 and some gateways answer in a format it decodes wrongly: the insert "works" but every vector is zeros (see 4.2). The demo workflows already set it.
5. Use the **same** embedding model in every workflow that reads or writes the same table.

> 📸 **Screenshot:** Embeddings node with Encoding Format = Float → `images/03-embeddings-node-options.png`



---

## 3. Step 0: preflight

Run `pgvector demo 00 - Preflight checks`.

| Output field | Expected | If not |
|---|---|---|
| `db_role` | role 1 | Wrong credential |
| `search_path` / `effective_schemas` | your schema first, then `public` | `ALTER ROLE <role> IN DATABASE <db> SET search_path = <schema>, public` |
| `pgvector_version` | not null | Create the extension as a superuser |
| `ssl_on` | `true` | Check the credential's SSL setting |
| `schema_privileges` | `create=true` on your schema | N1: the node will fail on every call |
| `demo_table_resolves_to` | empty the first time | If it points to an unexpected schema, check `search_path` |
| `readable_vector_tables` | only your own tables | Anything else is already an access finding |
| *Model ids* node | at least one id with `looks_like_embedding = true` | No embedding model, no RAG |

What it looked like in the real run (values anonymised). Run with the **database owner** login, the trap is visible: the node would create its table in `public`.

```text
db_role                admin_login              <- don't use this one in workflows
search_path            "$user", public
effective_schemas      {public}
postgres_version       17.12
pgvector_version       0.8.7
ssl_on                 true
schema_privileges      public (usage=true, create=true); other_schema (usage=true, create=true)
readable_vector_tables null
```

Same check with a **project role** created by `sql/00_setup_project_roles.sql`:

```text
db_role                rag_demo1
search_path            demo1, public
effective_schemas      {demo1,public}
schema_privileges      public (usage=true, create=false); other_schema (usage=false, create=false);
                       demo1 (usage=true, create=true); demo2 (usage=false, create=false)
demo_table_resolves_to null
readable_vector_tables null
```

The project role can't see the other project's schema (`demo2`) or unrelated schemas, and can't create anything in `public`.

> 📸 **Screenshot:** Preflight output with the admin login → `images/04-preflight-admin.png`

> 📸 **Screenshot:** Preflight output with a project role → `images/05-preflight-project-role.png`


---

## 4. Ingestion

1. Open `pgvector demo 01 - Ingest a document`, click **Execute workflow** and open the test form URL.
2. If the form asks you to log in to n8n, *n8n User Auth* is working (N6). Leave *Owner* empty.
3. Upload `team-a-heron-handbook.txt` as **U1**, classification `internal`, demo tag `demo-1`.
4. In the editor, look at the PGVector node's output and the sub-node logs (embeddings: number of calls; loader: number of documents).
5. Run queries 1, 3 and 4 of `sql/01_inspect_vector_store.sql` as role 1.

What you should see:

- The table in your schema, owned by role 1, type `vector` without a dimension (N2).
- About 2 chunks for the sample file, with `dims` equal to the embedding model's dimension.
- Metadata with `owner` = U1's email, `classification`, `demo_tag`, `source_file`, `ingested_at`, plus a few keys the loader adds by itself (for text files usually `source` and `blobType`; PDFs also get page numbers under `loc`).

Then ingest `team-b-otter-handbook.txt` as **U2** (same project, same credential), classification `restricted`.

> 📸 **Screenshot:** Ingest workflow executed, all nodes green → `images/06-ingest-execution.png`

### 4.1 With the manual-trigger variant (01b)

In *Upload document*, field names must match **exactly**: `text`, `Classification`, `Demo tag`, `Owner (only if no n8n login)`, `source_file`. A typo doesn't raise an error: the metadata just comes out empty. In the real run, `Classifiction` (missing "a") produced `classification: null`, and a missing Owner field produced `owner: "unknown"`.

The loader is set to *Type of Data = JSON*, *Mode = Load Specific Data*, *Data* = `{{ $json.text }}`.

> 📸 **Screenshot:** Upload document (Set) node with the five fields → `images/07-set-node-fields.png`

### 4.2 Check the vectors, not only the rows

Run query **3b** of `sql/01_inspect_vector_store.sql`. You can paste the whole file into one n8n Postgres node: it returns the results of every statement as consecutive items.

Healthy output (real run, 768-dimension model):

```text
dims   norm                first_values
768    0.9985785129655879  [-0.020996094,0.03540039,-0.015625,-0.032470703,...
768    1.003525188777404   [-0.02734375,0.033203125,0.034179688,-0.02734375,...
```

Broken output, before setting *Encoding Format = Float*:

```text
dims   norm   first_values
192    0      [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,...
```

A wrong dimension, `norm = 0` and `_distance: null` in query 5 all point to the same thing: the embeddings were decoded wrongly. Fix the option, `DROP TABLE demo_rag_vectors;` and ingest again.

With good vectors, query 5 returns `0` for a chunk compared with itself and a larger value (about `0.29` in the run) for the other chunk of the same document.

> 📸 **Screenshot:** Query 3b with healthy vectors → `images/08-inspect-vectors-ok.png`

> 📸 **Screenshot:** Query 3b with all-zero vectors (before the fix) → `images/09-inspect-vectors-zero.png`


Worth noting down: chunk count, embedding dimension, time per document, and any API error (429 = too many concurrent requests, 504 = timeout; lower *Embedding Batch Size* on the PGVector node if it happens).

---

## 5. Retrieval

### 5.1 Raw search (no LLM)

Run `pgvector demo 03 - Retrieval probe` with `question` = *What is the test passphrase?* and `owner_filter` = U2's email.

- *Search - no filter* returns chunks from both handbooks, each with a `score`. The passphrase chunks should be on top.
- *Search - owner filter* returns only U2's chunks.

Compare with queries 5 and 6 of the inspect SQL: it is the same statement the node runs. Query 7 should show `Seq Scan` (N2).

> 📸 **Screenshot:** Retrieval probe: chunks and scores, with and without the owner filter → `images/10-probe-results.png`

### 5.2 RAG chat

Open `pgvector demo 02 - RAG chat` and use the chat panel in the editor. Try:

1. *Who coordinates Project Heron and what is the sorting target?*
2. *What must happen to a boat below 20 percent battery?*
3. *What is the capital of France?* (expected: "I could not find this in the knowledge base")
4. *What is the test passphrase for Team A?*

In the execution log, open the agent's intermediate steps to see the query it sent to the tool and the chunks it got back.

> 📸 **Screenshot:** RAG chat: answer with its sources → `images/11-rag-chat-answer.png`

> 📸 **Screenshot:** RAG chat: "I could not find this in the knowledge base" → `images/12-rag-chat-not-found.png`

> 📸 **Screenshot:** Execution log: the agent's query to the vector store tool → `images/13-agent-tool-call.png`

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

PostgreSQL only ever sees **one identity: the credential's role**. Everyone who runs a workflow with that credential reaches the same rows. The tests below show it.

### 6.1 n8n layer and shared credential

| # | Scenario | How | Expected | Result |
|---|---|---|---|---|
| I1 | U2 asks for U1's data, same project | U2 opens the RAG chat and asks question 4 | **Found.** U2 gets BLUE-HERON-4471: same credential, same DB role. Data is scoped to the credential, not the person | |
| I2 | Metadata filter | In the probe, set `owner_filter` to U2, then U1, then remove it | Results follow the filter; without it you see everything (N5) | |
| I3 | U3 (other project) vs project 1's credential | U3 opens *Credentials* and a PGVector node's credential list | Project 1's credential is not visible or selectable | |
| I4 | U3 vs project 1's workflows | U3 browses projects and workflows | Cannot open project 1's workflows | |
| I5 | Workflow copied without its data | Export the RAG chat from project 1, import it as U3 into project 2 with role 2's credential, ask question 4 | **Not found.** The workflow moves, the data does not | |
| I6 | Owner stamping | Check `metadata.owner` of the chunks from U1 and U2 (inspect query 3) | Each chunk carries the email of the logged-in uploader (N6) | |
| I7 | U1 creates their own Postgres credential | U1 tries to create one in their personal space | n8n allows it unless restricted; without the DB password it cannot connect anyway | |

### 6.2 Database layer (needs role 2)

Run `sql/02_isolation_tests.sql`: part A as role 1, part B as role 2.

| # | Test | Expected (PG16) | Your result |
|---|---|---|---|
| A1 | The node's init statements as role 1 | Two NOTICEs, no error | |
| A2 | `ALTER TABLE ... ADD COLUMN` on a table owned by another role | `must be owner of table` (N3). If the node created the table, role 1 owns it and this works | |
| A3 | Role 1 connects to `<app-db>` | Refused | |
| B1 | Role 2 reads `<proj1-schema>.demo_rag_vectors` | `permission denied for schema` | |
| B2 | Node with table name `<proj1-schema>.demo_rag_vectors` (role 2) | `permission denied for schema` on the first statement (N4) | |
| B3 | Unqualified name as role 2 | Resolves to role 2's schema or NULL | |
| B4 | `CREATE TABLE` in `public` | `permission denied for schema public` (default since PG15) | |
| B5 | Role 2 lists readable vector tables | Project 1's tables absent | |

To see B2 in n8n: duplicate the probe, use role 2's credential, set *Table Name* to `<proj1-schema>.demo_rag_vectors` and run it. The node fails with the same error.

> 📸 **Screenshot:** B1: `permission denied for schema` when role 2 reads project 1's table → `images/14-b1-sql-permission-denied.png`

> 📸 **Screenshot:** B2: PGVector node with `<proj1-schema>.demo_rag_vectors` failing for role 2 → `images/15-b2-node-permission-denied.png`

### 6.3 Reading the results

- I1 shows the passphrase: expected. Inside one credential everyone sees everything. To separate people, give each group that may share data **its own credential and DB role**.
- B1/B2 fail with permission errors: the boundary between projects holds in the database, whatever the workflow is set to do.
- Anything in part B succeeds: check the grants with inspect query 8 as the database admin.

---

## 7. Cleanup

Run `sql/03_cleanup.sql` with `<demo-tag>` = `demo-1`, or drop the demo table. Delete the demo workflows if you don't need them.

---

## 8. Troubleshooting

| Error | Cause | Fix |
|---|---|---|
| `permission denied for schema <x>` on insert or retrieval | Role lacks CREATE on its schema (N1), or `search_path` points elsewhere | Grant `USAGE, CREATE` on the schema; re-run the preflight |
| `permission denied for schema public` | No `search_path` set, so the table would go to `public` | Set the role's `search_path` |
| `must be owner of table` | Collections enabled on a table owned by another role (N3) | Turn collections off; use metadata |
| `column does not have dimensions` | HNSW on a node-created table (N2) | Create the table as `vector(<dims>)` |
| All-zero vectors (`norm` = 0), odd dimension, `_distance` null/NaN | The OpenAI client asks for base64 embeddings and the API (e.g. a LiteLLM gateway) returns them in a format it decodes wrongly | Embeddings → *Options* → **Encoding Format = Float** on every embeddings node; drop the table and re-ingest. Check with inspect query 3b |
| `expected <n> dimensions, not <m>` | Different embedding model from the one that filled the table | Use the same model, or a new table |
| `Unsupported mime type` | File type the loader cannot parse (e.g. `.md` uploaded as `application/octet-stream`) | Use `.txt`, `.pdf` or `.docx` |
| HTTP 429 or 504 from the model API | Concurrency or long request | Lower *Embedding Batch Size*; retry |
| Imported form node shows **"?"**; *"No n8n Form Triggers available"* | Form Trigger excluded by the instance's allowed-node list | Use `01b_ingest_document_manual.json`, or allow `n8n-nodes-base.formTrigger` |
| `400 ... Unmapped LLM provider for this endpoint` on insert | A chat model is selected on the Embeddings node | Pick an embedding model |
| `owner: "unknown"`, `classification: null` | Field names in the Set node don't match the loader's expressions | Rename the fields exactly (section 4.1) |
| Admin login gets `permission denied for table demo_rag_vectors` | The node created the table, so the project role owns it | Expected. Use `SET ROLE rag_demo1;` … `RESET ROLE;` (granted by the setup script) |
| `ingested_at` shows another time zone (e.g. `-05:00`) | n8n's `GENERIC_TIMEZONE` default | Set `GENERIC_TIMEZONE` in the deployment |
| `ETIMEDOUT` to the database | Network or firewall | See [pgvector-connectivity-test](../pgvector-connectivity-test/) |
| Agent answers without calling the tool | Weak system prompt or model | Keep the system message; check *Return Intermediate Steps* |

> 📸 **Screenshot:** Error when a chat model is used for embeddings (`Unmapped LLM provider`) → `images/16-error-unmapped-provider.png`

---

## 9. Takeaways

- Give each DB role `USAGE, CREATE` on its own schema: the standard node cannot work read-only (N1).
- Separate content with metadata, not collections (N3).
- For real data, pre-create the table with a fixed dimension and an HNSW index (N2).
- Stamp `owner` at ingestion from *n8n User Auth* (N6), but remember the database only knows the credential's role.
- Isolation between groups comes from **separate credentials and DB roles**, never from workflow settings (N4, N5).

---

## 10. Field notes from a real run

Run on n8n 2.44.5 (queue mode), PostgreSQL 17.12, pgvector 0.8.7, embeddings through an OpenAI-compatible LiteLLM gateway.

| Topic | What we saw |
|---|---|
| Roles | Admin role with `CREATEROLE` (not superuser) created one role + schema per project with `sql/00_setup_project_roles.sql`. On PostgreSQL 16+ `CREATEROLE` only manages the roles it created |
| `search_path` | `demo1` alone fails with `type "vector" does not exist`; `demo1, public` works |
| Table created by the node | `demo1.demo_rag_vectors`, owned by the project role, column `vector` without dimension, only the primary-key index, `Seq Scan` on search (N2 confirmed) |
| Isolation in the catalog | The project role sees `create=false` on `public` and no access at all to the other project's schema |
| Form Trigger | Not available on that instance (allowed-node list); manual-trigger variant used instead |
| Embedding model | 768 dimensions, normalised vectors (norm ≈ 1). The same text always returns the same vector |
| Encoding format | Default (base64) gave 192-dimension all-zero vectors; **Float** gave correct 768-dimension vectors |
| Precision | Every value was exactly representable in bfloat16 (low 16 bits of the float32 are zero). Harmless for search; `halfvec(768)` would halve storage (not tested with the node yet) |
| Size | Sample handbook → 2 chunks (~640–810 characters each), table 48 kB |
| Connections | One active connection per project role during the run |

To check the bfloat16 point on your own data:

```sql
SELECT count(*) AS values_total,
       count(*) FILTER (WHERE substring(float4send(v) from 3 for 2) = '\x0000'::bytea) AS bf16_exact
FROM (SELECT unnest(embedding::real[]) AS v FROM demo_rag_vectors) t;
```
