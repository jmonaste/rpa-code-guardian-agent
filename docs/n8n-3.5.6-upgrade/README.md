# n8n 3.5.6 upgrade: VAL values for Helm chart 2.1.0

`values-val.yaml` is the VAL values file migrated by hand from chart 1.x (n8n 2.44.5) to chart 2.1.0 (n8n 3.5.6). It passes the chart 2.1.0 values schema. Run `helm template` against the chart before installing.

Use chart **2.1.0**, not 2.0.0: 2.1.0 adds `homeEmptyDir`, which OpenShift needs for the assigned UID.

## Placeholders

Replace each one with the value from the current 1.x file (VS Code: Ctrl+H, Replace All).

| Placeholder | Value |
|---|---|
| `<val-registry>` | Harbor host and VAL project, without the image name |
| `<route-label-key>` | The pod label that lets router traffic reach the pods |
| `<db-host>`, `<db-port>`, `<db-name>`, `<db-user>` | PostgreSQL connection |
| `<proxy-url>` | Corporate proxy URL |
| `<no-proxy-list>` | NO_PROXY list |
| `<val-url>` | Public VAL URL (the Route) |
| `<nodes-include-list>` | NODES_INCLUDE JSON list, unchanged |

## What changed from the 1.x file

| 1.x | Chart 2.1.0 |
|---|---|
| `config.extraEnv` list | `env.shared` map |
| `taskRunners.extraEnv` list | `env.taskRunner` map |
| `taskRunners.nativePythonRunner` | Removed (retired) |
| `database.useExternal`, `redis.useExternal` | Removed (retired) |
| `DB_POSTGRESDB_SSL_*` env vars | `database.ssl.enabled: true`, `rejectUnauthorized: false` |
| `securityContext.enabled: false` | `podSecurityContext.shared` with `fsGroup`, `runAsUser`, `runAsGroup` set to null |
| `HOME=/tmp`, `N8N_USER_FOLDER=/tmp/.n8n` | `homeEmptyDir.enabled: true`, `HOME=/home/node` |
| `webhook.url` (URL from `N8N_HOST`/`N8N_PROTOCOL` in the core Secret) | `editor.url` |
| Image tags `2.44.5-hp9` / `2.44.5-hp3` | `3.5.6-hp2` / `3.5.6-hp2` |

## Outside this file

- **Task runner config** (`n8n-task-runner.json`): add `--no-experimental-webstorage` to the JavaScript runner `args`, before the `start.js` path, then recreate the `n8n-runner-config` ConfigMap.
- **Corporate CA in the runner**: the chart mounts `extraVolumes` in main and workers only, not in the task-runner sidecar. The CA path in `env.taskRunner` does not exist there unless the image provides it.
- **Core Secret**: keep `N8N_ENCRYPTION_KEY`. `N8N_HOST`, `N8N_PORT` and `N8N_PROTOCOL` are no longer read.

## Local changes to the chart (`chart-2.1.0-agenthub.patch`)

The official chart 2.1.0 needs two manual `oc patch` steps after every install or upgrade. The patch moves both into the chart, so `helm upgrade` keeps them.

| Change | Replaces |
|---|---|
| The task-runner sidecar also mounts `extraVolumeMounts` (corporate CA at `/etc/ssl/corp`) | `oc patch` adding `ca-certs-volume` to `containers/1` of `n8n-worker` |
| The worker Deployment uses `strategy` from values, as main does | `oc patch` setting the worker `rollingUpdate` |

Copy the patch file to the repository root and apply it there, after copying the official chart 2.1.0 into `charts/n8n`:

```
git apply --check chart-2.1.0-agenthub.patch
git apply chart-2.1.0-agenthub.patch
```

Commit the official chart and the patch in two separate commits, so the local change stays visible in the history. Apply the patch again after every chart update. Each changed block is marked "AgentHub local change".
