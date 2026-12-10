# n8n node allowlist on OpenShift with a ConfigMap, step by step

A hands-on guide to make an n8n instance on OpenShift load **only the nodes approved in a node registry**, and to keep that list up to date without editing the Helm values file by hand every time the registry changes.

You will:

1. **Understand** how n8n decides which nodes to load, and what happens when the variable is malformed.
2. **Set up**, once, the ConfigMap that holds the list and connect n8n to it.
3. **Operate**: generate, review and apply a registry change with one script and three commands.
4. **Automate** as much of that cycle as you want, without removing the human review.

> **OpenShift and Kubernetes.** OpenShift runs on Kubernetes. The objects this guide uses (ConfigMap, Deployment, Role, RoleBinding, ServiceAccount) are Kubernetes objects that OpenShift uses as they are, and `oc` accepts the same commands as `kubectl` and a few more. What is specific to OpenShift is in section 4.3. On plain Kubernetes, everything works by replacing `oc` with `kubectl` and "project" with "namespace".

Spanish version: [GUIA-ES.md](GUIA-ES.md). Placeholders `<...>` and files are listed in the [README](README.md).

> The n8n behaviour in chapter 2 was read from the n8n source code (`master` branch, December 2026): `packages/@n8n/config/src/configs/nodes.config.ts`, `packages/core/src/nodes-loader/` and `packages/cli/src/server.ts`. The scripts have 27 automated tests. The `oc` and `helm` commands are standard, but **they have not been run against a real cluster**: try everything in a development environment first.

---

## 1. The problem

An n8n instance ships with several hundred nodes. Each one is a way for data to enter or leave, or to act on a system. In a governed platform only reviewed nodes should be available, and the list of approved ones lives in a **node registry** (a `registry.toml` file in a repository).

The first version of the restriction is usually done like this:

1. Someone runs a script that turns the registry into a JSON list.
2. They paste that list into the Helm values file, in an environment variable.
3. They run `helm upgrade`.

It works, but every registry change repeats the three steps by hand, the list is mixed with the rest of the chart configuration, and pasting mistakes are easy. This guide moves the list into an object of its own, a **ConfigMap**, and turns the cycle into "generate → review → apply".

---

## 2. How n8n decides which nodes to load

n8n decides **at start-up** which node types it loads. A node that is not loaded does not appear in the editor's node panel, and workflows that use it cannot run.

| Variable | Default | Effect |
|---|---|---|
| `NODES_INCLUDE` | `[]` (all nodes load) | Allowlist: only these types are loaded |
| `NODES_EXCLUDE` | `["n8n-nodes-base.executeCommand", "n8n-nodes-base.localFileTrigger"]` | Denylist: these types are not loaded |

### 2.1 Things worth knowing

| # | Note | Why it matters |
|---|---|---|
| N1 | Both variables are **a JSON array in a string**. If the value is not valid JSON, or not an array of strings, n8n **silently ignores it** and uses `[]`. It does not fail at start-up and logs nothing. | A malformed `NODES_INCLUDE` is the same as no list: **every node loads**. A malformed `NODES_EXCLUDE` drops the two default blocks. That is why the script validates the JSON and the verification compares what was actually loaded (step 7). |
| N2 | A node in both lists is **not loaded**: n8n applies the allowlist first and the denylist after. | Writing `NODES_EXCLUDE` with its default value keeps the two dangerous nodes blocked even if someone approves them by mistake. The script refuses to generate a list that contains them, so the mistake gets fixed in the registry. |
| N3 | The variables use the **technical type**: `<npm package>.<node name>`, e.g. `n8n-nodes-base.if` or `@n8n/n8n-nodes-langchain.agent`. Not the name shown in the editor. | A misspelt name raises no error: that node just does not load. |
| N4 | Triggers are separate types (`gmail` and `gmailTrigger`), and core nodes count too (If, Set, Merge, Schedule Trigger, Sticky Note...). | Without the core nodes nobody can build a workflow. They must be in the registry. |
| N5 | Custom nodes take the name of their npm package: package `n8n-nodes-example` with node `ticketReader` is `n8n-nodes-example.ticketReader`. | The registry uses the `CUSTOM.` prefix and the script replaces it with the package name. |
| N6 | In queue mode, the main pod and the workers load nodes separately. | The variables must reach **every** n8n Deployment. |
| N7 | n8n reads the variables **only at start-up**. | Changing the list changes nothing until the pods restart. |
| N8 | The catalogue of loaded nodes is at `/types/nodes.json`, and that path **requires a logged-in session**. | To check the list, open that URL in the browser with your session and save the file. |

