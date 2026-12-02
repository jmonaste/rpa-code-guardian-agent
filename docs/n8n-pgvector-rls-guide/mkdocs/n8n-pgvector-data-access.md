# n8n + PostgreSQL/pgvector: how workflows reach their data

Illustrated guide to the access design for the use-case database: RAG connection, project onboarding, row-level security (RLS) and data scopes.

!!! info "Status"
    **Design proposal for discussion.** Scope: the PostgreSQL database that n8n workflows use for their own data (`<usecase-db>`, with pgvector). n8n's own application database (`<app-db>`) stays closed. Hosts, names and credentials are `<...>` placeholders.

## 1. The big idea in one picture

Every **n8n project** gets its own **drawer** in the database: a PostgreSQL **schema**, plus a **technical login** (a DB role) that can only open that drawer. In n8n, that login is stored as a **credential** that belongs to the project.

```mermaid
flowchart TB
  subgraph N8N["n8n on OpenShift (main + workers)"]
    PA["Project A<br/>credential pg-rag-a<br/>members use it, cannot read it"]
    PB["Project B<br/>credential pg-rag-b<br/>members use it, cannot read it"]
  end
  subgraph UC["PostgreSQL use-case DB (pgvector)"]
    SA["schema proj_a<br/>vectors + chat memory"]
    SB["schema proj_b<br/>vectors + chat memory"]
    KB["schema shared_kb (optional)<br/>one table; RLS decides which rows each role sees"]
  end
  APP[("PostgreSQL app DB<br/>n8n's own state")]
  PA -- "role rag_a (TLS)" --> SA
  PB -- "role rag_b (TLS)" --> SB
  PA -. "denied" .-x SB
  PB -. "never reachable" .-x APP
  classDef proj fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef shared fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  classDef closed fill:#F1EFE8,stroke:#5F5E5A,color:#444441,stroke-dasharray:4 3
  class PA,PB,SA,SB proj
  class KB shared
  class APP closed
```

!!! tip "Remember"
    The database never knows **which person** clicked "run". It only sees the **role inside the credential**. Almost every rule in this guide follows from that.

### Key concepts

| Concept | What it is | Analogy |
|---|---|---|
| **Schema** | A named folder inside a database that holds tables | A drawer in a filing cabinet |
| **Role** | A PostgreSQL login. Here, a technical account per project and environment, e.g. `rag_a_val` | A key |
| **GRANT** | The permission that lets a role use a schema or table. No grant, no access [10] | Which drawers the key opens |
| **RLS** | A filter on a table that hides individual rows from a role [7][8] | Pages in the drawer you cannot see |
| **search_path** | The default schema for a role. With `search_path = proj_a`, the table `n8n_vectors` means `proj_a.n8n_vectors` [9] | — |
| **n8n credential** | Stores host, user and password. Shared with a project, members can use it in nodes but not view or edit its details [1] | — |
| **Embedding / pgvector** | An embedding turns a text into a list of numbers. pgvector stores them and finds the closest ones, i.e. similar meaning | — |
| **HNSW index** | A fast "approximate nearest neighbours" index. An index only covers vectors of one size, so the column is declared with a fixed size, e.g. `vector(1536)` [13] | — |

## 2. What happens when a workflow reads data

Each query passes three gates, in order. If a gate says no, the workflow stops there or, in the case of RLS, simply does not see that data.

```mermaid
flowchart LR
  W["Workflow<br/>PGVector node asks a question"] --> C["Credential<br/>logs in as role rag_a"]
  C --> G1{"Gate 1: CONNECT<br/>enter this DB?"}
  G1 -- yes --> G2{"Gate 2: GRANT<br/>open this schema?"}
  G2 -- yes --> G3{"Gate 3: RLS<br/>which rows?"}
  G3 -- visible rows --> R["Rows go back to the node<br/>and the AI agent"]
  G1 -- no --> E1["login rejected"]
  G2 -- no --> E2["permission denied"]
  G3 -- no --> E3["row silently hidden"]
  classDef gate fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef err fill:#FCEBEB,stroke:#A32D2D,color:#791F1F
  classDef hide fill:#FAEEDA,stroke:#854F0B,color:#633806
  class G1,G2,G3 gate
  class E1,E2 err
  class E3 hide
```

