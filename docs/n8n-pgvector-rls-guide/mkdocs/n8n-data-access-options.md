# n8n data access: requirements, options and restrictions

Short companion to the [full guide](n8n-pgvector-data-access.md), written to prepare a design decision. It covers files (S3), vectors (pgvector) and tables (PostgreSQL).

!!! info "Status"
    **Design proposal for discussion.** Generic example, with no organisation data. Target: PostgreSQL 15. The last section says what was tested and what was not.

## 1. The proposal in one picture

Every read and write goes through approved nodes. **One permission registry** decides who sees what, for all three kinds of storage.

```mermaid
flowchart TB
  P["<b>Person</b><br/>runs a published workflow"]
  C["<b>Scheduled workflow</b><br/>uses a service identity"]
  N["<b>Approved n8n nodes</b><br/>S3 · pgvector · PostgreSQL<br/>no free SQL"]
  P -- "verified identity" --> N
  C --> N
  K{"<b>Classification<br/>allowed?</b>"}
  L["<b>Classification</b><br/>label of the file or<br/>of the source data"]
  X["<b>Blocked</b><br/>too high, unknown or missing<br/>The attempt is logged"]
  N -- "WRITE" --> K
  L --> K
  K -- "no" --> X
  R["<b>Permission registry</b><br/>owner · classification<br/>private · shared · public"]
  K -- "yes" --> R
  N -- "READ" --> R
  subgraph D["DATA: everyone sees only what they may see"]
    S["<b>S3</b><br/>files"]
    V["<b>pgvector</b><br/>text to search"]
    T["<b>PostgreSQL</b><br/>tables, chat memory"]
    S ~~~ V ~~~ T
  end
  R --> D
  classDef n fill:#DCE8F7,stroke:#1F5A99,color:#1F1F1F
  classDef r fill:#FFF3D6,stroke:#9A6A00,color:#1F1F1F
  classDef b fill:#FBE3E1,stroke:#B3261E,color:#1F1F1F
  class P,C,N,K,L,S,V,T n
  class R r
  class X b
```

## 2. Requirements and how each one is met

| # | Requirement | How it is met |
|---|---|---|
| R1 | Sharing a workflow must not share its data | Permissions live in the registry, not in the workflow |
| R2 | All stored data has an owner and a classification | Both are mandatory in the registry. Generated data inherits the highest classification of its sources |
| R3 | Access depends on who **runs** the workflow, not on who built it | Verified identity (section 3) |
| R4 | Each person's vectors are separated | RLS on the vector table. pgvector does not do this by itself |
| R5 | Owners choose *private*, *shared with named people* or *public* | One row per dataset and one per grant |
| R6 | In restricted environments, sensitive data is not shared | A **sharing ceiling**, separate from the storage ceiling |

## 3. Ways to know who is running the workflow

This is the key decision. n8n normally uses the credential saved in the workflow, so the database sees the author's or the project's identity, not the runner's.

| Option | Identity seen | Good for | Limits |
|---|---|---|---|
| **A. One credential per project** | Project | Starting now, with the standard PGVector node. Scheduled workflows | Everyone in the project sees the same data |
| **B. Custom node + signed SSO token** | Person | Published workflows behind single sign-on | Needs an SSO proxy that passes the token |
| **C. Custom node + n8n end-user credentials** | Person | Reusing each person's corporate OAuth account | Enterprise feature, [in preview](https://docs.n8n.io/administer/manage-credentials/end-user-credentials). Webhook, form and chat triggers need n8n user authentication |
| **D. Platform sub-workflow** | Project | No custom code | The sub-workflow cannot verify the person |
| **E. An ordinary OAuth credential saved in the workflow** | **The author** | Not recommended | Colleagues run as the author. Comparing the credential with the n8n user prevents this, but then colleagues cannot run the workflow |

**Recommendation:** a custom node for people (B or C, whichever passes a test in your environment) and A for scheduled workflows. All options can share the same registry.

!!! note "And LangChain?"
    n8n's PGVector node is built on it. LangChain can filter by user at run time, but a filter is not a permission: whoever edits the workflow can remove it. The database must enforce the rule.

## 4. Restrictions that cannot be skipped

1. **No free SQL on governed data.** If RLS trusts a session variable, a user can change it with a plain `SELECT` and read someone else's rows. Blocking `DROP` or `ALTER` does not help. Run the [one-minute demo](https://github.com/jmonaste/rpa-code-guardian-agent/blob/main/docs/n8n-pgvector-rls-guide/sql/demo_session_variable_bypass.sql).
2. **The custom node's database login has no table privileges.** It can only execute the `search` and `ingest` functions.
3. **Users never receive database passwords or S3 keys.** With them, the standard nodes would go around the controls.
4. **S3 has no row-level security.** The S3 node must ask the registry before every read, and the standard S3 node must be blocked for governed buckets.
5. **Unknown or missing classification is blocked**, not accepted as "low".
6. **Tables without RLS need platform approval.** A switch that the workflow author controls is not a control.
7. **Administrators can reassign data without reading it.** Reading everything is a separate, audited role.
8. **Share whole datasets or documents, not single rows.** One document can become hundreds of vector rows.

## 5. PostgreSQL 15 and n8n details

| Topic | What to know |
|---|---|
| Roles | The database team creates them. Do not ask for `CREATEROLE` on PostgreSQL 15 |
| Function owner | The custom node's functions need their **own owner role**. If the owner is also an auditor, people see every row |
| PGVector node and the shared table | The node reaches it through a view in the project schema, created with `security_invoker = true` |
| Table creation | The node runs `CREATE TABLE IF NOT EXISTS`, so its login needs `CREATE` on the schema. From n8n 2.45, *Skip Table Initialization* removes that need and prevents ungoverned tables |
| PGVector collections | They organise vectors. They are not access control |
| End of support | PostgreSQL 15 is supported until November 2027 |

## 6. Decisions to take

| Decision | Proposal |
|---|---|
| Shared data | Read-only for guests; only the owner edits |
| Default visibility | Private |
| Public data | Only for the lowest classification level |
| Custom SQL | Disabled on governed data |
| Scheduled workflows | A declared, audited service identity |
| Deletion | Hidden first, then permanently deleted after a fixed period, including text chunks and vectors |
| Write refused by permissions | A visible error, not "0 rows" |

## 7. Tested and not tested

| Tested with fake data (PostgreSQL 15, n8n 2.44 and 2.45) | Not tested yet |
|---|---|
| Registry, RLS and the three visibility levels | A real corporate SSO |
| Standard PGVector node through the view (option A) | n8n end-user credentials (option C) |
| Custom node with a simulated signed token (option B) | S3 reads through the registry |
| Sharing ceiling for restricted environments | Ordinary tables and chat memory |
| The session-variable bypass | Reading classification labels from files |

**Questions to settle first**

1. How do people start a published workflow: form, chat, webhook or another application?
2. Does the identity provider hand over a signed token that the node can verify?
3. Who approves public data and tables without RLS?
4. Which file label maps to which classification level?