> **A caveat about `NODES_INCLUDE`.** The n8n documentation and its configuration examples use the full type (`n8n-nodes-base.hackerNews`). In the loader code, some paths appear to compare `NODES_INCLUDE` against the short node name. In practice a list of full types works (it was tested by hand on an n8n 2.44.x instance), but **always check it on your version** with step 7: it is the only way to know what was actually loaded.

---

## 3. The solution: a ConfigMap generated from the registry

A **ConfigMap** is an OpenShift object (a Kubernetes one, really) that stores key-value pairs. A pod can read an environment variable from a ConfigMap instead of carrying the value in its definition. The Helm values file then only says "read `NODES_INCLUDE` from the ConfigMap `n8n-node-allowlist`", and that line never changes again. The list lives in the ConfigMap, and the ConfigMap is generated from the registry.

```mermaid
flowchart LR
  R["registry.toml<br/>registry repository"] -->|"script<br/>registry_to_configmap.py"| F["k8s/n8n-node-allowlist.yaml<br/>deployment repository"]
  F -->|"merge request<br/>someone reviews the diff"| M["main branch"]
  M -->|"oc apply"| C[("ConfigMap<br/>n8n-node-allowlist")]
  C -->|"variables at start-up<br/>(oc rollout restart)"| P1["main pod"]
  C --> P2["workers"]
  H["values-&lt;env&gt;.yaml<br/>valueFrom: configMapKeyRef<br/>(does not change)"] -.->|"helm upgrade<br/>once"| P1
  H -.-> P2
```

### 3.1 What you gain and what it costs

| | List written in the Helm values | List in a ConfigMap |
|---|---|---|
| Changing the list | Edit values + `helm upgrade` | Generate + `oc apply` + restart |
| Values file | Changes with every registry version | Does not change |
| Diff in review | One long line with the whole JSON | One node per line: you see what comes in and what goes out |
| Going back | `helm rollback` | Revert the commit and apply it again (chapter 7) |
| Risk when applying | The `upgrade` pulls the image again | The restart pulls it again too (N11) |

### 3.2 More things worth knowing

| # | Note | Why it matters |
|---|---|---|
| N9 | **Helm does not merge lists, it replaces them.** If you put the list in a second values file with its own `extraEnv`, you wipe the other variables of the first one. | This is the main reason to move the list out of the values, and not just into another values file. |
| N10 | The ConfigMap sits **outside Helm**: `oc apply` creates it, not the chart. | `helm rollback` does not revert it, and if the chart ever tries to create an object with the same name, Helm fails with "already exists". Use a name the chart does not use. |
| N11 | With the `RollingUpdate` strategy, `oc rollout restart` creates new pods **before** removing the old ones. If the image cannot be pulled (for example because the image registry blocks an image whose vulnerability scan is in error), the old pods keep serving. With `Recreate`, the old pods stop first. | Always restart with `rollout restart`, never by deleting pods. Check each Deployment's strategy (`oc get deploy <n8n-main> -o jsonpath='{.spec.strategy.type}'`): with `Recreate` the restart interrupts the service for a few seconds, and if the image cannot be pulled, leaves it down. Before restarting, always check the image's scan status. |
| N12 | `rollout restart` only adds the annotation `kubectl.kubernetes.io/restartedAt` to the pod template. Helm 3 keeps it on the next `upgrade`. | It is the only change made outside Helm to an object of the chart. Any other change to the Deployments goes through Helm. |
| N13 | With `configMapKeyRef` and `optional: false` (the default), if the ConfigMap does not exist, new pods do not start (`CreateContainerConfigError`). | Fails closed: no list, nothing starts. Create the ConfigMap **before** the `helm upgrade` that uses it. |
| N14 | The script writes the JSON with one node per line. A line break is valid whitespace in JSON. | The Git diff is readable. Step 7 confirms that n8n reads it correctly. |

---

## 4. Preparation

### 4.1 What you need