Gates 1 and 2 separate projects. Gate 3 (RLS) is only needed when several roles read the same table.

!!! note "Why schemas, not RLS, to separate projects?"
    Gate 2 gives a clear, visible error, is easy to audit (`\dn+` lists who can open what) and costs nothing at query time. RLS is kept for the one case schemas cannot cover: a table shared by several projects.

### Why `search_path`?

The n8n PGVector node lets you choose a table name, collection and column names, but **not a schema** [5]. PostgreSQL resolves unqualified table names through the role's `search_path` [9]. Each project role gets `search_path = its schema`, so the same workflow template with table `n8n_vectors` lands in the right drawer for every project, unchanged.

## 3. Connecting n8n to the database

```mermaid
flowchart LR
  subgraph NS["OpenShift namespace (queue mode)"]
    M["main<br/>editor UI, Test connection"]
    W1["worker 1<br/>runs PGVector / Postgres nodes"]
    W2["worker 2<br/>runs PGVector / Postgres nodes"]
  end
  DB[("use-case DB<br/>managed PostgreSQL<br/>non-default port")]
  M -- "TLS, CA bundle in pod" --> DB
  W1 -- "TLS, CA bundle in pod" --> DB
  W2 -- "TLS, CA bundle in pod" --> DB
  FW["firewall rule:<br/>namespace to DB host"] -.- DB
  classDef pod fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  classDef note fill:#FAEEDA,stroke:#854F0B,color:#633806
  class M,W1,W2 pod
  class FW note
```

In queue mode, production executions run in the workers [6]; editor actions such as *Test connection* run in main. TLS trust and network access must therefore work in **every** pod.

| Credential field | Value | Why |
|---|---|---|
| Host / port / DB | `<db-host>` / `<usecase-db-port>` / `<usecase-db>` | One firewall rule covers all projects |
| User | `rag_<proj>_<env>` | The role decides the drawer |
| Password | Password vault; a secrets manager later | Never in workflow JSON or Git |
| SSL | *Require*; never "ignore SSL issues" | Protects data in transit |
| Max connections | Low (e.g. 5) + role `CONNECTION LIMIT` | workers × credentials × pool must stay under the DB limit |

**Who creates it:** the platform admin creates the credential and shares it with the project. Members use it in their nodes but cannot open it or create their own DB credentials, because they never receive DB passwords.

### Which n8n node for what

| Need | Node | Note |
|---|---|---|
| Load documents | PGVector Vector Store, *Insert* + Data Loader + Embeddings | Put `owner`, `classification` and `source` in the metadata |
| Answer questions (RAG) | PGVector Vector Store, *Retrieve as Tool* | Connected to the AI agent |
| Chat memory | Postgres Chat Memory | Table `n8n_chat_histories` |
| Embeddings | OpenAI Embeddings node pointed at the internal LLM gateway | One model per table: the vector size is fixed |

## 4. Onboarding a project, step by step

