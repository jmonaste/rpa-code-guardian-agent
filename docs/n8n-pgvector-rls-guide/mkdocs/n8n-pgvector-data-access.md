# n8n + PostgreSQL/pgvector: how workflows reach their data

!!! tip "Short on time?"
    Read [requirements, options and restrictions](n8n-data-access-options.md) first.

Illustrated guide to the access design for the use-case database: RAG connection, project onboarding, row-level security (RLS) and data scopes.

!!! info "Status"
    **Design proposal for discussion.** Scope: the PostgreSQL database that n8n workflows use for their own data (`<usecase-db>`, with pgvector). n8n's own application database (`<app-db>`) stays closed. Hosts, names and credentials are `<...>` placeholders. **Target version: PostgreSQL 15**; everything was tested on PostgreSQL 15.20 with pgvector 0.8.0, and also on PostgreSQL 16 with pgvector 0.6.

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

### How PostgreSQL organises things

```mermaid
flowchart TB
  subgraph INST["PostgreSQL instance: one server, one port"]
    direction TB
    ROLES["Roles (logins): rag_a, rag_b, platform admin…<br/>defined once for the whole instance"]
    subgraph APPDB["database app-db"]
      APPS["schema public<br/>n8n's own tables"]
    end
    subgraph UCDB["database usecase-db (extension vector)"]
      PUB["schema public<br/>vector type and operators; nobody creates tables here"]
      SA["schema proj_a<br/>n8n_vectors · n8n_chat_histories · indexes"]
      SB["schema proj_b<br/>n8n_vectors · n8n_chat_histories · indexes"]
      KBS["schema kb<br/>datasets · grants · shared n8n_vectors"]
    end
  end
  classDef inst fill:#F1EFE8,stroke:#5F5E5A,color:#444441
  classDef proj fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef kb fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  class ROLES,APPS,PUB inst
  class SA,SB proj
  class KBS kb
```

| Level | What it is | What it means for this design |
|---|---|---|
| **Instance** | One PostgreSQL server process on one host and port | **Roles belong to the instance**, not to a database. A role can connect to any database where it has `CONNECT` |
| **Database** | A connection opens exactly **one** database. A query cannot read tables from another database without extra extensions | The app DB and the use-case DB are separate databases: a **hard wall** between n8n's internals and the workflows' data |
| **Schema** | A namespace inside a database [9]. The same table name can exist in several schemas (`proj_a.n8n_vectors`, `proj_b.n8n_vectors`) | Schemas separate projects **by permissions**, not physically. Within one database, a role with rights on two schemas can join them |
| **Objects** | Tables, indexes, views, sequences and functions live in a schema | Each project's tables live in its own schema |
| **Extensions** | Installed per database. `CREATE EXTENSION vector` puts the `vector` type and its operators in a schema, usually `public` | Project roles need **USAGE** (not CREATE) on that schema, and that schema in their `search_path`, or the `vector` type is not found |

Privileges are checked in layers [10]: `CONNECT` on the database → `USAGE` (see objects) and `CREATE` (make objects) on the schema → `SELECT/INSERT/UPDATE/DELETE` on the table → RLS on the rows.

## 2. What happens when a workflow reads data

Each query passes three gates, in order. If a gate says no, the workflow stops there or, in the case of RLS, simply does not see that data.

