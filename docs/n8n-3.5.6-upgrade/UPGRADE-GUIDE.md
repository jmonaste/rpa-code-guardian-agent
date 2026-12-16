# Upgrade guide: n8n 2.44.5 → 3.5.6 on OpenShift (VAL)

Step-by-step upgrade of a queue-mode n8n deployment (main + workers, external PostgreSQL and Redis) from Helm chart 1.x / n8n 2.44.5 to Helm chart 2.1.0 / n8n 3.5.6. Repeat the same steps for production once VAL is validated.

Commands are for PowerShell on Windows, run from the root of the deployment repository, on the upgrade branch.

**The upgrade is one-way.** n8n 3.x migrates the database on its first start. Going back needs the database backup from step 7, not only `helm rollback`.

## Placeholders

| Placeholder | Meaning |
|---|---|
| `<namespace>` | OpenShift namespace of the environment |
| `<release>` | Helm release name (see `helm list`) |
| `<revision>` | Helm revision before the upgrade (step 8) |

The repository layout assumed: official chart in `charts/n8n`, environment files in `environments/<env>/` (`values.yaml`, `n8n-task-runner.json`).

Before starting:

```
oc project <namespace>
```

---

## Phase 1 · Prepare (no change to the environment)

### 1. Check the images

In the registry UI, check that both images exist in the environment's project and that the scan shows no critical vulnerabilities:

- `n8n:3.5.6-hp2`
- `runners:3.5.6-hp2`

### 2. Render the chart and review it

```
helm template n8n charts/n8n -f environments/val/values.yaml -n <namespace> > render.yaml
Select-String render.yaml -Pattern "image:"
Select-String render.yaml -Pattern "N8N_EDITOR_BASE_URL" -Context 0,1
Select-String render.yaml -Pattern "ca-certs-volume"
```

Expected:

- Every image ends in `3.5.6-hp2`.
- The environment URL appears under `N8N_EDITOR_BASE_URL`.
- `ca-certs-volume` appears 4 times (volume and mount in main, volume and mount in worker). The mount in the task-runner sidecar is added later, in step 15.

If `helm template` fails, the message names the values key to change.

### 3. Validate against the cluster without applying

```
oc apply --dry-run=server -f render.yaml
Remove-Item render.yaml
```

`render.yaml` holds environment values. Do not commit it.

### 4. Commit the changes

```
git add charts/n8n environments/val
git commit -m "feat(val): n8n 3.5.6 with Helm chart 2.1.0"
git push
```

---

## Phase 2 · Before the upgrade (environment still on 2.44.5)

### 5. Run the Migration Report

In the n8n UI, as the owner: **Settings › Migration Report**. Fix every blocking item. Note the warnings, to test them after the upgrade.

### 6. Check the encryption key

Check that the key stored in the team's password vault matches the one in the cluster:

```
$k = oc get secret n8n-core-secrets -o jsonpath='{.data.N8N_ENCRYPTION_KEY}'
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($k))
```

Do not write the key to a file. Without it, the credentials stored in the database cannot be decrypted.

### 7. Back up the database

Ask the database team for a backup of the n8n application database right before the upgrade window. Note the time of the backup.

### 8. Note the current Helm revision

```
helm list
helm history <release>
```

Note the last revision number: it is `<revision>` for a rollback.

### 9. Announce the outage

Tell the environment's users when n8n will be unavailable.

---

## Phase 3 · Upgrade

### 10. Update the task runner configuration

`environments/val/n8n-task-runner.json` must have `--no-experimental-webstorage` in the JavaScript runner `args`, before the `start.js` path. Then:

```
oc create configmap n8n-runner-config --from-file=n8n-task-runner.json=environments/val/n8n-task-runner.json --dry-run=client -o yaml | oc apply -f -
```

### 11. Stop n8n

Stop all n8n pods, so that only the new version touches the database while it migrates:

```
oc scale deployment n8n-main n8n-worker --replicas=0
oc get pods
```

Wait until no `n8n-` pod is left. Redis stays up.

### 12. Upgrade

Do not use `--reuse-values`. The upgrade sets the replicas back (1 main, workers as in values).

```
helm upgrade <release> charts/n8n -f environments/val/values.yaml -n <namespace>
```

### 13. Follow the start and the database migration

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

The official chart does not mount the corporate CA in the task-runner sidecar and does not apply `strategy` to the worker Deployment. Apply both after every `helm install` or `helm upgrade`. The two patch files are in this folder; copy them to the repository root.

### 14. Worker rolling-update strategy

```
oc patch deployment n8n-worker -n <namespace> --patch-file worker-strategy-patch.json
```

### 15. Corporate CA in the task-runner sidecar

```
oc patch deployment n8n-worker -n <namespace> --type=json --patch-file runner-ca-mount-patch.json
```

The patch adds the mount to container 1 of the worker pod, the task runner. If it fails with a duplicate `mountPath`, the mount survived the upgrade: go on to step 16.

### 16. Check the rollout and the CA

```
oc rollout status deployment/n8n-worker -n <namespace> --timeout=180s
oc exec -n <namespace> deployment/n8n-worker -c task-runner -- ls -l /etc/ssl/corp/ca-bundle.crt
```

Expected: the rollout completes and the file is listed.

Until step 15 is done, Python Code nodes cannot make HTTPS calls (`REQUESTS_CA_BUNDLE` points to a file that does not exist yet). Keep steps 12 to 16 close together.

---

## Phase 5 · Functional test

In the n8n UI:

1. Log in. **Help › About** shows version 3.5.6. **Settings** shows the Enterprise licence.
2. The custom nodes appear in the nodes panel (n8n 3 stops loading unverified community packages).
3. A **Code node in JavaScript** runs.
4. A **Code node in Python** makes an HTTPS call to an internal service with `requests` (checks the CA and the proxy in the runner).
5. An **HTTP Request node** calls an internal HTTPS service, for example the LLM gateway models endpoint.
6. A **Webhook node** shows test and production URLs on the environment's host.
7. If source control is used: pull or push works.
8. An existing workflow runs, and its execution shows in the executions list.
9. The warnings noted in step 5 behave as expected.

---

## Rollback

`helm rollback` alone does not work: the database is already migrated to 3.x.

1. Stop n8n:
   ```
   oc scale deployment n8n-main n8n-worker --replicas=0
   ```
2. Ask the database team to restore the backup from step 7.
3. Return to the previous Helm revision:
   ```
   helm rollback <release> <revision>
   ```
4. Restore the previous task runner configuration (the 2.44.5 file, from Git history) with the command in step 10.
5. Apply steps 14 to 16 again.