| # | Item | Notes |
|---|---|---|
| 1 | n8n deployed with Helm in an OpenShift 4 project | A version that already honours `NODES_INCLUDE` |
| 2 | The names of the project and of the n8n Deployments | `<project>`, `<n8n-main>` and, in queue mode, `<n8n-worker>` (section 4.3) |
| 3 | Access to the registry repository (`registry.toml`) | Read access; note the commit you use |
| 4 | The deployment repository (Helm values) | Where the script and the ConfigMap will live |
| 5 | Python 3.11 or later | Standard library only (`tomllib`) |
| 6 | The `oc` client, logged in (`oc login`), and `helm`, on your machine or in the console web terminal (step 3.1) | `edit` or `admin` role in the project: create a ConfigMap and restart the Deployments |
| 7 | The npm package name of your custom nodes | `<custom-package>`, e.g. `n8n-nodes-example` |

### 4.2 What the registry looks like

The script only reads the `[[node]]` entries. From each one it uses two fields:

```toml
[[node]]
type = "CUSTOM.governedKnowledge"   # technical type; CUSTOM. = own package
status = "approved"                 # only approved entries are included
component_kind = "node (custom)"    # only for the summary
```

The other fields (`allowed_actions`, `approved_by`, the `[policy.*]` and `[[human_approval]]` tables) are used by the CI workflow validation, not by this list. A full example is in [`examples/registry.example.toml`](examples/registry.example.toml).

### 4.3 OpenShift specifics

| # | Topic | What is different on OpenShift | What to do |
|---|---|---|---|
| O1 | **Project** | A project is a Kubernetes namespace with its own permissions and quotas. Every object in this guide lives in the n8n project. | Start with `oc project <project>`. The guide's commands also carry `-n <project>` so they do not depend on the active project. |
| O2 | **Deployment or DeploymentConfig** | OpenShift has an older object of its own, `DeploymentConfig`, deprecated since version 4.14. `oc rollout restart` does not work with it. | Check what you have: `oc get deploy,dc -n <project>`. With Helm they are normally Deployments. If they were DeploymentConfigs, replace `oc rollout restart deployment/<x>` with `oc rollout latest dc/<x>`. |
| O3 | **Random user in the pods** | With the `restricted-v2` security context constraint (SCC), containers run as a random user, not the image's user. | It does not affect environment variables. It does affect the writable paths in step 4: use `/tmp` or the n8n data folder. |
| O4 | **Service account tokens** | Since OpenShift 4.16, a permanent token is no longer created for each service account. | For the level 3 CI job, a short-lived token (`oc create token`) or a Secret of type `kubernetes.io/service-account-token` (section 8.2). The cluster administrators decide. |
| O5 | **Image registry** | The n8n image may come from the OpenShift integrated registry or from an external one that scans for vulnerabilities and blocks images. | Before each restart, check the image's scan status (N11). |
| O6 | **Web console** | Almost everything the guide does with `oc` can be seen in the console. | In the *Administrator* view: *Workloads → ConfigMaps* for the list and *Workloads → Deployments* for the restart and its pods. Menu names can change between versions. |

---

## 5. Initial setup (once)

### Step 1. Copy the files to the deployment repository

Copy the `scripts/`, `tests/` and `examples/` folders of this guide, as they are, to the deployment repository. The tests find the scripts and the examples by those relative paths. A possible layout:

```text
deployment-repository/
├── helm/
│   └── values-<env>.yaml
├── k8s/
│   └── n8n-node-allowlist.yaml      ← generated by the script, versioned
└── tools/node-allowlist/
    ├── scripts/
    │   ├── registry_to_configmap.py
    │   └── check_allowlist.py
    ├── tests/test_allowlist.py
    └── examples/                    ← example registry and ConfigMap
```

Check that the tests pass on your machine:

```bash
python -m unittest discover -s tools/node-allowlist/tests -v
```

You should see 27 tests and `OK`.

### Step 2. Generate the ConfigMap for the first time

Download `registry.toml` at the commit you want to use and run:

```bash
python tools/node-allowlist/scripts/registry_to_configmap.py <path>/registry.toml \
  --custom-package <custom-package> \
  --source-ref "registry@<commit>" \
  --output k8s/n8n-node-allowlist.yaml
```

The screen shows a summary: how many types, how many of each kind, which entries are skipped (those not approved) and which nodes come in (`+`) or go out (`-`). The file looks like this (shortened):

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: n8n-node-allowlist
  annotations:
    node-allowlist/source-ref: "registry@<commit>"
    node-allowlist/registry-sha256: "…"
    node-allowlist/node-count: "12"