1. **Approved intake** (use-case owner): use case, n8n project, data owner, **classification**, sources and retention.
2. **Create the role** (platform team): `rag_<proj>_<env>`. In phase 1, by request to the DB team, which is the safest option.
3. **Run the onboarding SQL** (platform team): schema, grants, `search_path`, pre-created tables and indexes, and a schema comment with owner and classification. Template: [`rag_onboarding_template.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/rag_onboarding_template.sql).
4. **Create the n8n credential** (platform team): password into the vault; credential shared **only** with that project.
5. **Prove isolation** (platform team): insert and retrieve work, and reading another project's schema gives *permission denied*.
6. **Build from templates** (use-case team): ingest and query workflow templates, unchanged.
7. **Register** (platform team): project, role, schema, classification, owner and date.

!!! warning "Why not let the team create roles itself?"
    That needs `CREATEROLE`. Before PostgreSQL 16, that privilege can modify **any** non-superuser role on the instance [11], including the n8n app-DB user if both databases share the instance. It is only safe on PostgreSQL 16+ or with the use-case DB on its own instance.

**Offboarding:** unshare and delete the credential → block the role → keep the schema for the retention period → drop schema and role.

### What is inside each project's drawer

| Object | Content | Why pre-created |
|---|---|---|
| `n8n_vectors` | `id`, `text`, `metadata` (JSON), `embedding` (fixed-size vector) | A fixed size lets one HNSW index cover every row [13] |
| HNSW index on `embedding` | Fast similarity search | Without it, every question scans the whole table |
| GIN index on `metadata` | Fast filters by owner, classification and source | Metadata filters and RLS |
| `n8n_chat_histories` | Conversation memory per session | Same drawer as the vectors |

## 5. Row-level security (RLS)

RLS is only needed in the **shared** table. Each row states in its metadata which roles may read it, and the database applies that rule to every query automatically.

| Row | Document | `allowed_roles` in metadata | rag_a sees it? | rag_b sees it? |
|---|---|---|---|---|
| 1 | Travel policy | rag_a, rag_b | ✅ | ✅ |
| 2 | Project A spec | rag_a | ✅ | ❌ |
| 3 | Project B costs | rag_b | ❌ | ✅ |
| 4 | Quality manual | rag_a, rag_b | ✅ | ✅ |

```sql
CREATE POLICY kb_read ON shared_kb.n8n_vectors FOR SELECT
  USING ((metadata -> 'allowed_roles') ? current_user);   -- is my role in the list?
```

### A side effect: fewer results than requested

```mermaid
flowchart LR
  Q["Agent asks<br/>top 5 chunks"] --> IDX["HNSW index picks<br/>the 5 nearest"]
  IDX --> R1["1 visible"]
  IDX --> R2["2 hidden by RLS"]
  IDX --> R3["3 visible"]
  IDX --> R4["4 hidden by RLS"]
  IDX --> R5["5 hidden by RLS"]
  R1 --> OUT["Agent gets 2, not 5<br/>fix: pgvector 0.8+ iterative scan"]
  R3 --> OUT
  classDef ok fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef no fill:#FCEBEB,stroke:#A32D2D,color:#791F1F
  classDef warn fill:#FAEEDA,stroke:#854F0B,color:#633806
  class R1,R3 ok
  class R2,R4,R5 no
  class OUT warn
```

With approximate indexes, filtering happens after the index scan, so fewer rows than requested can come back [13]. From pgvector 0.8, iterative scans keep searching for visible rows, up to a configurable limit. Confirm which pgvector version is installed.

### What RLS can and cannot do today

| Separate data between… | Possible today? | How |
|---|---|---|
| Projects | ✅ | Schemas and grants, no RLS |
| Projects reading one shared table | ✅ | RLS on the role (`current_user`) |
| Individual people running the same workflow | ❌ | n8n does not pass the person to a DB credential. n8n "end-user credentials" exist, but only for OAuth types and as a preview [4]. See §6.4 |

## 6. Data scopes: separating the workflow from the data

Requirement: a user may share a **workflow**, but whoever runs it must only reach **data they are entitled to**. Every dataset has a **classification** and an **owner**. Three scopes are proposed:

```mermaid
flowchart TB
  MINE["Mine<br/>data I loaded<br/>only I can read it"]
  SHARED["Shared by me<br/>my data, granted to named people or groups<br/>I decide and can revoke"]
  PUBLIC["For everyone<br/>published to all users<br/>within the classification ceiling"]
  READ["What my workflow can read =<br/>mine + shared with me + for everyone"]
  MINE --> READ
  SHARED --> READ
  PUBLIC --> READ
  classDef mine fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef shared fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  classDef pub fill:#FAEEDA,stroke:#854F0B,color:#633806
  classDef total fill:#1F3864,stroke:#1F3864,color:#FFFFFF
  class MINE mine
  class SHARED shared
  class PUBLIC pub
  class READ total
```

"Shared by me", seen from the reader's side, is "shared with me".

### The problem with today's design

```mermaid
flowchart TB
  subgraph RISK["Risk: credential travels with the workflow"]
    direction TB
    A1["Ana (project A) shares her workflow<br/>with pg-rag-a still inside"] --> A2["Ben (project B) runs it<br/>the DB sees role rag_a"] --> A3["Ben reads Ana's data<br/>although nobody granted it"]
  end
  subgraph TARGET["Target: workflow travels, data stays"]
    direction TB
    B1["Ana shares a template<br/>JSON without credentials, or via CI/CD"] --> B2["Ben imports it into project B<br/>it runs with pg-rag-b, role rag_b"] --> B3["Ben reads his own data<br/>+ shared with him + for everyone"]
  end
  classDef bad fill:#FCEBEB,stroke:#A32D2D,color:#791F1F
  classDef good fill:#E1F5EE,stroke:#0F6E56,color:#085041
  class A3 bad
  class B3 good
```

The same workflow gives different results depending on who runs it. That is what "separate the workflow from the data" means.

!!! danger "Why the risk is real"
    The n8n documentation states that sharing a workflow lets its editors use **all** credentials in it, including credentials not shared with them. They cannot edit those nodes, but they can run the workflow [2]. Team projects behave differently: members cannot run a workflow with a teammate's personal credential that was not shared with them [3]. Check the behaviour on your n8n version (test T10).

### Target model: a dataset registry

Two small platform tables describe the data, and a single RLS policy applies them:

| Table | Columns |
|---|---|
| `datasets` | `dataset_id` · name · `owner` · `classification` · `scope` (private / shared / public) · source · retention |
| `grants` | `dataset_id` → principal (user, group or project) · granted by · date. "Shared by me" is one row here |

Every vector row carries its `dataset_id`. A row is visible if the reader **owns** the dataset, **or** it is **public**, **or** there is a **grant** for the reader. In all three cases the classification must be within the environment's ceiling.

```sql
USING ( d.classification_rank <= kb.max_rank()        -- ceiling
        AND ( d.owner = kb.caller()                     -- mine
           OR d.scope = 'public'                        -- for everyone
           OR EXISTS (grant for kb.caller()) ) )        -- shared with me
```

- **Every dataset has an owner and a classification:** both columns are mandatory (`NOT NULL`). Without them, the dataset cannot be registered.
- **Only the owner writes:** a second policy (`FOR INSERT/UPDATE/DELETE`) accepts rows only for datasets the caller owns. Loading is refused if the dataset is not registered or its classification is above the ceiling.
- **The registry protects itself:** roles cannot write `datasets` or `grants` directly. They call functions (`SECURITY DEFINER` [12]) that check the caller is the owner. Otherwise a role could grant itself access. Publishing "for everyone" goes through an approval step.
- **Revoking works immediately:** deleting a grant hides the rows on the next query.

### 6.4 The key question: who is `kb.caller()`?

```mermaid
flowchart TB
  subgraph OA["Option A: the project is the caller"]
    direction TB
    a1["workflow runs in project B"] --> a2["DB sees current_user = rag_b"]
    a3["works today, no new components<br/>mine = my project's data<br/>needs: share workflows as templates only"]
  end
  subgraph OB["Option B: the person is the caller"]
    direction TB
    b1["custom node knows who runs the workflow"] --> b2["passes app.user to the DB session"]
    b3["true per-person access<br/>identity must come from n8n, not typed<br/>needs: own credential type + CI/CD rule"]
  end
  classDef a fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef b fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  class a1,a2,a3 a
  class b1,b2,b3 b
```

Proposal: start with A and design the registry so a principal can also be a person. B can then be added later without changing the data model.

- **Option A, granularity:** everyone in the project gets the same access. This meets the requirement only if project membership matches who may see the data. Per-person access needs option B.
- **Option B, condition:** any user holding the credential could run SQL with the standard Postgres node and claim to be someone else. So the custom node needs **its own credential type** that the standard nodes cannot use. The identity must also be set by a trusted DB function, and the role behind it must not read the tables directly.
- **Scheduled and webhook runs:** there is no person behind them. They run as the project (A) or as a declared service identity. n8n "end-user credentials" do not cover this today: they are OAuth-only, Enterprise and in preview [4].

!!! warning "Residual risks the design does not remove"
    - **Copying:** a reader of shared data can copy it into their own schema. Grants control who reads, not what happens afterwards. Mitigations: classification travels with the data, CI/CD checks and audit logging.
    - **Chat memory:** `n8n_chat_histories` sits in the project schema, so any project member could read every conversation with a Postgres node. Personal data in chats needs its own rule: per-user sessions or separate memory.

### Questions for the team building a custom Postgres node

1. Does the node tag classification when loading data, filter when reading, or both?
2. Where does it get the identity of the person running the workflow (manual run, chat or form, webhook, schedule)?
3. One technical credential with filtering in SQL, or per-user credentials?
4. Does it cover RAG (embeddings and similarity search), or only the Postgres node?
5. Are its labels the same as in the S3 bucket schemas, so embeddings inherit them?
6. Maturity, and in which environments it will be available.

## 7. Next steps

### Tests in a validation environment

| # | Test | Expected |
|---|---|---|
| T1 | Test connection with SSL required | OK |
| T2 | Insert into the pre-created table | Rows in `proj.n8n_vectors`, nothing in `public` |
| T3 | Same, without CREATE on the schema | Shows whether a read-only role is possible |
| T4 | Retrieve as tool from an AI agent | Results with metadata |
| T5 | Role A reads schema B | permission denied |
| T6 | Role A connects to the app DB | Refused |
| T7 | Shared table with RLS, two roles | Each sees only its rows; check the result count |
| T8 | Parallel runs on two workers | Within the connection limit |
| T9 | Registry + RLS: private, granted and public datasets | Mine + granted + public, nothing else |
| T10 | Workflow shared from A to B with A's credential | Shows the risk in the §6 figure |

To check connectivity from the namespace, see the [connectivity test procedure](https://github.com/jmonaste/rpa-code-guardian-agent/tree/main/docs/pgvector-connectivity-test).

### Open questions

| # | Question | Ask |
|---|---|---|
| Q1 | PostgreSQL and pgvector versions of the managed database | DB team |
| Q2 | Delegated role creation or one request per role? Own instance for the production use-case DB? | DB team, Security |
| Q3 | `max_connections` and per-role limits | DB team |
| Q4 | Is one technical role per project accepted as a service account? | Security |
| Q5 | Embedding model and vector size offered by the LLM gateway | LLM platform team |
| Q6 | Can one schema be restored on its own? | DB team |
| Q7 | Caller = project (A) or person (B)? Who approves "for everyone" datasets? | Product owner, Security |

### Suggested next steps

1. Clarify the custom-node questions above and align labels and identity source.
2. Prototype the registry + RLS (option A) in validation and run T1–T10.
3. Decide the caller model (A or B) with Security before onboarding real users.

## References

Official documentation consulted on 2026-12-01. n8n behaviour can differ between versions: verify on the version you run.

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
11. [PostgreSQL 16 — Release notes (CREATEROLE restrictions)](https://www.postgresql.org/docs/16/release-16.html)
12. [PostgreSQL — CREATE FUNCTION (SECURITY DEFINER)](https://www.postgresql.org/docs/current/sql-createfunction.html)
13. [pgvector — README](https://github.com/pgvector/pgvector)
