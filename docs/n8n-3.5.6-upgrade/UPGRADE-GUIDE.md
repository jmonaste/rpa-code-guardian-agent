# Upgrade guide: n8n 2.44.5 → 3.5.6 on OpenShift (VAL)

Step-by-step upgrade of a queue-mode n8n deployment (main + workers, external PostgreSQL and Redis) from Helm chart 1.x / n8n 2.44.5 to Helm chart 2.1.0 / n8n 3.5.6. Repeat the same steps for production once VAL is validated.

**The upgrade is one-way.** n8n 3.x migrates the database on its first start. Going back needs the database backup from step 9, not only `helm rollback`.

## Where each command runs

| Where | What |
|---|---|
| **Laptop, PowerShell** (repository root, upgrade branch) | `git`, `oc` (builds, ConfigMaps, scale, patch, logs) |
| **OpenShift web terminal, bash** | `helm` (not available on the laptop). Files reach it through a ConfigMap (step 5) |

## Placeholders

| Placeholder | Meaning |
|---|---|
| `<namespace>` | OpenShift namespace of the environment |
| `<registry>` | Registry host and project of the environment, without the image name |
| `<release>` | Helm release name (see `helm list`) |
| `<revision>` | Helm revision before the upgrade (step 10) |

Repository layout assumed: Layer 2 image builds in `images/n8n` and `images/task-runner`, official chart in `charts/n8n`, environment files in `environments/<env>/` (`values.yaml`, `n8n-task-runner.json`).

Before starting, on the laptop:

```
oc project <namespace>
```

---

## Phase 0 · Build the Layer 2 images

The base images in the registry are the official ones (n8n repacked with gzip layers, runners as is). The deployment needs the Layer 2 images: n8n with the custom nodes and patches, runners with the Python packages from `requirements.txt`.

### 1. Point the builds to the 3.5.6 base images

| File | Change |
|---|---|
| `images/n8n/Dockerfile` | `ARG BASE_IMAGE=<registry>/n8n:3.5.6-gz` |
| `images/n8n/buildconfig.yaml` | output tag `n8n:3.5.6-hp2`; if it has a `BASE_IMAGE` build argument, set it to the same base |
| `images/task-runner/Dockerfile` | `FROM <registry>/runners:3.5.6` |
| `images/task-runner/buildconfig.yaml` | output tag `runners:3.5.6-hp2` |

`images/n8n` must contain the custom nodes package that the Dockerfile copies.

### 2. Build

```
oc get bc
oc apply -f images/n8n/buildconfig.yaml
oc start-build n8n-custom-build --from-dir=images/n8n --follow
oc apply -f images/task-runner/buildconfig.yaml
oc start-build n8n-task-runner-build --from-dir=images/task-runner --follow
```

If a build pod is evicted for ephemeral storage, add `resources` to its BuildConfig (requests `ephemeral-storage: 10Gi`, limits `20Gi`) and start it again.

### 3. Check the images

In the registry UI: `n8n:3.5.6-hp2` and `runners:3.5.6-hp2` exist and the scan shows no critical vulnerabilities. For production, request the mirroring of both images to the production project.

---

## Phase 1 · Prepare the deployment (no change to the environment)

### 4. Commit the changes

The bundle in step 5 takes the committed files, not the working tree.

```
git add images charts/n8n environments/val
git commit -m "feat(val): n8n 3.5.6 with Helm chart 2.1.0"
git push
```

### 5. Send the files to the web terminal

On the laptop. The chart does not fit in a ConfigMap uncompressed (1 MiB limit), so the bundle is a `.tar.gz`:

```
git archive --format=tar.gz -o bundle.tar.gz HEAD charts/n8n environments/val
oc create configmap n8n-deploy-bundle --from-file=bundle.tar.gz
oc label configmap n8n-deploy-bundle commit=$(git rev-parse --short HEAD)
Remove-Item bundle.tar.gz
```

In the web terminal:

```
mkdir -p /tmp/deploy && cd /tmp/deploy
oc extract configmap/n8n-deploy-bundle --to=. --confirm
tar xzf bundle.tar.gz
```

The bundle holds environment values. Delete the ConfigMap after the upgrade (step 19).

### 6. Render the chart and review it

In the web terminal:

```
helm template n8n charts/n8n -f environments/val/values.yaml -n <namespace> > render.yaml
grep "image:" render.yaml
grep -A1 "N8N_EDITOR_BASE_URL" render.yaml
grep -c "ca-certs-volume" render.yaml
```

Expected:

- Every image ends in `3.5.6-hp2`.
- The environment URL appears under `N8N_EDITOR_BASE_URL`.
- `ca-certs-volume` count is 4 (volume and mount in main, volume and mount in worker). The mount in the task-runner sidecar is added later, in step 17.

If `helm template` fails, the message names the values key to change.

### 7. Validate against the cluster without applying

