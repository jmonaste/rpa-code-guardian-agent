# PROD: apply the n8n node allowlist with Helm

Commands to deploy the `NODES_INCLUDE` / `NODES_EXCLUDE` change to PROD from the feature branch, with the official n8n Helm chart 1.17.0 (n8n 2.44.5). No image or chart change.

| Where | Shell |
|---|---|
| **Laptop** | Git Bash (repository root, feature branch) |
| **Web terminal** | OpenShift web terminal (bash). It has `oc` but **no `helm`**: step 3 gets it |

## Placeholders

| Placeholder | Meaning |
|---|---|
| `<prod-ns>` | PROD namespace |
| `<test-ns>` | Test namespace (has registry Secrets with access to the proxy cache) |
| `<registry-secret>` | Registry Secret with pull access to the Docker Hub proxy cache |
| `<registry>` | Registry host |
| `<proxy-cache-project>` | Harbor project that proxies Docker Hub |
| `<release>` | Helm release name (`n8n`) |
| `<rev>` | Helm revision deployed before the upgrade |

---

## 1. Runner config check (laptop)

The README post-install step 1 replaces the runner ConfigMap. Check first that Git and PROD already match:

```
oc get cm n8n-runner-config -n <prod-ns> -o jsonpath='{.data.n8n-task-runner\.json}' > /tmp/prod-runner-live.json
diff -w --strip-trailing-cr /tmp/prod-runner-live.json environments/prod/n8n-task-runner.json && echo "IGUALES"
rm /tmp/prod-runner-live.json
```

`IGUALES`: skip the runner ConfigMap step. Any difference: stop and review it first.

## 2. Send the files to the web terminal (laptop)

```
git branch --show-current
git status --short
oc get cm helm-prod-bundle -n <prod-ns>
git archive --format=tar.gz -o bundle.tar.gz HEAD charts/n8n environments/prod
ls -l bundle.tar.gz
oc create configmap helm-prod-bundle -n <prod-ns> --from-file=bundle.tar.gz
oc label configmap helm-prod-bundle -n <prod-ns> commit=$(git rev-parse --short HEAD)
rm bundle.tar.gz
```

- `git status --short` empty: the bundle takes the commit, not the working tree.
- `oc get cm` must answer `NotFound` before creating it.
- Bundle under 1,000,000 bytes (ConfigMap limit is 1 MiB).

## 3. Get `helm` in the web terminal (web terminal)

Recent web terminal images no longer ship `helm`. Copy the binary out of a container image through the registry proxy cache. `oc image extract` only **pulls**: it pushes nothing and deploys nothing.

```
oc extract secret/<registry-secret> -n <test-ns> --keys=.dockerconfigjson --to=/tmp/auth --confirm
jq -r '.auths | keys[]' /tmp/auth/.dockerconfigjson
mkdir -p ~/bin
oc image extract <registry>/<proxy-cache-project>/alpine/helm:3.16.4 \
  --path /usr/bin/helm:$HOME/bin \
  --registry-config /tmp/auth/.dockerconfigjson \
  --filter-by-os=linux/amd64 --confirm
rm -rf /tmp/auth
chmod +x ~/bin/helm
export PATH=$HOME/bin:$PATH
helm version
```

| Result | Action |
|---|---|
| `unauthorized` / `denied` | Use another registry Secret with access to the proxy cache |
| `manifest unknown` | Try another tag (`alpine/helm:3.16.3`, `alpine/helm:3`) |
| `helm version` shows `v3.x` | Go on |

`alpine/helm` is a community image that packages the official Helm binary. If the web terminal restarts, `~/bin` may be lost: repeat this step.

## 4. Compare deployed vs new, without applying (web terminal)

```
oc project <prod-ns>
rm -rf /tmp/deploy && mkdir -p /tmp/deploy && cd /tmp/deploy
oc extract configmap/helm-prod-bundle --to=. --confirm
tar xzf bundle.tar.gz && rm bundle.tar.gz
grep -c "NODES_" environments/prod/values.yaml
helm history <release> | tail -3
helm get manifest <release> > /tmp/before.yaml
helm template <release> charts/n8n -f environments/prod/values.yaml -n <prod-ns> > /tmp/after.yaml
diff /tmp/before.yaml /tmp/after.yaml
```

- `grep -c` must print `2`.
- Note the `deployed` revision from `helm history`: it is `<rev>` for a rollback.
- **The diff must show only the new `NODES_INCLUDE` and `NODES_EXCLUDE` entries** (main and worker Deployments). Any other difference: stop.

Server-side dry run:

```
helm upgrade <release> charts/n8n -f environments/prod/values.yaml -n <prod-ns> --dry-run=server > /dev/null && echo "DRY_RUN_OK"
```

## 5. Upgrade (web terminal)

```
helm upgrade <release> charts/n8n -f environments/prod/values.yaml -n <prod-ns>
oc rollout status deployment/n8n-main -n <prod-ns> --timeout=300s
```

No `--reuse-values`: the values file is the full source.

## 6. Post-upgrade steps (web terminal)

The official chart does not apply `strategy` to the worker and does not mount the corporate CA in the task-runner sidecar. Re-apply after every upgrade (repository README, post-install steps 3 to 5):

```
oc patch deployment n8n-worker -n <prod-ns> \
  -p '{"spec":{"strategy":{"rollingUpdate":{"maxSurge":0,"maxUnavailable":1}}}}'

oc patch deployment n8n-worker -n <prod-ns> --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/1/volumeMounts/-","value":{"name":"ca-certs-volume","mountPath":"/etc/ssl/corp","readOnly":true}}]'

oc rollout status deployment/n8n-worker -n <prod-ns> --timeout=300s
oc exec -n <prod-ns> deployment/n8n-worker -c task-runner -- ls -l /etc/ssl/corp/ca-bundle.crt
```

If the second patch fails with a duplicate `mountPath`, the mount survived the upgrade: go on.

## 7. Verify (web terminal + UI)

```
oc get pods -n <prod-ns>
for d in n8n-main n8n-worker; do echo "== $d"; oc set env deploy/$d -n <prod-ns> --list | grep NODES_ | cut -c1-80; done
```

- Main `1/1`, workers `2/2`.
- `NODES_INCLUDE` and `NODES_EXCLUDE` on both Deployments.
- UI: **Execute Command** and **Local File Trigger** no longer appear in the nodes panel; an allowed node (HTTP Request, Code) still works.

## 8. Clean up

Web terminal:

```
rm -rf /tmp/deploy /tmp/before.yaml /tmp/after.yaml
oc delete configmap helm-prod-bundle -n <prod-ns>
```

Merge request: comment that PROD was deployed from the branch, and merge it so `main` matches PROD. Until then, do not run `helm upgrade` on PROD from `main`.

## Rollback

```
helm rollback <release> <rev> -n <prod-ns>
```

Then repeat step 6. No database change is involved: the rollback only removes the two variables.
