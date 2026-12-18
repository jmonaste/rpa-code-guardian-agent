# n8n environment inventory (read-only)

Commands to record what each n8n environment runs: Helm release, chart, images, node restrictions and namespace objects. Run the same block in every environment (test, VAL, PROD) and compare.

All commands are **read-only**. They run in the **OpenShift web terminal** (bash). The web terminal may not have `helm`; these commands read the Helm release from its Secret with `oc` instead.

## Placeholders

| Placeholder | Meaning |
|---|---|
| `<namespace>` | OpenShift namespace of the environment |
| `<release>` | Helm release name (column `NAME` in step 1) |
| `<rev>` | Revision with `STATUS=deployed` (column `VERSION` in step 1) |

## 0. Select the environment

```
oc project <namespace>
```

## 1. Helm release and revisions

Replaces `helm list` / `helm history`:

```
oc get secrets -l owner=helm -L name,version,status
```

Note the release name and the revision whose status is `deployed`.

## 2. Chart version and deployed values

Replaces `helm get values`. Helm stores the release base64-encoded and gzipped inside the Secret, which Kubernetes encodes in base64 again: decode **twice**.

```
oc get secret sh.helm.release.v1.<release>.v<rev> -o jsonpath='{.data.release}' | base64 -d | base64 -d | gunzip | jq -r '.chart.metadata.version, .chart.metadata.appVersion'
oc get secret sh.helm.release.v1.<release>.v<rev> -o jsonpath='{.data.release}' | base64 -d | base64 -d | gunzip | jq '.config' > /tmp/values-live.json
```

The first line prints the chart version and the n8n version of the chart. The second saves the values the release was installed with.

Images and node restrictions in those values:

```
jq -r '.image, .taskRunners.image' /tmp/values-live.json
grep -n "NODES_" /tmp/values-live.json
```

## 3. What actually runs

```
oc get pods
oc get deploy -o custom-columns='NAME:.metadata.name,IMAGES:.spec.template.spec.containers[*].image'
oc exec deploy/n8n-main -- n8n --version
oc get sa default -o jsonpath='{.imagePullSecrets[*].name}'; echo
```

## 4. Node restrictions and security settings

On main and workers, because both load nodes:

```
for d in n8n-main n8n-worker; do echo "== $d"; oc set env deploy/$d --list | grep -E "NODES_|COMMUNITY|NODE_FUNCTION|BLOCK_|PUBLIC_API|DISABLED_MODULES|SECURITY_POLICY|PUBLISHING"; done
```

Variables that come from a Secret show as `# from secret`, without the value.

## 5. Namespace objects

```
oc get cm,secret,route -o name | grep -v helm.release
```

## 6. Clean up

`/tmp/values-live.json` holds environment values:

```
rm /tmp/values-live.json
```

## What to compare between environments

| Item | Where |
|---|---|
| Chart and n8n version | Step 2 (first line), step 3 (`n8n --version`) |
| Image tags of n8n and runners | Step 2 (`.image`, `.taskRunners.image`) and step 3 (what runs) |
| `NODES_INCLUDE` / `NODES_EXCLUDE` | Step 2 (values) and step 4 (what runs) |
| Values deployed vs values in Git | Step 2 against `environments/<env>/values.yaml` |

If step 2 and step 4 differ, the Deployment was changed outside Helm, and the next `helm upgrade` will undo that change.