```mermaid
flowchart TB
  W["Workflow: PGVector node asks a question<br/>its credential logs in as role rag_a"]
  W --> G1["Gate 1: CONNECT<br/>may this role enter the DB?"]
  G1 -- yes --> G2["Gate 2: GRANT<br/>may it open this schema and table?"]
  G2 -- yes --> G3["Gate 3: RLS<br/>which rows may it see?"]
  G3 -- visible rows --> R["Rows go back to the node and the AI agent"]
  G1 -- no --> E1["login rejected"]
  G2 -- no --> E2["permission denied"]
  G3 -- other rows --> E3["silently hidden"]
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

The n8n PGVector node lets you choose a table name, collection and column names, but has no schema field [5] (on n8n 2.44.5, `schema.table` also works as the table name). PostgreSQL resolves unqualified table names through the role's `search_path` [9]. Each project role gets `search_path = its schema, public`, so the same workflow template with table `n8n_vectors` lands in the right drawer for every project, unchanged. The project schema comes first, so tables are found and created there. `public` comes second only so that the `vector` type from the extension is found.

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

### Who creates the credential, and why

The **platform team** creates every DB credential. Users never receive DB passwords:

- **No use outside n8n.** A user who knows the password can connect with any client, copy it into scripts or other credentials, and bypass the platform's controls.
- **Rotation does not depend on people.** The platform changes the password and updates the credential; nobody else has to do anything.
- **People leaving cost nothing.** A member who leaves never saw the password, so no rotation is needed.
- **Traceability.** Every DB session maps to a known project role.

There are two ways to give the credential to the project:

| | Created **in** the project (API or UI) | Owned by the platform admin and **shared** with the project (UI) |
|---|---|---|
| Members can use it | Yes | Yes |
| Members can change it | Project Admins and Editors can update and delete project credentials [14] | No: "can use" only [1] |
| Can it be automated? | Yes: the public API creates a credential directly in a project (`projectId`) [15] | Partly: the public API has no "share" operation [15], so sharing is a manual click |

The secret itself stays hidden in both cases: the public API never returns credential data [15].

**Is it manual forever?** No. An onboarding script or an admin-only n8n workflow can do it: generate a password → create or assign the role → store the password in the vault → create the credential in the project through the public API [15]. The trade-off of the automated route is that project Editors could repoint the credential (for example, change its host). Mitigations: the cluster only reaches destinations with an explicit firewall rule, and a scheduled check alerts when a credential changes. For sensitive projects, keep the manual "share" route.

### What about personal workflows?

Each user's personal space is a personal project. Recommendation:

- **No DB credentials in personal spaces.** Real data lives only in team projects, where membership is the access control.
- **Prototyping** in a personal space uses synthetic data, or a shared `sandbox` schema with synthetic data that is wiped regularly.
- **Not one DB role per person.** That would mean hundreds of DB accounts, which DB and security teams usually reject, and data would belong to people instead of projects. If someone needs private real data, create a **team project with one member**; the same model applies.

### Rotating credentials

Credentials **should** rotate: periodically, as the security policy requires, and immediately if exposure is suspected. Two ways:

1. **Scripted rotation.** New password → `ALTER ROLE … PASSWORD` [18] → update the credential through the public API (`PATCH /credentials/{id}`) [15] → store it in the vault. To avoid failed executions during the switch, give each project **two login roles** (`rag_a_1`, `rag_a_2`) that are members of a **group role** `rag_a` (`NOLOGIN`) holding all the grants [17]. Rotate the idle login, point the credential at it, and only then rotate the other one.

    On **PostgreSQL 15**, the platform admin cannot change another role's password without `CREATEROLE`. So the rotation script connects **as the idle login** and changes its own password (`ALTER ROLE CURRENT_USER PASSWORD …`), which every role may do [18].
2. **External secrets** (n8n Enterprise). Credential fields reference `{{ $secrets.<vault>.<secret> }}` [16]. Supported stores include HashiCorp Vault [16], and a project vault limits its secrets to that project's credentials [16]. Rotation then happens in the vault. The documentation does not state how often n8n re-reads secrets, so test it before relying on it.

### Which n8n node for what

| Need | Node | Note |
|---|---|---|
| Load documents | PGVector Vector Store, *Insert* + Data Loader + Embeddings | Put `owner`, `classification` and `source` in the metadata |
| Answer questions (RAG) | PGVector Vector Store, *Retrieve as Tool* | Connected to the AI agent |
| Chat memory | Postgres Chat Memory | Table `n8n_chat_histories` |
| Embeddings | OpenAI Embeddings node pointed at the internal LLM gateway | One model per table: the vector size is fixed |

## 4. Onboarding a project, step by step

1. **Approved intake** (use-case owner): use case, n8n project, data owner, **classification**, sources and retention.
2. **Get the roles** (DB team, part A of the template): a group role `rag_<proj>_<env>` and two logins, with `ADMIN OPTION` on the group for the platform admin. See below for the options.
3. **Run the onboarding SQL** (platform team, part B): memberships, schema, grants to the group role, pre-created tables and indexes, and a schema comment with owner and classification. Template: [`rag_onboarding_template.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/rag_onboarding_template.sql).
4. **First login of each project role** (platform team, part C): connect as each login, replace the initial password and set its own `search_path`. On PostgreSQL 15 only the role itself (or a role with `CREATEROLE`) can do this.
5. **Create the n8n credential** (platform team): password into the vault; credential shared **only** with that project.
6. **Prove isolation** (platform team): insert and retrieve work, and reading another project's schema gives *permission denied*.
7. **Build from templates** (use-case team): ingest and query workflow templates, unchanged.
8. **Register** (platform team): project, roles, schema, classification, owner and date.

### Can the platform team create the roles itself?

Partly. The schema, tables and grants are ours already: we own them. Creating **roles** needs extra rights.

!!! info "What PostgreSQL 15 allows (tested on 15.20)"
    | Action by the platform admin **without** `CREATEROLE` | PostgreSQL 15 |
    |---|---|
    | Create a role | ❌ *permission denied to create role* |
    | Change another role's password | ❌ *permission denied* |
    | Set another role's `search_path` | ❌ *permission denied* |
    | Add or remove members of a group it holds `ADMIN OPTION` on | ✅ |
    | Grant privileges on its own schemas, tables and functions | ✅ |

    | Action by a project login on **itself** | PostgreSQL 15 |
    |---|---|
    | Change its own password | ✅ |
    | Set its own `search_path` | ✅ |

    This is why the template is split into a DB-team part (create roles), a platform part (memberships, schema, grants) and a part each login runs once on itself.