data:
  NODES_INCLUDE: |-
    [
      "@n8n/n8n-nodes-langchain.agent",
      "n8n-nodes-base.if",
      "n8n-nodes-example.governedKnowledge"
    ]
  NODES_EXCLUDE: |-
    [
      "n8n-nodes-base.executeCommand",
      "n8n-nodes-base.localFileTrigger"
    ]
```

The script **refuses to write** (exit code 1) if:

| Check | Why |
|---|---|
| A `type` is not of the form `<package>.<node>` | A misspelt name does not load and nobody notices (N3) |
| An approved node is in `NODES_EXCLUDE` | n8n would not load it (N2); fix the registry |
| No approved node is left | An empty list loads **every** node (N1) |
| More than 5 nodes are removed compared with the previous file | Usually a truncated or badly merged registry. If it is intended, run again with `--allow-removals` |

It also checks that the JSON it wrote reads back the same, and it always writes the same content for the same registry, with LF line endings.

If you need types that are not in the registry, put them in a text file, one per line, and pass it with `--extra`. Normally you do not need to: the core nodes should be in the registry.

### Step 3. Check that the chart accepts `valueFrom`

Not every chart lets a variable be read from a ConfigMap. Add the block from [`helm/values-allowlist.snippet.yaml`](helm/values-allowlist.snippet.yaml) to your values file, under the key your chart uses for extra variables. Remove from that same list the old `NODES_INCLUDE` and `NODES_EXCLUDE` entries with `value:`.

```yaml
config:
  extraEnv:
    - name: NODES_INCLUDE
      valueFrom:
        configMapKeyRef:
          name: n8n-node-allowlist
          key: NODES_INCLUDE
    - name: NODES_EXCLUDE
      valueFrom:
        configMapKeyRef:
          name: n8n-node-allowlist
          key: NODES_EXCLUDE
```

Then render the chart without deploying anything:

```bash
helm template n8n <chart> -f helm/values-<env>.yaml > rendered.yaml
```

Open `rendered.yaml` and search for `NODES_INCLUDE`. It must appear **in every n8n Deployment** (main and workers) like this:

```yaml
        - name: NODES_INCLUDE
          valueFrom:
            configMapKeyRef:
              key: NODES_INCLUDE
              name: n8n-node-allowlist
```

| What you see | What it means | What to do |
|---|---|---|
| `valueFrom` in every Deployment | The chart copies the list as it is | Go on to step 4 |
| Missing in the workers | The key only reaches the main pod | Use the workers' key (often `worker.extraEnv`) or a shared key |
| `value: ""` or `value: null` | The chart only accepts `name` / `value` pairs | Look for a key like `extraEnvFrom` or `envFrom` with `configMapRef` (loads every key of the ConfigMap as a variable). If there is none, ask for it to be added to the chart |

Delete `rendered.yaml` when you are done.

#### Step 3.1. No Helm on your machine: render from the OpenShift web terminal

`helm template` does not connect to the cluster: it combines the chart with the values file and writes the result. So it does not matter where it runs. If your machine only has `oc`, use the web terminal of the OpenShift console, which already ships `helm`, and hand it the files through a temporary ConfigMap.

| # | What you need | Notes |
|---|---|---|
| 1 | The console web terminal | Added by the *Web Terminal* operator, which the cluster administrators install. Open it with the `>_` icon in the console's top bar |
| 2 | `oc` on your machine, logged in | To create the temporary ConfigMap. The commands in this step are the same in PowerShell and bash |
| 3 | The chart | From a Helm repository, an OCI registry or a folder of the deployment repository |

**1. On your machine, upload the files to a temporary ConfigMap.** Do it with the `valueFrom` block already added to the values file:

```bash
oc create configmap helm-render-input -n <project> --from-file=values.yaml=helm/values-<env>.yaml
```

If the chart is a folder of the repository, package it and upload it in the same ConfigMap (`tar` ships with Windows 10 and 11):

```bash
tar -czf n8n-chart.tgz -C <folder-that-contains-the-chart> <chart-folder>
oc create configmap helm-render-input -n <project> --from-file=values.yaml=helm/values-<env>.yaml --from-file=chart.tgz=n8n-chart.tgz
```

A ConfigMap holds up to 1 MiB in total. A packaged chart is usually a few tens of KB.

> **If the values file holds passwords or keys**, do not put it in a ConfigMap: anyone with read access to the project can read it. Use a Secret with the same options (`oc create secret generic helm-render-input …`) and, in the terminal, `oc extract secret/helm-render-input`.

**2. In the console, open the web terminal and fetch the files.**

```bash
helm version
mkdir -p ~/render && cd ~/render
oc extract configmap/helm-render-input -n <project> --to=.
ls -l
```

`oc extract` writes one file per ConfigMap key: `values.yaml` and, if you uploaded it, `chart.tgz`.

**3. Render.** Use the same chart version that is deployed: `helm list -n <project>` shows it in the `CHART` column.

```bash
# Chart from a Helm repository
helm repo add <repo> <repository-url>
helm template n8n <repo>/<chart> --version <chart-version> -f values.yaml > rendered.yaml

