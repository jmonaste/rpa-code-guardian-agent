# n8n node allowlist with a ConfigMap

Kit to make n8n load **only the nodes approved in a node registry**, with the list kept in a Kubernetes ConfigMap that is generated from the registry, reviewed as a diff and applied with a restart. No hand-editing of the Helm values file when the registry changes.

- 🇬🇧 [GUIDE-EN.md](GUIDE-EN.md)
- 🇪🇸 [GUIA-ES.md](GUIA-ES.md)

Related: [n8n + pgvector access and RLS guide](../n8n-pgvector-rls-guide/) (data access design) and [n8n PGVector node demo](../n8n-pgvector-node-demo/).

## What's inside

| Path | What |
|---|---|
| `GUIDE-EN.md`, `GUIA-ES.md` | How n8n filters nodes, the ConfigMap design, one-off setup in 7 steps, day-to-day cycle, rollback, three automation levels, troubleshooting, limits |
| `scripts/registry_to_configmap.py` | Registry (TOML) → ConfigMap YAML. Validates node types, refuses an empty list, a node blocked by `NODES_EXCLUDE` or a large removal; `--check` mode for CI |
| `scripts/check_allowlist.py` | Compares the ConfigMap with a saved `/types/nodes.json` (what n8n really loaded) and with exported workflows (what would break) |
| `tests/test_allowlist.py` | 27 tests (`python -m unittest discover -s tests -v`) |
| `examples/registry.example.toml` | Made-up registry with core, AI and custom nodes, and one pending entry |
| `examples/n8n-node-allowlist.configmap.yaml` | The ConfigMap generated from that registry |
| `helm/values-allowlist.snippet.yaml` | The `valueFrom: configMapKeyRef` block for the values file |
| `k8s/rbac-allowlist-deployer.yaml` | Optional least-privilege service account for a CI deploy job |
| `ci/gitlab-ci.example.yml` | Example pipeline: check on every merge request, scheduled proposal, manual deploy |

Scripts need Python 3.11 or later and only the standard library.

## Placeholders

| Placeholder | Meaning |
|---|---|
| `<custom-package>` | npm package of your custom nodes (replaces `CUSTOM.` in the registry); the examples use `n8n-nodes-example` |
| `<commit>` | Registry commit the list was generated from |
| `<namespace>` | Namespace (OpenShift project) where n8n runs |
| `<n8n-main>`, `<n8n-worker>` | Names of the n8n main and worker Deployments |
| `<chart>` | Helm chart reference used to deploy n8n |
| `<env>` | Environment of the values file (dev, val, prod...) |
| `<n8n-host>` | Host name of the n8n editor |

## Tested so far

- n8n behaviour (`NODES_INCLUDE` / `NODES_EXCLUDE` parsing, precedence, defaults, `/types/nodes.json` authentication) read from the n8n source, `master` branch, December 2026.
- Scripts: 27 unit tests pass on Python 3.13; the example ConfigMap is checked to be up to date.
- A list of full node types in `NODES_INCLUDE` was applied by hand to an n8n 2.44.x instance and worked.
- **Not yet run against a cluster:** the ConfigMap wiring (`valueFrom`), the `oc` commands, the RBAC and the CI pipeline. Try them in a development environment first.