| Option | How it works | Risk | Effort |
|---|---|---|---|
| A. One request per role | The DB team creates each role | None added | Slow: one request per project |
| B. `CREATEROLE` for the platform | The DB team gives the platform admin role `CREATEROLE` | Before PostgreSQL 16 it can modify **any** non-superuser role on the instance, including the app-DB user [11]. From 16 it only manages roles it created or administers [11] | Fast |
| C. Pre-created pool | The DB team creates a batch of **group + two logins** sets once (`rag_p01`, `rag_p01_1`, `rag_p01_2` … `rag_p20`), with `ADMIN OPTION` on each group for the platform admin. We assign one set per project, grant the group its schema, and each login sets its own new password, since a role can change its own password [18] | No extra privilege. Role names are not project names, so the onboarding log maps set → project. When the pool runs out, one request for a new batch | One request per batch |
| D. Role "vending" function | A DBA creates a `SECURITY DEFINER` function [12], owned by a `CREATEROLE` role, that only creates roles named `rag_*` with fixed attributes. We only get `EXECUTE` | Contained: we cannot touch other roles | One-time DBA work |

**Recommendation for PostgreSQL 15:** C now (no new privilege, no request per project), or A while there are few projects. **Do not use B on PostgreSQL 15**: `CREATEROLE` there can modify any non-superuser role on the instance. D is the long-term option. B only becomes acceptable after an upgrade to PostgreSQL 16+, with the use-case DB on its own instance.

### Offboarding, automated

Offboarding can be automated except for the steps that need DB-team rights:

1. **n8n:** delete the credential through the public API (`DELETE /credentials/{id}`) [15].
2. **Role:** revoke the logins' membership in the project group (`REVOKE rag_<proj> FROM rag_<proj>_1, rag_<proj>_2`). The platform admin can do this on PostgreSQL 15 thanks to `ADMIN OPTION`, and access ends at once: tested, the next connection fails with *permission denied for database*. Afterwards, the DB team drops the roles or returns the set to the pool, by a batched request.
3. **Data:** record a `drop_after` date for the schema in the registry. A scheduled admin job drops schemas past their retention. We own the schemas, so no request is needed.
4. **Trigger and log:** run it from the intake (project closed) as an admin-only n8n workflow or CI job, and log each step.

When a **person** leaves, n8n access ends through SSO. Datasets they own (option B in §6.5) must be transferred to the project or the data owner.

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

!!! tip "How to build and run it"
    The step-by-step implementation, the operations runbook and the automated tests are in §7.

### What RLS can and cannot do today

| Separate data between… | Possible today? | How |
|---|---|---|
| Projects | ✅ | Schemas and grants, no RLS |
| Projects reading one shared table | ✅ | RLS on the role (`current_user`) |
| Individual people running the same workflow | ❌ | n8n does not pass the person to a DB credential. n8n "end-user credentials" exist, but only for OAuth types and as a preview [4]. See §6.5 |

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
  classDef total fill:#DCE3F0,stroke:#1F3864,stroke-width:2px,color:#1F3864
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

### How to close the gap

1. **DB credentials only in team projects.** Members never hold DB passwords, so they cannot create personal DB credentials.
2. **Do not share workflows that use a DB credential outside their project.** Share a **template** (exported without credentials) or promote it through **Git/CI/CD**. Production workflows only arrive through the pipeline, with a rule: every DB credential a workflow uses must belong to the workflow's own project.
3. **Detect what slips through.** A scheduled admin job uses the public API to list workflows and the credentials their nodes use, and alerts when a workflow uses a credential from another project or a credential changes unexpectedly.
4. **Root fix: identify the person.** With option B (§6.5), a travelling credential no longer decides what is visible. n8n end-user credentials would also solve it if they supported databases; today they are OAuth-only [4].
5. **Verify on your version** with tests T10 and T11.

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
- **Who is calling, inside functions:** in a `SECURITY DEFINER` function, `current_user` is the function's owner [12]. The caller is therefore taken from `session_user`, the login n8n connected with. Owners and principals are the project's **group role**, so both logins of the rotation pattern see the same data.