# Chart from an OCI registry
helm template n8n oci://<registry>/<path>/<chart> --version <chart-version> -f values.yaml > rendered.yaml

# Chart packaged in point 1
helm template n8n ./chart.tgz -f values.yaml > rendered.yaml
```

**4. Review the result in the terminal itself.**

```bash
grep -nE '^kind:|^  name:|name: NODES_(INCLUDE|EXCLUDE)|configMapKeyRef' rendered.yaml
```

You get the kind and name of each object and, under each Deployment, the two variables. Every n8n Deployment must show `NODES_INCLUDE` and `NODES_EXCLUDE`, each followed by a `configMapKeyRef` line. To see a whole block, `grep -n -A5 'name: NODES_INCLUDE' rendered.yaml`. Read what you see with the table in step 3.

**5. Clean up.**

```bash
rm -rf ~/render
oc delete configmap helm-render-input -n <project>
```

The second command works in the web terminal or on your machine. If you will run the `helm upgrade` of step 6 from the web terminal, keep the temporary ConfigMap until then.

| # | Worth knowing | Consequence |
|---|---|---|
| T1 | The web terminal's home folder is not kept: the terminal closes after a while without use | If it closes, repeat point 2; the files are still in the ConfigMap |
| T2 | `helm template` does not ask the cluster for its Kubernetes version: it uses a default one | If the chart changes with the version, add `--kube-version <version>` (`oc version` shows it) |
| T3 | The web terminal uses your console user, with your permissions | Being able to create and read ConfigMaps in the project is enough |

### Step 4. Review the workflows that would stop working

Before applying a list, see which workflows use nodes that are not in it. Export the workflows from the main pod:

```bash
oc exec deploy/<n8n-main> -- n8n export:workflow --all --output=/tmp/workflows.json
oc exec deploy/<n8n-main> -- cat /tmp/workflows.json > workflows.json
oc exec deploy/<n8n-main> -- rm /tmp/workflows.json
```

And compare them with the list:

```bash
python tools/node-allowlist/scripts/check_allowlist.py \
  --configmap k8s/n8n-node-allowlist.yaml --workflows workflows.json
```

Each line is an affected workflow, with its id, its name, whether it is active and the nodes that are not allowed:

```text
workflow 12 'Ticket intake' (active) uses: n8n-nodes-base.ssh
```

Talk to the owners of those workflows before going on. The exported file does not contain credential secrets, but it does contain the workflows' content: delete it when you are done.

> The pod runs as a random user (O3). If `/tmp` is not writable, use the n8n data folder.

### Step 5. Create the ConfigMap in the cluster

The ConfigMap first, Helm after (N13):

```bash
oc project <project>
oc apply -f k8s/n8n-node-allowlist.yaml -n <project>
oc get configmap n8n-node-allowlist -n <project>
```

Creating the ConfigMap changes nothing in n8n yet: no pod reads it. In the console you will find it under *Workloads → ConfigMaps* (O6).

### Step 6. Connect n8n to the ConfigMap with Helm

This is the only `helm upgrade` of the setup. Before it:

1. **Check the image** in the image registry: the tag the values file uses, and a vulnerability scan that finished without error and without critical vulnerabilities. An `upgrade` creates new pods and pulls the image again.
2. **Note the current revision**, in case you need to go back: `helm history n8n -n <project>`.

Then:

```bash
helm upgrade n8n <chart> -f helm/values-<env>.yaml -n <project>
oc rollout status deployment/<n8n-main> -n <project> --timeout=10m
oc rollout status deployment/<n8n-worker> -n <project> --timeout=10m
```

Without Helm on your machine, run these commands in the web terminal with the files from step 3.1: `-f values.yaml` and the same chart you used to render.

If the new pods do not start, the old ones keep serving if the Deployment uses `RollingUpdate` (N11). Go back with `helm rollback n8n <previous-revision> -n <project>` and find the cause with `oc describe pod <pod>`.

Commit the generated ConfigMap and the values file change together, with the registry commit in the message.

### Step 7. Verify

Three checks, from the quickest to the most reliable:

**1. The variable reaches the pod**, in the main pod and in a worker. First the definition: OpenShift tells you where each variable comes from.

```bash
oc set env deployment/<n8n-main> --list -n <project>
```

You should see `# NODES_INCLUDE from configmap n8n-node-allowlist, key NODES_INCLUDE`, and the same for `NODES_EXCLUDE`. Repeat with `<n8n-worker>`. Then the value the running pod sees:

