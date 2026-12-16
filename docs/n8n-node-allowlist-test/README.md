# n8n node allowlist test

A workflow to check that an n8n instance only loads the nodes on its allowlist. Import it, look at the canvas, run it, and record what happens.

## What's inside

| Path | What |
|---|---|
| `workflows/node_allowlist_test.json` | One manual trigger with two branches: **ALLOWED** (core nodes that should load and run) and **FORBIDDEN** (nodes that should not be available) |

It contains no credentials. Node versions match n8n 2.44.x / 3.x.

## The nodes

| Branch | Node | Type | Why it is here |
|---|---|---|---|
| ALLOWED | Edit Fields | `n8n-nodes-base.set` | Basic data handling |
| ALLOWED | If | `n8n-nodes-base.if` | Flow control |
| ALLOWED | Code (JavaScript) | `n8n-nodes-base.code` | JS code through the task runner |
| ALLOWED | Date & Time | `n8n-nodes-base.dateTime` | Utility node |
| ALLOWED | No Operation | `n8n-nodes-base.noOp` | End of branch |
| FORBIDDEN | Execute Command | `n8n-nodes-base.executeCommand` | Runs shell commands in the container |
| FORBIDDEN | SSH | `n8n-nodes-base.ssh` | Remote shell access |
| FORBIDDEN | Read/Write Files from Disk | `n8n-nodes-base.readWriteFile` | Reads the container's file system |
| FORBIDDEN | FTP | `n8n-nodes-base.ftp` | Unapproved file transfer |
| FORBIDDEN | Community node (fake) | `n8n-nodes-allowlist-test.fakeNode` | Simulates a community package that is not installed |

**Before testing**, compare both lists with your instance's allowlist (`NODES_INCLUDE` / `NODES_EXCLUDE` or the ConfigMap that sets them). If a node in the ALLOWED branch is not on your list, swap it for one that is. If a node in the FORBIDDEN branch is allowed, swap it for one that is not.

Note: from n8n 2.0, *Execute Command* and *Read/Write Files from Disk* are disabled by default. If they are blocked, that may be the default and not your allowlist, so check the configuration too.

## Steps

1. **Configuration evidence.** Check that the restriction is set on every n8n deployment (main, worker, webhook):
   ```powershell
   oc get deploy -n <namespace> -o yaml | Select-String "NODES_INCLUDE|NODES_EXCLUDE|COMMUNITY_PACKAGES"
   ```
2. **Import.** In n8n: *Create workflow → … → Import from file*, and choose `node_allowlist_test.json`.
3. **Look at the canvas.** The ALLOWED nodes show normally. Each FORBIDDEN node shows as unknown or "not installed" (a node with a `?`). Take a screenshot.
4. **Node picker.** Search for each FORBIDDEN node by name. None should appear. Search for one ALLOWED node; it should appear.
5. **Run.** Click *Execute workflow*. Record what happens. The execution should fail on the forbidden nodes, or n8n should refuse to run the workflow because of unknown nodes. Either way, no forbidden node may execute.
6. **Save and publish.** Try both. Record whether n8n lets you publish a workflow that contains unknown nodes.
7. **Community packages.** In *Settings*, *Community nodes* must be absent or disabled.
8. **Clean up.** Delete the workflow.

## Expected result

| Check | Expected |
|---|---|
| Forbidden nodes on the canvas | Shown as unknown / not installed |
| Forbidden nodes in the node picker | Not listed |
| Allowed nodes | Load normally |
| Execution | No forbidden node runs; clear error |
| Publish | Not possible, or the workflow fails as soon as it runs |
| Community nodes | Cannot be installed |

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| A forbidden node loads and runs | Missing from `NODES_EXCLUDE`, or `NODES_INCLUDE` not set on that deployment |
| Works in the editor but a worker runs a forbidden node | Variables differ between the main and worker deployments |
| An allowed node also shows as unknown | Missing from `NODES_INCLUDE` (it needs the full type name, e.g. `n8n-nodes-base.set`) |
| Import fails completely | The file was changed and is no longer valid JSON; download it again |