!!! example "Tested reference implementation"
    [`dataset_registry_rls.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/dataset_registry_rls.sql) implements this model (option A) and lists the checks it passed on PostgreSQL 15.20 with pgvector 0.8.0 (and on PostgreSQL 16). Each project loads only into its own datasets. Loads above the ceiling or into unregistered datasets are refused. Only owners grant, and grants and revokes take effect on the next query. Similarity search returns only visible rows, and a second login of the same group sees the same data.

### 6.4 How metadata is managed

**The registry is the source of truth.** Owner, classification, scope and retention live **once** in `datasets`. Each vector row only carries its `dataset_id` plus descriptive fields. RLS joins to the registry, so reclassifying a dataset is **one update**, effective on the next query.

Example of a row's `metadata`:

```json
{
  "dataset_id": "6f1c…",
  "source": "s3://<bucket>/<prefix>/manual.pdf",
  "source_id": "manual.pdf#page=12",
  "ingested_by_workflow": "<workflow-id>"
}
```

| Question | Answer |
|---|---|
| Who sets it? | The ingest workflow, in the Default Data Loader metadata. It passes the `dataset_id` of a registered dataset |
| Where does the classification come from? | From the source's labels, e.g. object tags read when loading. Never typed by hand. If the source has none, registration is refused or asked for in a form |
| What does the database enforce? | `WITH CHECK`: the dataset exists, the caller owns it and its classification is within the ceiling. A trigger stamps the load time and the loading role (`current_user`), so rows cannot lie about who loaded them |
| The source changed | Re-ingest the dataset: delete by `dataset_id` and load again |
| Reclassification | One update in `datasets`, recorded in an audit table |
| Deletion request | Delete by `dataset_id` (vectors and registry entry) |
| Performance | Expression index on `(metadata ->> 'dataset_id')` for the RLS join |

### 6.5 The key question: who is `kb.caller()`?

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
- **Scheduled and webhook runs:** there is no person behind them. They run as the project (A) or as a declared service identity. When a person does start a webhook, n8n "end-user credentials" can identify them if the trigger uses n8n user authentication, but they are OAuth-only, Enterprise and in preview [4].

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

## 7. Gate 3 (RLS): implementation and day-to-day operations

This section turns §5 and §6 into a working, operable system. Everything here was tested on **PostgreSQL 15.20 with pgvector 0.8.0** (the target version), and also on PostgreSQL 16 with pgvector 0.6. Files in the repository:

| File | Purpose |
|---|---|
| [`sql/dataset_registry_rls.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/dataset_registry_rls.sql) | Registry, helper functions, RLS policies (option A) |
| [`sql/dataset_registry_ops.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/dataset_registry_ops.sql) | Audit trail, loader stamp, auditor and maintainer roles, access matrix, health checks, kill switch |
| [`sql/tests/run_rls_tests.sh`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/tests/run_rls_tests.sh) | 21 automated checks; exits non-zero if any fails |

### 7.1 How PostgreSQL applies RLS

```mermaid
flowchart TB
  Q["Query on kb.n8n_vectors"] --> S{"Superuser or BYPASSRLS?"}
  S -- yes --> ALL["Every row: no filtering"]
  S -- no --> O{"Table owner and no FORCE?"}
  O -- yes --> ALL
  O -- no --> P{"Any policy for this command<br/>and this role?"}
  P -- no --> DENY["Default deny:<br/>no rows, writes refused"]
  P -- yes --> U["USING: which existing rows<br/>can be read, updated, deleted"]
  U --> W["WITH CHECK: which new rows<br/>can be written (INSERT, UPDATE)"]
  W --> R["Result"]
  classDef bad fill:#FCEBEB,stroke:#A32D2D,color:#791F1F
  classDef ok fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef deny fill:#FAEEDA,stroke:#854F0B,color:#633806
  class ALL bad
  class DENY deny
  class U,W,R ok
```

The rules behind the diagram, from the PostgreSQL documentation [7]:

- **Who skips RLS:** superusers and roles with `BYPASSRLS` always bypass it. Table owners do too, unless the table has `FORCE ROW LEVEL SECURITY`.
- **Default deny:** with RLS enabled and no policy, no rows are visible or can be modified.
- **Several policies:** permissive policies (the default) are combined with `OR`, restrictive ones with `AND`.
- **What RLS does not cover:** whole-table operations such as `TRUNCATE`. Integrity checks (primary keys, unique constraints, foreign keys) also bypass it.
- **USING vs WITH CHECK:** rows that fail `USING` are skipped silently (`UPDATE 0`). New rows that fail `WITH CHECK` raise an error. If a policy has no `WITH CHECK`, its `USING` also checks the rows being written.

### 7.2 Roles and who uses them

| Role | Type | Used by | Sees |
|---|---|---|---|
| Platform admin (e.g. `<admin-role>`) | Login, owns `kb` | Platform team, migrations only. **Never configured in n8n** | Filtered like everyone else (FORCE), except through the two roles below |
| `kb_auditor` | Group (NOLOGIN), created by the DB team on PostgreSQL 15 | Health checks and access reviews | All rows, read only, through a policy that targets only this role |
| `kb_maintainer` | Group (NOLOGIN), created by the DB team on PostgreSQL 15 | Retention purge, offboarding, deletion requests | All rows, read and delete |
| `rag_<proj>` | Group (NOLOGIN) | Owner and principal in the registry | Mine + shared with me + public |
| `rag_<proj>_1`, `rag_<proj>_2` | Login, member of `rag_<proj>` | The project's n8n credential (two logins for rotation) | Same as its group |
| Node role (option B, §9) | Login | The custom node only | Nothing directly: can only `EXECUTE` two functions |

!!! warning "Keep the operations login out of n8n"
    The login that is a member of `kb_auditor` and `kb_maintainer` sees and can delete every row. Use it only from the platform's operations tooling, never as an n8n credential. The test suite checks that no project role is a member of either role.

### 7.3 Implementation, step by step

1. **Check that no application role can bypass RLS.** This must return no rows:

    ```sql
    SELECT rolname FROM pg_roles WHERE (rolsuper OR rolbypassrls) AND rolname LIKE 'rag\_%';
    ```

2. **Create the registry** (`kb.datasets`, `kb.grants`). Owner and classification are `NOT NULL`. Nobody gets direct write access to these tables.

3. **Create the helper functions** (`kb.is_me`, `kb.visible`, `kb.owns`, `kb.grant_dataset`, `kb.revoke_dataset`):
    - `STABLE`, so PostgreSQL can evaluate them efficiently inside policies.
    - `SECURITY DEFINER` where they must read the registry on the caller's behalf [12].
    - `SET search_path = kb, pg_temp` pinned on each definer function, so nobody can redirect it to objects of the same name in another schema.
    - The caller is `session_user`, because inside a definer function `current_user` is the function owner.

4. **Enable and force RLS:**

    ```sql
    ALTER TABLE kb.n8n_vectors ENABLE ROW LEVEL SECURITY;
    ALTER TABLE kb.n8n_vectors FORCE ROW LEVEL SECURITY;   -- the owner is filtered too
    ```

5. **Create one policy per command [8]:**

    ```sql
    CREATE POLICY read_scoped  ON kb.n8n_vectors FOR SELECT USING      (kb.visible((metadata ->> 'dataset_id')::uuid));
    CREATE POLICY write_owner  ON kb.n8n_vectors FOR INSERT WITH CHECK (kb.owns((metadata ->> 'dataset_id')::uuid));
    CREATE POLICY update_owner ON kb.n8n_vectors FOR UPDATE USING      (kb.owns((metadata ->> 'dataset_id')::uuid))
                                                             WITH CHECK (kb.owns((metadata ->> 'dataset_id')::uuid));
    CREATE POLICY delete_owner ON kb.n8n_vectors FOR DELETE USING      (kb.owns((metadata ->> 'dataset_id')::uuid));
    ```

    | Command | Clause | When it fails |
    |---|---|---|
    | SELECT | `USING` visible | The row is silently hidden |
    | INSERT | `WITH CHECK` owns | Error: *new row violates row-level security policy* |
    | UPDATE | `USING` owns + `WITH CHECK` owns | Not updated (`UPDATE 0`), or an error if the new values move the row out of the caller's datasets |
    | DELETE | `USING` owns | Not deleted (`DELETE 0`) |

6. **Grant privileges.** RLS works **on top of** `GRANT`; a role needs both [10]:
    - Project group roles: `SELECT, INSERT, UPDATE, DELETE` on `kb.n8n_vectors`, `SELECT` on `kb.datasets`, `EXECUTE` on the helper functions.
    - **Never `TRUNCATE`**, because RLS does not apply to it [7].
    - Never direct writes on `kb.datasets` or `kb.grants`.

7. **Add the operations objects** (`dataset_registry_ops.sql`):
    - an audit trigger on `datasets` and `grants`;
    - a trigger that stamps `ingested_by` and `ingested_at` on every vector row;
    - the `kb_auditor` and `kb_maintainer` roles with their targeted policies. On PostgreSQL 15 the DB team creates both roles and gives the platform admin `ADMIN OPTION` on them; the policies and grants are ours;
    - the `kb.access_matrix` view, created with `security_invoker = true`. Without it, a view checks the underlying tables with the view **owner's** permissions and policies [28].

8. **Run the test suite** and keep it in CI:

    ```bash
    PGHOST=<db-host> PGPORT=<port> DB=<usecase-db> ADMIN=<admin-role> \
    LOGIN_A=rag_a_1 GROUP_A=rag_a LOGIN_B=rag_b_1 GROUP_B=rag_b \
    ./run_rls_tests.sh
    ```

    The 21 checks cover:
    - loading: only into your own datasets, never above the ceiling or into unregistered ones;
    - reading: mine, granted and public, and nothing else;
    - sharing: only the owner grants or revokes, and the change applies on the next query;
    - writing: no updates or deletes of other projects' rows;
    - audit: the loader stamp and the grant/revoke trail;
    - configuration: no bypass roles, `FORCE` is on, project roles are not auditors or maintainers.

    Tested on PostgreSQL 15.20 with pgvector 0.8.0: 21/21 passed. Also 21/21 on PostgreSQL 16. With `FORCE` switched off on purpose, the suite reported the failure.

### 7.4 Performance

- **Index the join key:** an expression index on `(metadata ->> 'dataset_id')`, plus the HNSW index on `embedding`.
- **Fewer results than `k`:** the HNSW scan picks the nearest rows first and RLS filters afterwards (§5). Use pgvector 0.8+ iterative scans (`SET hnsw.iterative_scan = relaxed_order`, available on PostgreSQL 15 with pgvector 0.8.0), or raise `hnsw.ef_search`.
- **Measure as the real role:** run `EXPLAIN ANALYZE` connected as a project login, not as the admin, so the policies are included.
- **Keep the helper functions small.** If the number of datasets grows a lot, one option to measure is computing the caller's visible `dataset_id`s once per query (a function that returns them, wrapped in a scalar subquery) and comparing with `= ANY (...)`. This was not tested here.

### 7.5 Day-to-day operations

| Task | Who | How | When |
|---|---|---|---|
| Register a dataset | Platform team, from the intake | `INSERT` into `kb.datasets` with owner, classification, scope `private`, source and retention (audited) | Per dataset |
| Load data | Project workflows | PGVector node with the `dataset_id` in metadata; the loader stamp is automatic | Continuous |
| Share with another project | Data owner | `kb.grant_dataset(dataset, group)`, through an admin workflow (later, the custom node) | On demand |
| Withdraw access | Data owner | `kb.revoke_dataset(dataset, group)`; effective on the next query | On demand |
| Publish "for everyone" | Owner requests, platform approves | `UPDATE kb.datasets SET scope = 'public'` after approval (audited) | On demand |
| Reclassify | Data owner or Security | `UPDATE kb.datasets SET classification_rank = …`; effective immediately | On demand |
| Change the environment ceiling | Security, by change request | Replace `kb.max_rank()` | Rare |
| Owner or project leaves | Platform team | Transfer `owner`, delete its grants, set retention; revoke the logins' group membership | Offboarding |
| Retention purge | Scheduled job as `kb_maintainer` | Delete vectors by `dataset_id`, then the registry entry | Daily or weekly |
| Data deletion request | Platform team as `kb_maintainer` | Delete by `dataset_id` or by `source` | On demand |
| Access review | Data owners + Security | `kb.access_matrix`; grants older than 180 days re-confirmed | Quarterly |
| Health checks | Scheduled job as `kb_auditor` | Queries a–g in `dataset_registry_ops.sql`; alert if any returns rows | Daily |
| Monitoring | Platform team | Alert on repeated *row-level security policy* and *permission denied* errors in the DB logs; watch slow queries | Continuous |
| Change management | Platform team | Policies and functions as versioned SQL migrations in Git, peer-reviewed, applied by the pipeline, test suite before and after | Every change |
| Restore | DB team + platform | Dumps include policies and functions; run the test suite after any restore | Per restore |
| Suspected exposure | Platform + Security | Revoke the grant, set the dataset to `private`, or use the **data kill switch**: replace `kb.max_rank()` with `-1`. Everything is hidden at once, the auditor still sees it, and restoring the function brings it back | Incident |

### 7.6 Common mistakes

| Mistake | Effect | Prevention |
|---|---|---|
| Forgetting `FORCE ROW LEVEL SECURITY` | The table owner sees and changes everything | Step 4; test "FORCE RLS is on" |
| A policy without its own `WITH CHECK` where read and write rules differ | Users write rows into datasets they should only read | Separate policies per command (step 5); load tests |
| An application role with `BYPASSRLS` or superuser | No filtering at all | Step 1; health check f |
| `current_user` inside a `SECURITY DEFINER` function | Evaluated as the function owner, so the filter is wrong | Use `session_user` |
| No pinned `search_path` in definer functions | The function can be redirected to objects of the same name elsewhere | `SET search_path = kb, pg_temp` |
| Direct write access to `kb.datasets` or `kb.grants` | A role can grant itself access | Only through owner-checking functions; test "cannot write grants directly" |
| Free SQL when the caller is a session variable | A user changes the variable with a `SELECT` and reads other people's rows ([demo](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/demo_session_variable_bypass.sql)) | No free SQL; the node's login has no table privileges (§7.7) |
| Node functions owned by an auditor or maintainer role | The functions inherit that role's policies and return every row | A separate owner role for the functions (§7.7) |
| Granting `TRUNCATE` | Empties the table regardless of RLS [7] | Never grant it |
| Views without `security_invoker = true` | The view uses its owner's privileges and policies [28] | Create views with `security_invoker = true` |
| Project roles in `kb_auditor` or `kb_maintainer` | They see or delete everything | Test "project roles are not auditors/maintainers" |
| Ignoring the HNSW post-filter | The agent gets fewer results than requested | Iterative scans, `ef_search` (§7.4) |

### 7.7 Option B variant

The structure is the same when the caller is the person (§6.5, §9):

- `kb.caller()` reads `app.user`, which the node's functions set for the current transaction only.
- Principals are user IDs instead of database roles.
- The node's login role has no table privileges and can only execute `kb.search` and `kb.ingest`.
- Those two functions belong to their own role, created by the DB team, which is **not** a member of `kb_auditor` or `kb_maintainer`.

See the tested contract in [`kb_node_contract_option_b.sql`](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/custom-node-sketch/sql/kb_node_contract_option_b.sql).

## 8. Next steps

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
| T11 | A project Editor edits a project-owned DB credential | Confirms whether it can be changed and that unopened hosts stay unreachable |
| T12 | Rotation with two login roles during load | No failed executions |
| T13 | `run_rls_tests.sh` against the validation database | 21/21 passed |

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
| Q8 | Pre-created role pool (option C) or a vending function (option D)? | DB team |
| Q9 | Is a vault available for n8n external secrets, and what rotation period does the policy require? | Security, platform team |

### Suggested next steps

1. Clarify the custom-node questions above and align labels and identity source.
2. Prototype the registry + RLS (option A) in validation and run T1–T10.
3. Decide the caller model (A or B) with Security before onboarding real users.

## 9. Appendix: building a custom node for governed Postgres/pgvector access

A custom node can close the gaps described in §6: the credential that travels with a shared workflow, and the lack of per-person filtering. Building the node is the easy part. The hard part is knowing **who** runs it: the official list of built-in variables has no variable for the current or executing user [19].

```mermaid
flowchart TB
  Q{"What do you need?"}
  Q -- "keep credentials out of user projects,<br/>project-level access (option A)" --> A1["Approach 1<br/>platform sub-workflow as a tool<br/>no custom code"]
  Q -- "per-person access (option B),<br/>usable from any workflow or agent" --> A2["Approach 2<br/>programmatic node<br/>with its own credential type"]
  A2 -- "only if it must plug into<br/>vector store slots of AI nodes" --> A3["Approach 3<br/>vector store sub-node"]
  classDef a fill:#E1F5EE,stroke:#0F6E56,color:#085041
  classDef b fill:#EEEDFE,stroke:#534AB7,color:#3C3489
  classDef c fill:#FAEEDA,stroke:#854F0B,color:#633806
  class A1 a
  class A2 b
  class A3 c
```

### 9.1 Approach 1: platform sub-workflow as a tool (no custom code)

**How it works**

1. The platform team builds a "knowledge search" workflow in a **platform project**. It holds the DB credential and the embeddings credential, and runs fixed queries.
2. Users call it from their agents with *Call n8n Workflow Tool*, or from workflows with *Execute Workflow*, passing only the question.
3. The sub-workflow's settings choose which other workflows may call it [26]. One governed sub-workflow per project, callable only by that project's workflows, keeps option A's isolation.

| Pros | Cons |
|---|---|
| No code, no image rebuild; can be prototyped in days | Access is per project (option A); the sub-workflow cannot verify which person called it |
| The DB credential never sits in a user project, so it cannot travel with a shared workflow | One sub-workflow per project to create and maintain; automate it with the onboarding |
| Guardrails, logging and limits live in one place the platform controls | The caller restriction must be tested: the documentation does not detail its options [26] |

### 9.2 Approach 2: programmatic node with its own credential type (recommended core)

**Build.** Scaffold with the official CLI; the "Other" template creates a **programmatic-style** node with full flexibility [20][21]. A tested starting point is in [`custom-node-sketch/`](https://github.com/jmonaste/rpa-code-guardian-agent/tree/main/docs/n8n-pgvector-rls-guide/custom-node-sketch). It type-checks against `n8n-workflow` 2.44.2, and its SQL contract was tested on PostgreSQL 15.20 with pgvector 0.8.0 (and on PostgreSQL 16).

**Design rules**

| Rule | Why |
|---|---|
| **Own credential type** (e.g. `governedPostgresApi`) | Nodes ask for credentials by type. The standard Postgres and PGVector nodes cannot use it, so the governed tables are only reachable through this node |
| **Fixed operations, no free SQL**: *Search*, *Ingest* (later *List my datasets*, *Grant*, *Revoke*) | Nothing to inject, nothing to bypass |
| **DB role with `EXECUTE` only** on `kb.search` and `kb.ingest`; no table privileges | Even with the password, nobody can read the tables directly |
| **Identity set per transaction**: `set_config('app.user', user, true)` inside the function | The identity disappears when the transaction ends, so it never leaks to the next execution on a pooled connection |
| **Verified identity** from a signed token (§9.4), never a typed field | The workflow author cannot claim to be someone else |
| **TLS with certificate verification**, statement timeout, `k` capped at 20 | Safe defaults that users cannot turn off |
| **Embeddings computed inside the node** through the OpenAI-compatible gateway | The agent sends text; the node controls model and dimension |

**Database contract (tested):**

```sql
CREATE FUNCTION kb.search(p_user text, p_embedding vector, p_k int)
  RETURNS TABLE (text text, metadata jsonb, distance float8)
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = kb, public, pg_temp AS $$
BEGIN
  PERFORM set_config('app.user', p_user, true);   -- this transaction only
  RETURN QUERY
    SELECT v.text, v.metadata, (v.embedding <=> p_embedding)::float8
    FROM kb.n8n_vectors v                         -- RLS filters by app.user
    ORDER BY v.embedding <=> p_embedding
    LIMIT least(p_k, 20);
END $$;
GRANT EXECUTE ON FUNCTION kb.search(text, vector, int) TO <node-login-role>;  -- and nothing else
```

Results of the test: each user sees their own rows plus public ones. An empty identity returns nothing. Loading into someone else's dataset is refused. The node's role gets *permission denied* on the table, and `app.user` is unset after the call.

**Node core (excerpt from the sketch):**

```typescript
const { payload } = await jwtVerify(token, jwks, { issuer, audience });  // signature, issuer, audience, expiry
const user = String(payload.sub ?? '');
const embedding = await embed(text);                                      // gateway call inside the node
const res = await client.query(
  'SELECT text, metadata, distance FROM kb.search($1, $2::vector, $3)',   // fixed, parameterised
  [user, embedding, k],
);
```

**Use as an AI agent tool.** According to community sources, a custom node becomes usable as a tool with `usableAsTool: true` in its description [23], and n8n must run with `N8N_COMMUNITY_PACKAGES_ALLOW_TOOL_USAGE=true` [24]. This is not in the official documentation, so verify it on your version.

### 9.3 Approach 3: vector store sub-node

The node exposes a **LangChain vector store** that plugs into the same slots as PGVector (*Retrieve as Tool*, Vector Store Retriever). Internally it extends LangChain's `VectorStore` class and overrides a few methods [22]. Those methods call `kb.search` and `kb.ingest`, following the same contract as approach 2.

| Pros | Cons |
|---|---|
| Drop-in replacement for PGVector in existing RAG patterns | Relies on how n8n wires its AI sub-nodes, which is not public API: more fragile across n8n upgrades |
| Users keep the familiar vector store UI | Must match the LangChain version bundled with n8n |
| | The identity still has to reach the sub-node (§9.4), which is harder from a sub-node |

**Recommendation:** only if approach 2 as a tool is not enough.

### 9.4 Getting the person's identity

| Source | Verdict |
|---|---|
| n8n internals (undocumented user fields in the execution context) | Avoid: not documented [19], can break on any upgrade |
| A field typed or mapped by the workflow author (e.g. an email) | Insecure: anyone can type someone else's name |
| The n8n Chat Trigger with "n8n User Auth" | Authenticates the user, but community requests indicate the user's data is not passed on to the workflow [25] |
| **Signed token from the identity provider, verified in the node** | **Recommended**: cannot be forged by the workflow author |
| Scheduled or webhook runs without a person | A declared service identity with its own registry entries |

```mermaid
sequenceDiagram
  participant U as User
  participant P as SSO proxy / IdP
  participant T as n8n trigger (form, webhook)
  participant N as Governed Knowledge node
  participant D as PostgreSQL (kb)
  U->>P: opens the form / calls the endpoint
  P->>P: signs in the user
  P->>T: request + signed ID token
  T->>N: token mapped into the node
  N->>N: verify signature, issuer, audience, expiry
  N->>D: kb.search(user, embedding, k)
  D->>D: set app.user for this transaction, RLS filters
  D-->>N: only the rows this user may see
```

**Requirements for the token:** short lifetime (minutes); issuer and audience checked; keys from the IdP's JWKS endpoint; the token is never logged or stored in execution data. The trigger must sit behind the SSO proxy, so a request without a valid token never reaches the workflow.

### 9.5 Delivery in a restricted environment

1. **Source and build:** a Git repository with CI that builds the package and runs its tests.
2. **Dependencies:** `pg` and `jose` come from the internal npm mirror.
3. **Image:** extend the n8n image with the compiled node and load it with `N8N_CUSTOM_EXTENSIONS`, from a folder outside `/home/node/.n8n` so the data volume does not hide it [27]. The sketch includes a `Dockerfile.example`.
4. **Governance:** add the node to the node allowlist. Add a pipeline rule: governed tables are only reachable through this node, and its credential type is only granted by the platform team.
5. **Upgrades:** rebuild against the `n8n-workflow` version of each n8n release and rerun the tests before promoting.

### 9.6 Comparison and roadmap

| | Approach 1: sub-workflow | Approach 2: custom node | Approach 3: vector store sub-node |
|---|---|---|---|
| Who is the caller | Project (option A) | Person (option B) or project | Person or project |
| Custom code | None | Small TypeScript package | TypeScript + LangChain |
| Credential in user projects | No | No (own type, granted by platform) | No |
| Fragility on n8n upgrades | Low | Medium | High |
| Time to first version | Days | 2–4 weeks | Longer |

**Roadmap:** approach 1 now, to validate option A with real users. Then approach 2 with verified tokens, once Security agrees on the identity source. Approach 3 only if needed. Align with the team already building a custom Postgres node before starting approach 2.

## References

Official documentation consulted on 2026-12-01 and 2026-12-02. Sources marked *community source* are not official n8n documentation. n8n behaviour can differ between versions: verify on the version you run.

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
24. [n8n-nodes-mcp — README (`N8N_COMMUNITY_PACKAGES_ALLOW_TOOL_USAGE`)](https://github.com/nerding-io/n8n-nodes-mcp) *(community source)*
25. [n8n community — Getting authentication data from the Chat Trigger](https://community.n8n.io/t/getting-authentication-data-from-chat-trigger-node/194016) *(community source)*
26. [n8n — Workflow settings](https://docs.n8n.io/workflows/settings/)
27. [n8n — Install private nodes](https://docs.n8n.io/connect/create-nodes/deploy-your-node/install-private-nodes)
28. [PostgreSQL — CREATE VIEW (`security_invoker`)](https://www.postgresql.org/docs/current/sql-createview.html)