```bash
oc exec deploy/<n8n-main> -n <project> -- printenv NODES_INCLUDE
oc exec deploy/<n8n-worker> -n <project> -- printenv NODES_INCLUDE
```

**2. n8n loaded exactly the list.** Open `https://<n8n-host>/types/nodes.json` in the browser while logged in, save the page as `nodes.json` and run:

```bash
python tools/node-allowlist/scripts/check_allowlist.py \
  --configmap k8s/n8n-node-allowlist.yaml --nodes-json nodes.json
```

| Message | What it means |
|---|---|
| `0 finding(s)` | What was loaded matches the list |
| `not loaded (misspelt or package missing)` | A type in the list does not exist in this instance: misspelt name, or custom package not installed in the image |
| `loaded but not in the allowlist (filter not applied?)` | The list is not being applied. If hundreds show up, n8n ignored the variable (N1) |

The tool variants that n8n generates for agents (`<node>Tool`) are accepted when their base node is in the list.

**3. In the editor:** the node panel shows only registry nodes, the custom nodes appear, a node that is not in the list cannot be found, and a test workflow runs end to end. Keep the screenshots as evidence.

---

## 6. When the registry changes

Once set up, every registry change is this:

```mermaid
sequenceDiagram
  participant P as Platform person
  participant G as Deployment repository
  participant K as Cluster
  P->>P: 1. Download registry.toml (commit X)
  P->>G: 2. Generate the ConfigMap and open a merge request
  Note over G: 3. Review: one node per line (+ / -)
  G->>G: 4. Merge
  P->>K: 5. oc apply + rollout restart
  P->>K: 6. Verify (step 7)
```

**1-2. Generate and propose.**

```bash
git switch -c chore/node-allowlist-<commit>
python tools/node-allowlist/scripts/registry_to_configmap.py <path>/registry.toml \
  --custom-package <custom-package> --source-ref "registry@<commit>" \
  --output k8s/n8n-node-allowlist.yaml
git commit -m "chore: node allowlist from registry@<commit>" -- k8s/n8n-node-allowlist.yaml
```

If the registry changed but not in its approved nodes (for example, only in the policies), the script says `no change` and leaves the file alone.

**3-4. Review and merge.** The reviewer sees exactly which nodes come in and go out. If any goes out, repeat step 4 of the setup to find which workflows break.

**5. Apply.** From the updated main branch:

```bash
oc diff -f k8s/n8n-node-allowlist.yaml -n <project>
oc apply -f k8s/n8n-node-allowlist.yaml -n <project>
oc rollout restart deployment/<n8n-main> deployment/<n8n-worker> -n <project>
oc rollout status deployment/<n8n-main> -n <project> --timeout=10m
oc rollout status deployment/<n8n-worker> -n <project> --timeout=10m
```

`oc diff` shows what will change in the cluster and applies nothing. Before the restart, check the image as in step 6 (N11).

**6. Verify** with step 7.

Helm is not needed at any point.

---

## 7. Going back

| Situation | What to do |
|---|---|
| The new pods do not start after the restart | Check the events in the console (*Workloads → Deployments*, *Events* tab) or with `oc get events -n <project>`. With `RollingUpdate`, the old ones keep serving. `oc rollout undo deployment/<n8n-main>` goes back to the previous template, but **the pods will read the ConfigMap as it is now**: if the list is the problem, fix the list |
| The new list breaks something | `git revert` the ConfigMap commit, `oc apply` and `rollout restart`. The Git history is the history of the list |
| You need to go back to before the setup | `helm rollback` to the revision noted in step 6. The pods read the list written in the values again (if there was one). The ConfigMap stays in the cluster, unused |

