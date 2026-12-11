# Screenshots

The guides reference these files in `images/`. Each one appears in the guide as a 📸 placeholder line until the image is added.

Before adding a screenshot, crop or blur anything environment-specific: hostnames and URLs, e-mail addresses, database and namespace names, credential names, model ids if they reveal the provider. Keep only what the step is about.

To show an image instead of the placeholder, replace the placeholder line with `![description](images/<file>)`.

| File | What to capture |
|---|---|
| `01-setup-roles-check.png` | Output of step 6 of `00_setup_project_roles.sql` (roles, connection limit, search_path) |
| `02-form-trigger-missing.png` | Node panel: no n8n Form Triggers available |
| `03-embeddings-node-options.png` | Embeddings node with Encoding Format = Float |
| `03a-openai-credential.png` | OpenAI-type credential with the Base URL of the OpenAI-compatible API |
| `04-preflight-admin.png` | Preflight output with the admin login |
| `05-preflight-project-role.png` | Preflight output with a project role |
| `06-ingest-execution.png` | Ingest workflow executed, all nodes green |
| `07-set-node-fields.png` | Upload document (Set) node with the five fields |
| `08-inspect-vectors-ok.png` | Query 3b with healthy vectors |
| `09-inspect-vectors-zero.png` | Query 3b with all-zero vectors (before the fix) |
| `10-probe-results.png` | Retrieval probe: chunks and scores, with and without the owner filter |
| `11-rag-chat-answer.png` | RAG chat: answer with its sources |
| `12-rag-chat-not-found.png` | RAG chat: "I could not find this in the knowledge base" |
| `13-agent-tool-call.png` | Execution log: the agent's query to the vector store tool |
| `14-b1-sql-permission-denied.png` | B1: `permission denied for schema` when role 2 reads project 1's table |
| `15-b2-node-permission-denied.png` | B2: PGVector node with `<proj1-schema>.demo_rag_vectors` failing for role 2 |
| `16-error-unmapped-provider.png` | Error when a chat model is used for embeddings (`Unmapped LLM provider`) |