In the web terminal:

```
oc apply --dry-run=server -f render.yaml
rm render.yaml
```

---

## Phase 2 · Before the upgrade (environment still on 2.44.5)

### 8. Run the Migration Report

In the n8n UI, as the owner: **Settings › Migration Report**. Fix every blocking item. Note the warnings, to test them after the upgrade.

### 9. Encryption key and database backup

Check that the key stored in the team's password vault matches the one in the cluster (laptop):

```
$k = oc get secret n8n-core-secrets -o jsonpath='{.data.N8N_ENCRYPTION_KEY}'
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($k))
```

Do not write the key to a file. Without it, the credentials stored in the database cannot be decrypted.

Ask the database team for a backup of the n8n application database right before the upgrade window. Note the time of the backup.

### 10. Note the current Helm revision

In the web terminal:

```
helm list
helm history <release>
```

Note the last revision number: it is `<revision>` for a rollback.

### 11. Announce the outage

Tell the environment's users when n8n will be unavailable.

---

## Phase 3 · Upgrade

### 12. Update the task runner configuration

`environments/val/n8n-task-runner.json` must have `--no-experimental-webstorage` in the JavaScript runner `args`, before the `start.js` path. On the laptop:

```
oc create configmap n8n-runner-config --from-file=n8n-task-runner.json=environments/val/n8n-task-runner.json --dry-run=client -o yaml | oc apply -f -
```

### 13. Stop n8n

So that only the new version touches the database while it migrates (laptop):

```
oc scale deployment n8n-main n8n-worker --replicas=0
oc get pods
```

Wait until no `n8n-` pod is left. Redis stays up.

### 14. Upgrade

In the web terminal, in `/tmp/deploy`. Do not use `--reuse-values`. The upgrade sets the replicas back (1 main, workers as in values).

```
helm upgrade <release> charts/n8n -f environments/val/values.yaml -n <namespace>
```

### 15. Follow the start and the database migration

On the laptop:

```
oc logs deployment/n8n-main -f
```

Wait until the migrations finish and n8n reports that it listens on port 5678. Leave with Ctrl+C.

```
oc get pods
```

Expected: main `1/1`, each worker `2/2`.

---

## Phase 4 · Post-upgrade patches

The official chart does not mount the corporate CA in the task-runner sidecar and does not apply `strategy` to the worker Deployment. Apply both after every `helm install` or `helm upgrade`. The two patch files are in this folder; copy them to the repository root. Run on the laptop.

### 16. Worker rolling-update strategy

```
oc patch deployment n8n-worker -n <namespace> --patch-file worker-strategy-patch.json
```

### 17. Corporate CA in the task-runner sidecar

```
oc patch deployment n8n-worker -n <namespace> --type=json --patch-file runner-ca-mount-patch.json
```

The patch adds the mount to container 1 of the worker pod, the task runner. If it fails with a duplicate `mountPath`, the mount survived the upgrade: go on to step 18.

### 18. Check the rollout and the CA

```
oc rollout status deployment/n8n-worker -n <namespace> --timeout=180s
oc exec -n <namespace> deployment/n8n-worker -c task-runner -- ls -l /etc/ssl/corp/ca-bundle.crt
```

Expected: the rollout completes and the file is listed.

Until step 17 is done, Python Code nodes cannot make HTTPS calls (`REQUESTS_CA_BUNDLE` points to a file that does not exist yet). Keep steps 14 to 18 close together.

### 19. Clean up

```
oc delete configmap n8n-deploy-bundle
```

In the web terminal: `rm -rf /tmp/deploy`.

---

## Phase 5 · Functional test

In the n8n UI:

1. Log in. **Help › About** shows version 3.5.6. **Settings** shows the Enterprise licence.
2. The custom nodes appear in the nodes panel (n8n 3 stops loading unverified community packages).
3. A **Code node in JavaScript** runs.
4. A **Code node in Python** imports a package from `requirements.txt` and makes an HTTPS call to an internal service with `requests` (checks the Layer 2 image, the CA and the proxy in the runner).
5. An **HTTP Request node** calls an internal HTTPS service, for example the LLM gateway models endpoint.
6. A **Webhook node** shows test and production URLs on the environment's host.
7. If source control is used: pull or push works.
8. An existing workflow runs, and its execution shows in the executions list.
9. The warnings noted in step 8 behave as expected.

---

## Rollback

`helm rollback` alone does not work: the database is already migrated to 3.x.

1. Stop n8n (laptop):
   ```
   oc scale deployment n8n-main n8n-worker --replicas=0
   ```
2. Ask the database team to restore the backup from step 9.
3. Return to the previous Helm revision (web terminal):
   ```
   helm rollback <release> <revision>
   ```
4. Restore the previous task runner configuration (the 2.44.5 file, from Git history) with the command in step 12.
5. Apply steps 16 to 18 again.