Never edit by hand (`oc edit`) an object that the chart manages. The only exception is the `rollout restart` annotation (N12).

---

## 8. Automating: three levels

The goal is not to remove people, but to remove their mechanical work. Each level builds on the previous one, and you can stop at any of them.

```mermaid
flowchart TB
  subgraph N1["Level 1 · CI checks"]
    A1["Every merge request:<br/>tests<br/>and --check"]
  end
  subgraph N2["Level 2 · CI proposes"]
    A2["Scheduled pipeline:<br/>generates and opens the merge request if something changed"]
  end
  subgraph N3["Level 3 · CI applies at the press of a button"]
    A3["After the merge: manual job<br/>oc apply + rollout restart + status"]
  end
  N1 --> N2 --> N3
  H1(["Person: reviews and merges"]) -.-> N2
  H2(["Person: presses ▶"]) -.-> N3
```

| Level | What the machine does | What the person does | What it needs |
|---|---|---|---|
| 1 | On every merge request, runs the tests and checks with `--check` that the repository's ConfigMap is what the registry produces | Generates, reviews and applies | Read access to the registry repository from CI |
| 2 | Every night (or when the registry changes) generates the list and, if it changed, opens a merge request | Reviews and merges; applies | Also, permission for CI to push a branch |
| 3 | After the merge, prepares a manual job that applies and restarts | Reviews, merges and presses ▶ | Also, a cluster service account with minimal permissions |

If your team decided that nodes are enabled manually at each deployment, levels 2 and 3 still respect it: the machine prepares and a person decides at two points (merging and pressing ▶).

### 8.1 The example pipeline

[`ci/gitlab-ci.example.yml`](ci/gitlab-ci.example.yml) has the three jobs in GitLab CI syntax. What matters:

- **The registry is downloaded with a read-only token** stored as a masked, protected CI variable. It is never in the file or in the repository URL.
- **Level 2 opens the merge request with `git push` options** (`-o merge_request.create`), without calling the API.
- **Level 3 is `when: manual`** and uses `resource_group` so that two deployments never run at once.
- **The level 1 `--check` only compares the lists.** A registry change that does not touch the nodes does not break merge requests.

### 8.2 The level 3 service account

[`k8s/rbac-allowlist-deployer.yaml`](k8s/rbac-allowlist-deployer.yaml) defines a service account that can only:

- read and update the ConfigMap `n8n-node-allowlist` (no other);
- restart and follow the two n8n Deployments (no other);
- read ReplicaSets and pods so that `rollout status` can report progress.

OpenShift (like Kubernetes) cannot restrict `create` by name, so a person with the `admin` or `edit` role in the project creates the ConfigMap once (step 5) and the account only updates it.

**The CI token.** Since OpenShift 4.16 there is no automatic permanent token (O4). Two options:

| Option | How | Keep in mind |
|---|---|---|
| Short-lived token | `oc create token n8n-allowlist-deployer -n <project> --duration=<time>` | It expires: renew it in the CI variable. The cluster may cap the maximum duration |
| Permanent token | A Secret of type `kubernetes.io/service-account-token` with the annotation `kubernetes.io/service-account.name: n8n-allowlist-deployer` (there is one commented out in the YAML) | It does not expire: if it leaks, it works until the Secret is deleted |

The token goes in a masked, protected CI variable, never in the repository. Someone with the `admin` role in the project can create the Role and the RoleBinding, but cannot grant permissions they do not have. This account and its token must be approved by the security and cluster owners.

### 8.3 Other ways to restart

| Option | How it works | When |
|---|---|---|
| `oc rollout restart` (this guide) | A person or CI restarts after `oc apply` | Always works; needs nothing else in the cluster |
| A Reloader-type operator | Watches the ConfigMap and restarts the Deployments by itself | If the cluster already has it and it is approved. You lose control over when the restart happens |
| A ConfigMap with a hash in its name | Each list is a new ConfigMap and the values file points to the latest | Forces a Helm upgrade for every change: back to the version without a ConfigMap |

---

## 9. Troubleshooting

| Symptom | Likely cause | What to do |
|---|---|---|
| Every node shows up | n8n ignored `NODES_INCLUDE`: invalid JSON, empty variable, or the variable does not reach the pod (N1) | `printenv` in the pod; regenerate with the script; review step 3 |
| A custom node is missing | Package name different from `--custom-package`, or the package is not in the image | Find the real type in `/types/nodes.json` |
| Workers run nodes the editor does not show (or the other way round) | The variable reaches only one of the Deployments (N6) | Step 3: `valueFrom` must be in all of them |
| `CreateContainerConfigError` | The ConfigMap does not exist or the key is misspelt (N13) | `oc get configmap n8n-node-allowlist`; check the keys |
| `oc rollout restart` says the resource does not exist or cannot be restarted | n8n is deployed as a `DeploymentConfig` (O2) | `oc rollout latest dc/<name>` |
| I changed the ConfigMap and nothing happens | n8n only reads the variables at start-up (N7) | `oc rollout restart` |
| `ErrImagePull` or `ImagePullBackOff` after the restart | The image registry blocks the image (for example, a scan in error) | With `RollingUpdate` the old pods keep serving. Ask for the image to be scanned again; do not restart until then |
| `ERROR: … would be removed` | More nodes are removed than usual | Check the registry; if it is right, `--allow-removals` |
| `ERROR: … blocked by NODES_EXCLUDE` | `executeCommand` or `localFileTrigger` was approved | Fix the registry |
| `helm upgrade` fails with "already exists" | The chart tries to create a ConfigMap with the same name (N10) | Change the name with `--name` and in the values |

---

## 10. Limits

| Limit | Consequence | What covers it |
|---|---|---|
| The list works per node, not per operation | Every operation of an approved node is visible, even if the registry marks some as not allowed | Workflow validation in CI, and trimmed custom nodes |
| Integrations that n8n generates from a credential run on top of the HTTP Request node | If HTTP Request is in the list, those integrations are not filtered | Decide whether HTTP Request stays; cover it in CI |
| The list is applied at start-up | Between the registry change and the restart, the instance lags behind | `--check` in CI and the `source-ref` annotation on the ConfigMap |
| The ConfigMap is not secret | Anyone with read access to the project sees the list | It is not sensitive; put nothing else in it |

---

## 11. References

1. [n8n — Nodes environment variables](https://docs.n8n.io/deploy/host-n8n/configure-n8n/basic-configuration/use-environment-variables/nodes)
2. [n8n — Block access to nodes](https://docs.n8n.io/deploy/host-n8n/configure-n8n/security/block-specific-nodes)
3. [n8n — Source code: `nodes.config.ts`](https://github.com/n8n-io/n8n/blob/master/packages/%40n8n/config/src/configs/nodes.config.ts)
4. [n8n — Source code: `directory-loader.ts`](https://github.com/n8n-io/n8n/blob/master/packages/core/src/nodes-loader/directory-loader.ts)
5. [n8n — CLI: exporting workflows](https://docs.n8n.io/deploy/host-n8n/configure-n8n/use-the-command-line)
6. [OpenShift 4.18 — Deployments (and deprecated DeploymentConfigs)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/building_applications/deployments)
7. [OpenShift 4.18 — Security context constraints (SCC)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/authentication_and_authorization/managing-pod-security-policies)
8. [OpenShift 4.18 — Service accounts and their tokens](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/authentication_and_authorization/understanding-and-creating-service-accounts)
9. [OpenShift 4.18 — RBAC](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/authentication_and_authorization/using-rbac)
10. [OpenShift 4.18 — The `oc` CLI](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/cli_tools/openshift-cli-oc)
11. [Kubernetes — ConfigMaps](https://kubernetes.io/docs/concepts/configuration/configmap/)
12. [Kubernetes — Define environment variables from a ConfigMap](https://kubernetes.io/docs/tasks/configure-pod-container/configure-pod-configmap/)
13. [Kubernetes — `kubectl rollout restart`](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_rollout/kubectl_rollout_restart/)
14. [Helm — `helm template`](https://helm.sh/docs/helm/helm_template/) and [`helm rollback`](https://helm.sh/docs/helm/helm_rollback/)
15. [GitLab — `git push` options for merge requests](https://docs.gitlab.com/topics/git/commit/)
16. [GitLab — `when: manual` and `resource_group`](https://docs.gitlab.com/ci/yaml/)
17. [OpenShift 4.18 — Web terminal](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/web_console/web-terminal): bundled tools (`oc`, `helm`) and idle timeout

n8n behaviour can differ between versions: check it on yours with step 7.
